import Foundation
@testable import PlusARD

/// Writes the numbers of a parameter set or a head one behind the other, by the
/// tables of ITU-T H.265, section 7.3, and from none of the client's code.
struct HeadWriter {
    private(set) var bits: [Bool] = []

    mutating func put(_ value: Int, _ width: Int) {
        for at in stride(from: width - 1, through: 0, by: -1) { bits.append(value >> at & 1 == 1) }
    }
    mutating func flag(_ value: Bool) { bits.append(value) }
    /// As many zeros as there are bits behind the first one of the number and one.
    mutating func number(_ value: Int) {
        let width = Int.bitWidth - (value + 1).leadingZeroBitCount
        put(0, width - 1)
        put(value + 1, width)
    }

    /// The unit, with a one and zeros up to the next whole byte, and `data`; and
    /// with the bytes that keep the start of a unit from appearing inside.
    func unit(type: Int, layer: Int = 0, then data: some Sequence<UInt8> = []) -> [UInt8] {
        var all = bits + [true]
        while all.count % 8 != 0 { all.append(false) }
        let plain = stride(from: 0, to: all.count, by: 8).map { at in
            all[at..<(at + 8)].reduce(UInt8(0)) { $0 << 1 | ($1 ? 1 : 0) }
        }
        var bytes = [UInt8(type << 1), UInt8(layer + 1)]
        var zeros = 0
        for byte in plain + data {
            if zeros >= 2, byte <= 3 {
                bytes.append(3)
                zeros = 0
            }
            bytes.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return bytes
    }

    /// A set of near pictures, by how far their counts are away. `isFirst`: there
    /// is no other that it could be made out of.
    mutating func near(uses: [Int], keeps: [Int] = [], isFirst: Bool) {
        if !isFirst { flag(false) }
        let all = (uses.map { ($0, true) } + keeps.map { ($0, false) })
        let lists = [all.filter { $0.0 < 0 }.sorted { $0.0 > $1.0 }, all.filter { $0.0 > 0 }.sorted { $0.0 < $1.0 }]
        for list in lists { number(list.count) }
        for list in lists {
            var last = 0
            for (away, isUsed) in list {
                number(abs(away - last) - 1)
                flag(isUsed)
                last = away
            }
        }
    }

    /// The plainest sequence parameter set there is, of 128 by 32: `more` writes
    /// the sets of near pictures and what is behind them.
    static func sequence(id: Int = 0, countBits: Int = 11, room: Int = 15,
                         more: (inout HeadWriter) -> Void = { $0.number(0); $0.flag(false) }) -> [UInt8] {
        var out = HeadWriter()
        out.put(0, 4); out.put(0, 3); out.flag(true)
        out.put(0, 88); out.put(153, 8)
        for number in [id, 1, 128, 32] { out.number(number) }
        out.flag(false)
        for number in [0, 0, countBits - 4] { out.number(number) }
        out.flag(true)
        for number in [room, 0, 0, 0, 2, 0, 3, 1, 1] { out.number(number) }
        for _ in 0..<4 { out.flag(false) }
        more(&out)
        for _ in 0..<4 { out.flag(false) }
        return out.unit(type: 33)
    }

    static func picture(id: Int = 0, sequence: Int = 0, hasOutputFlag: Bool = false, extraBits: Int = 0) -> [UInt8] {
        var out = HeadWriter()
        out.number(id); out.number(sequence)
        out.flag(false); out.flag(hasOutputFlag); out.put(extraBits, 3)
        return out.unit(type: 34, then: [0x5a, 0x5a])
    }

    /// The sets that `strip` is written for.
    static func sets(countBits: Int = 11, room: Int = 15) -> [[UInt8]] {
        [[0x40, 1] + [UInt8](repeating: 0x5a, count: 20), sequence(countBits: countBits, room: room), picture()]
    }

    /// A strip behind such sets, or behind those of this machine's encoder: they
    /// have no bits of their own either. `isKey`: it names nothing.
    static func strip(count: Int, uses: [Int] = [], keeps: [Int] = [], countBits: Int = 11, isKey: Bool = false,
                      hasSets: Bool = false, set: Int = 0, then data: some Sequence<UInt8> = []) -> [UInt8] {
        var out = HeadWriter()
        out.flag(true)
        if isKey { out.flag(false) }
        out.number(set)
        out.number(isKey ? 2 : 1)
        if !isKey {
            out.put(count & (1 << countBits - 1), countBits)
            out.flag(false)
            out.near(uses: uses, keeps: keeps, isFirst: !hasSets)
        }
        return out.unit(type: isKey ? 20 : 1, then: data)
    }
}

/// Which strips each strip of a film is made from, the way it was seen of a Mac
/// (docs/protocol/ard.md 24.2 and 33.20): the two upper places from their own
/// place in the picture before, the two lower ones from theirs or from the first
/// place of the same picture; and the first picture's from its key strip. Each
/// strip has a count that is one higher than that of the strip before, also where
/// the Mac left one out.
struct Weave: Sendable {
    struct Strip: Sendable {
        var count: Int
        /// Strips of the film.
        var uses: [Int]
        /// Those that are only kept for later ones.
        var keeps: [Int]
    }

    /// Four for each picture; nil for one that is left out.
    let strips: [Strip?]

    /// `room`: how many strips a head can name. With room for eight each is made
    /// from two of its own place. `turns`: this strip of the lower half is made
    /// from the first place.
    init(pictures: Int, group: Int, room: Int, turns: (Int, Int) -> Bool = Weave.turns,
         leavesOut: (Int, Int) -> Bool = { _, _ in false }) {
        let depth = room >= 8 ? 2 : 1
        var strips: [Strip?] = []
        var (count, kept, newest) = (0, [Int](), [[Int]](repeating: [], count: 4))
        for index in 0..<(4 * pictures) {
            let (picture, place) = (index / 4, index % 4)
            let isKey = index % (4 * group) == 0
            guard isKey || !leavesOut(picture, place) else {
                strips.append(nil)
                continue
            }
            if isKey { (count, kept, newest) = (0, [], [[], [], [], []]) }
            let isTurn = picture % group == 0 || place > 1 && turns(picture, place)
            let first = newest[0].first ?? index
            let isFirstHere = first / 4 == picture
            var uses = isKey ? [] : isTurn && isFirstHere || newest[place].isEmpty ? [first] : Array(newest[place].prefix(depth))
            // Behind a turn there is nothing older of its own worth using.
            if uses.count == 2, let turned = strips[uses[0]], turned.uses.allSatisfy({ $0 % 4 != place }) { uses.removeLast() }
            // Whatever will be used again, and then the newest.
            let wanted = newest.flatMap { $0.prefix(depth) }
            let others = kept.reversed().filter { !wanted.contains($0) }
            kept = Array((wanted + others).prefix(room)).sorted()
            strips.append(Strip(count: count, uses: uses, keeps: kept.filter { !uses.contains($0) }))
            newest[place] = [index] + newest[place].prefix(1)
            kept.append(index)
            count += 1
        }
        self.strips = strips
    }

    static func turns(_ picture: Int, _ place: Int) -> Bool { picture % 5 == place }

    /// How far the counts of these are away from that of a strip.
    func away(_ others: [Int], from index: Int) -> [Int] {
        others.map { strips[$0]!.count - strips[index]!.count }
    }

    /// The strips that lack nothing when these are lost, back to the key strip of
    /// their group, by the film alone.
    func whole(without lost: Set<Int>) -> Set<Int> {
        var whole: Set<Int> = []
        for (index, strip) in strips.enumerated() where !lost.contains(index) {
            if let strip, strip.uses.allSatisfy(whole.contains) { whole.insert(index) }
        }
        return whole
    }
}
