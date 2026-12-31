import CoreVideo
import Foundation
@testable import PlusARD

/// Four streams of this machine's encoder, one for each place, woven into one
/// sequence for one decoder: real video whose strips are made from each other as
/// a Mac's are (docs/protocol/ard.md 24.2). An encoder here makes only strips of
/// which each is made from the one before it.
///
/// The video in a strip is what the encoder wrote, bit for bit; only its head is
/// written anew, by a `Weave`. A lower strip that is told to be made from the
/// first place was not encoded so, and shows something else than was drawn. So
/// what is compared is what a decoder makes of all strips, and never the drawing.
enum WovenStrips {
    /// `leavesOut`: such a strip is empty.
    static func make(width: Int, height: Int, pictures: Int, group: Int, turns: (Int, Int) -> Bool = Weave.turns,
                     leavesOut: (Int, Int) -> Bool = { _, _ in false },
                     draw: (CVPixelBuffer, _ picture: Int, _ place: Int) -> Void) throws -> Film {
        let single = try (0..<4).map { place in
            try StripEncoder.encode(width: width, height: height, count: pictures, keyEvery: group) { draw($0, $1, place) }
        }
        let sets = single[0].sets
        try need(single.allSatisfy { $0.sets == sets }, "the same sets four times")
        let rewriter = try HeadRewriter(sequence: sets.first { $0[0] >> 1 == 33 } ?? [], picture: sets.first { $0[0] >> 1 == 34 } ?? [])
        let weave = Weave(pictures: pictures, group: group, room: rewriter.room, turns: turns, leavesOut: leavesOut)
        let strips = try weave.strips.enumerated().map { index, strip -> [[UInt8]] in
            guard let strip else { return [] }
            let units = single[index % 4].strips[index / 4].filter { $0[0] >> 1 < 32 }
            try need(units.count == 1, "strips of one part")
            guard index % (4 * group) != 0 else { return units }
            return [try rewriter.rewrite(units[0], count: strip.count, uses: weave.away(strip.uses, from: index),
                                     keeps: weave.away(strip.keeps, from: index))]
        }
        var film = Film(EncodedStrips(width: width, height: height, sets: sets, strips: strips), picturesInGroup: group)
        film.weave = weave
        return film
    }

    /// What a decoder makes of each strip when nothing is lost; 0 for one that is
    /// left out.
    static func sums(_ film: Film, width: Int, height: Int, hardware: Bool) throws -> [UInt64] {
        let there = film.strips.indices.filter { !film.strips[$0].isEmpty }
        let strips = EncodedStrips(width: width, height: height, sets: film.strips[0].filter { $0[0] >> 1 >= 32 },
                                   strips: there.map { film.strips[$0].filter { $0[0] >> 1 < 32 } })
        var sums = [UInt64](repeating: 0, count: film.strips.count)
        for (index, pixels) in zip(there, try SystemDecoding.decode(strips, hardware: hardware)) { sums[index] = Pixels.sum(pixels) }
        return sums
    }
}

private func need(_ condition: Bool, _ text: String) throws {
    guard condition else { throw StripEncoder.Failure(description: "this encoder's video cannot be woven, which needs: \(text)") }
}

/// Copies the head of a strip field by field, by the tables of ITU-T H.265,
/// section 7.3, but for its count and the pictures it is made from. For what this
/// machine's encoder writes: it throws at whatever else there is.
private struct HeadRewriter {
    private struct Bits {
        var bits: [Bool] = []
        var at = 0

        init(_ unit: [UInt8]) {
            var zeros = 0
            for byte in unit.dropFirst(2) {
                if zeros >= 2, byte == 3 { zeros = 0; continue }
                zeros = byte == 0 ? zeros + 1 : 0
                for bit in stride(from: 7, through: 0, by: -1) { bits.append(byte >> UInt8(bit) & 1 == 1) }
            }
        }

        mutating func put(_ width: Int) -> Int {
            at += width
            return bits[(at - width)..<at].reduce(0) { $0 << 1 | ($1 ? 1 : 0) }
        }
        mutating func flag() -> Bool { put(1) == 1 }
        mutating func number() -> Int {
            var zeros = 0
            while !flag() { zeros += 1 }
            return 1 << zeros - 1 + put(zeros)
        }

        /// How far the pictures of a set are away, the nearer ones first and the
        /// earlier ones in front of the later ones (7.3.7 and 7.4.8).
        mutating func near(_ others: [[Int]], isInHead: Bool) -> [Int] {
            if !others.isEmpty, flag() {
                let other = others[others.count - 1 - (isInHead ? number() : 0)]
                let isBack = flag()
                let step = (number() + 1) * (isBack ? -1 : 1)
                var all: [Int] = []
                for away in other.map({ $0 + step }) + [step] {
                    let isUsed = flag()
                    if isUsed || flag(), away != 0 { all.append(away) }
                }
                return all.filter { $0 < 0 }.sorted(by: >) + all.filter { $0 > 0 }.sorted()
            }
            let counts = [number(), number()]
            var all: [Int] = []
            for (count, sign) in zip(counts, [-1, 1]) {
                var away = 0
                for _ in 0..<count {
                    away += sign * (number() + 1)
                    _ = flag()
                    all.append(away)
                }
            }
            return all
        }
    }

    let room: Int
    private let countBits: Int
    private let near: [[Int]]
    private let hasOffsets: Bool
    private let hasVectors: Bool

    private let hasFirstState: Bool
    private let indices: Int
    private let hasColorOffsets: Bool
    private let hasRows: Bool
    private let filtersAcross: Bool
    private let canChangeFilter: Bool
    private let isFilterOff: Bool
    private let hasMore: Bool

    init(sequence: [UInt8], picture: [UInt8]) throws {
        var bits = Bits(sequence)
        _ = bits.put(4)
        try need(bits.put(3) == 0, "one layer")
        _ = bits.put(1 + 96)
        _ = bits.number()
        try need(bits.number() == 3, "4:4:4")
        try need(!bits.flag(), "one plane")
        for _ in 0..<2 { _ = bits.number() }
        if bits.flag() { for _ in 0..<4 { _ = bits.number() } }
        for _ in 0..<2 { _ = bits.number() }
        countBits = bits.number() + 4
        _ = bits.flag()
        room = bits.number()
        for _ in 0..<(2 + 6) { _ = bits.number() }
        if bits.flag() { try need(!bits.flag(), "no scaling lists of its own") }
        _ = bits.flag()
        hasOffsets = bits.flag()
        try need(!bits.flag(), "no plain samples")
        var near: [[Int]] = []
        for _ in 0..<bits.number() { near.append(bits.near(near, isInHead: false)) }
        self.near = near
        try need(!bits.flag(), "no far pictures")
        hasVectors = bits.flag()

        bits = Bits(picture)
        for _ in 0..<2 { _ = bits.number() }
        _ = bits.flag()
        try need(!bits.flag() && bits.put(3) == 0, "no output flag and no bits more")
        _ = bits.flag()
        hasFirstState = bits.flag()
        indices = bits.number() + 1
        for _ in 0..<2 { _ = bits.number() }
        _ = bits.put(2)
        if bits.flag() { _ = bits.number() }
        for _ in 0..<2 { _ = bits.number() }
        hasColorOffsets = bits.flag()
        try need(!bits.flag(), "no weights")
        _ = bits.put(2)
        try need(!bits.flag(), "no tiles")
        hasRows = bits.flag()
        filtersAcross = bits.flag()
        var filter = (canChange: false, isOff: false)
        if bits.flag() {
            filter = (bits.flag(), bits.flag())
            if !filter.isOff { for _ in 0..<2 { _ = bits.number() } }
        }
        (canChangeFilter, isFilterOff) = filter
        try need(!bits.flag(), "no scaling lists of its own")
        // Only for more than one picture to be made from.
        _ = bits.flag()
        _ = bits.number()
        hasMore = bits.flag()
        try need(!bits.flag(), "no extensions")
    }

    func rewrite(_ unit: [UInt8], count: Int, uses: [Int], keeps: [Int]) throws -> [UInt8] {
        var (bits, out) = (Bits(unit), HeadWriter())
        func copy() -> Bool {
            let flag = bits.flag()
            out.flag(flag)
            return flag
        }
        func copyNumber() -> Int {
            let number = bits.number()
            out.number(number)
            return number
        }
        try need(copy(), "the first part")
        let isKey = unit[0] >> 1 >= 16
        if isKey { _ = bits.flag() }
        _ = copyNumber()
        let kind = copyNumber()
        try need(kind > 0, "made from pictures in one direction, or from none")
        var takesVectors = false
        if !isKey {
            _ = bits.put(countBits)
            if bits.flag() {
                if near.count > 1 { _ = bits.put(Int.bitWidth - (near.count - 1).leadingZeroBitCount) }
            } else { _ = bits.near(near, isInHead: true) }
            if hasVectors { takesVectors = bits.flag() }
        }
        out.put(count & (1 << countBits - 1), countBits)
        out.flag(false)
        out.near(uses: uses, keeps: keeps, isFirst: near.isEmpty)
        if hasVectors { out.flag(takesVectors) }
        var isFiltered = false
        if hasOffsets { for _ in 0..<2 { isFiltered = copy() || isFiltered } }
        if kind == 1 {
            let indices = copy() ? copyNumber() + 1 : self.indices
            try need(indices == 1 && uses.count == 1, "made from one picture")
            if hasFirstState { _ = copy() }
            _ = copyNumber()
        }
        _ = copyNumber()
        if hasColorOffsets { for _ in 0..<2 { _ = copyNumber() } }
        var isFilterOff = isFilterOff
        if canChangeFilter, copy() {
            isFilterOff = copy()
            if !isFilterOff { for _ in 0..<2 { _ = copyNumber() } }
        }
        if filtersAcross, isFiltered || !isFilterOff { _ = copy() }
        if hasRows {
            let points = copyNumber()
            if points > 0 { for _ in 0..<(points * (copyNumber() + 1)) { _ = copy() } }
        }
        if hasMore { for _ in 0..<(8 * copyNumber()) { _ = copy() } }
        try need(bits.flag(), "the end of the head")
        while bits.at % 8 != 0 { try need(!bits.flag(), "the end of the head") }
        let video = stride(from: bits.at, to: bits.bits.count, by: 8).map { at in
            bits.bits[at..<(at + 8)].reduce(UInt8(0)) { $0 << 1 | ($1 ? 1 : 0) }
        }
        return out.unit(type: 1, then: video)
    }
}
