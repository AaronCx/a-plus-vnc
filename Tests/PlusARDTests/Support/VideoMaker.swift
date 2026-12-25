import Foundation
@testable import PlusARD

/// Video as docs/protocol/ard.md, sections 23 and 24, says a Mac sends it:
/// four sources, one strip each and one unit in each strip, one decoding
/// number for each strip, one time stamp and a step of 400 for each picture,
/// the marker on the last packet of each strip. In a key picture the first
/// strip has type 20 and the others type 1, and in front of each of the four
/// is a packet with the parameter sets, all alike, under the number of the
/// unit behind it. The units hold no video. Behind its header each has the
/// bit that says whether it is the first part of its picture, and then marks
/// to know it by: byte 3 is the picture's number, byte 4 the strip's place,
/// byte 5 the unit's place in the strip.
struct VideoMaker {
    struct Strip: Equatable {
        var picture: Int
        var place: Int
        var source: UInt32
        var isKey: Bool
        var timeStamp: UInt32
        var units: [[UInt8]] = []
        /// The place of its packets in all that were made.
        var packets: Range<Int> = 0..<0
    }

    struct Packet {
        var packet: MediaPacket
        var picture: Int
        var place: Int
    }

    static let step: UInt32 = 400
    static let sets: [[UInt8]] = [32, 33, 34].map { [$0 << 1, 1, 0] + [UInt8](repeating: $0, count: 17) }

    /// Every packet of one unit, and how the end of a strip is marked.
    var pieceBytes = 1_000
    var marksEnds = true

    private(set) var sources: [UInt32]
    /// The next number of every source there ever was.
    private var sequences: [UInt32: UInt16]
    private(set) var number: UInt16
    private(set) var timeStamp: UInt32
    private(set) var pictures = 0
    private(set) var strips: [Strip] = []
    private(set) var packets: [Packet] = []

    init(firstSource: UInt32 = 0x5000, sources: Int = 4, sequence: UInt16 = 100, number: UInt16 = 1_000,
         timeStamp: UInt32 = 90_000) {
        self.sources = (0..<UInt32(sources)).map { firstSource &+ $0 }
        sequences = Dictionary(uniqueKeysWithValues: self.sources.enumerated().map {
            ($1, sequence &+ UInt16($0) &* 7)
        })
        self.number = number
        self.timeStamp = timeStamp
    }

    /// The Mac's encoder begins anew: new sources, or the same ones. A source
    /// goes on with its sequence numbers, because under the same keys none
    /// may come twice (22.5, 22.7).
    mutating func restart(firstSource: UInt32? = nil, number: UInt16, timeStamp: UInt32? = nil) {
        if let firstSource { sources = sources.indices.map { firstSource &+ UInt32($0) } }
        self.number = number
        self.timeStamp = timeStamp ?? self.timeStamp
    }

    func picture(of timeStamp: UInt32) -> Int? { strips.last { $0.timeStamp == timeStamp }?.picture }

    /// The packets of the next picture, strip by strip. `without`: strips
    /// that the Mac leaves out: they have no packets, and no decoding number.
    /// `sizes`: the bytes of
    /// the units of each strip; without them, one of 1,500 bytes.
    /// `setsAlone`: the parameter sets with a marker of their own.
    @discardableResult
    mutating func picture(key: Bool = false, without: Set<Int> = [], sizes: [[Int]]? = nil,
                          setsAlone: Bool = false) -> [Packet] {
        let first = packets.count
        for place in sources.indices where !without.contains(place) {
            var strip = Strip(picture: pictures, place: place, source: sources[place], isKey: key && place == 0,
                              timeStamp: timeStamp)
            let begin = packets.count
            let mark = [UInt8(number >> 8), UInt8(number & 0xff)]
            if key {
                send([48 << 1, 1] + mark + Self.sets.flatMap { [0, UInt8($0.count)] + $0 }, place, marker: setsAlone)
                strip.units += Self.sets
            }
            let units = sizes?[place] ?? [1_500]
            for (index, bytes) in units.enumerated() {
                let unit = [(strip.isKey ? 20 : 1) << 1, 1, index == 0 ? 0x80 : 0, UInt8(truncatingIfNeeded: pictures),
                            UInt8(place), UInt8(index)] + [UInt8](repeating: 0x5a, count: max(0, bytes - 6))
                strip.units.append(unit)
                send(unit, mark, place, marker: marksEnds && index == units.count - 1)
            }
            number &+= 1
            strip.packets = begin..<packets.count
            strips.append(strip)
        }
        pictures += 1
        timeStamp &+= Self.step
        return Array(packets[first...])
    }

    /// So many pictures are not made at all.
    mutating func skip(_ count: Int) {
        pictures += count
        timeStamp &+= Self.step &* UInt32(count)
    }

    /// A packet of a type that is no unit, in its place among the others of
    /// this source. It belongs to the picture that was made last.
    mutating func other(type: UInt8, _ content: [UInt8], place: Int, marker: Bool = false) -> Packet {
        timeStamp &-= Self.step
        defer { timeStamp &+= Self.step }
        send([type << 1, 1] + content, place, marker: marker)
        packets[packets.count - 1].picture -= 1
        return packets[packets.count - 1]
    }

    private mutating func send(_ unit: [UInt8], _ mark: [UInt8], _ place: Int, marker: Bool) {
        guard unit.count > pieceBytes else { return send(unit[..<2] + mark + unit[2...], place, marker: marker) }
        var at = 2
        while at < unit.count {
            let end = min(unit.count, at + pieceBytes)
            let isLast = end == unit.count
            let fragment = (at == 2 ? 0x80 : 0) | (isLast ? 0x40 : 0) | unit[0] >> 1
            send([49 << 1, 1, fragment] + mark + unit[at..<end], place, marker: marker && isLast)
            at = end
        }
    }

    private mutating func send(_ content: [UInt8], _ place: Int, marker: Bool) {
        let sequence = sequences[sources[place]] ?? 9_000
        let packet = Self.packet(content, marker: marker, sequence: sequence, timeStamp: timeStamp,
                                 source: sources[place])
        sequences[sources[place]] = sequence &+ 1
        packets.append(Packet(packet: packet, picture: pictures, place: place))
    }

    static func packet(_ content: [UInt8], marker: Bool, sequence: UInt16, timeStamp: UInt32,
                       source: UInt32) -> MediaPacket {
        var raw: [UInt8] = [0x80, (marker ? 0x80 : 0) | 100]
        ARDNumbers.append(sequence, to: &raw)
        ARDNumbers.append(timeStamp, to: &raw)
        ARDNumbers.append(source, to: &raw)
        guard let packet = try? MediaPacket(opened: raw + content) else { preconditionFailure("a packet of our own") }
        return packet
    }
}
