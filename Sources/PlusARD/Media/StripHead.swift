import Foundation

/// Why the head of a strip, or a parameter set, tells nothing. It is no error of
/// the video's: the strip is treated as if there were no such reader
/// (docs/protocol/ard.md 26.3, item 14).
enum HeadRefusal: Error, Equatable {
    /// It ends in the middle, or is longer than row 116 allows.
    case cut
    /// A value that the standard does not allow.
    case value
    /// The parameter set that it names has not come, or could not be read.
    case noSet
    /// Something that the standard allows and this reader does not know.
    case unknown
}

/// The bits of a unit behind its header of 2 bytes, without those bytes that are
/// in it only so that nothing in it looks like the start of a unit (23.2). A read
/// past the end throws `.cut`.
private struct HeadBits {
    private let bytes: [UInt8]
    private var at = 0

    /// `limit`: of the unit no more bytes than this are looked at.
    init(_ unit: [UInt8], limit: Int = .max) {
        var bytes: [UInt8] = []
        var zeros = 0
        for byte in unit.dropFirst(VideoUnit.headerBytes).prefix(limit) {
            if zeros >= 2, byte == 3 {
                zeros = 0
                continue
            }
            zeros = byte == 0 ? zeros + 1 : 0
            bytes.append(byte)
        }
        self.bytes = bytes
    }

    mutating func skip(_ width: Int) throws(HeadRefusal) {
        guard width <= 8 * bytes.count - at else { throw .cut }
        at += width
    }

    /// A number of a fixed width, up to 32 bits.
    mutating func bits(_ width: Int) throws(HeadRefusal) -> Int {
        try skip(width)
        var value = 0
        for bit in (at - width)..<at { value = value << 1 | Int(bytes[bit >> 3] >> UInt8(7 - bit & 7) & 1) }
        return value
    }

    mutating func flag() throws(HeadRefusal) -> Bool { try bits(1) == 1 }

    /// A number that says its own width: so many zeros, a one, and as many bits.
    @discardableResult
    mutating func number(_ allowed: ClosedRange<Int> = 0...Int(UInt32.max) - 1) throws(HeadRefusal) -> Int {
        var zeros = 0
        while try !flag() {
            zeros += 1
            guard zeros < 32 else { throw .value }
        }
        let value = (1 << zeros) - 1 + (try bits(zeros))
        guard allowed.contains(value) else { throw .value }
        return value
    }

    /// The index of one of `count` things: as many bits as the last one needs.
    mutating func index(of count: Int) throws(HeadRefusal) -> Int {
        let index = try bits(Int.bitWidth - (count - 1).leadingZeroBitCount)
        guard index < count else { throw .value }
        return index
    }
}

/// The pictures that a strip names, near ones, by how far their counts lie from
/// its own (24.2).
struct NearSet: Equatable {
    struct Entry: Equatable {
        var away: Int
        /// The strip is made from it. Otherwise it is only kept for later ones.
        var isUsed: Bool
    }

    /// Those with a lower count and those with a higher one, each with the nearest
    /// first: a set that is made out of this one goes by that order.
    var before: [Entry] = []
    var after: [Entry] = []

    fileprivate init() {}

    /// `others`: the sets in front of it in the parameter set; or all of them,
    /// for one that stands in a strip's head. `room`: how many pictures a decoder
    /// has to keep beside the one that it is at.
    fileprivate init(_ bits: inout HeadBits, others: [NearSet], isInHead: Bool, room: Int) throws(HeadRefusal) {
        if !others.isEmpty, try bits.flag() {
            // Made out of another one: of the one before it, or, in a head, of the
            // one that is named.
            let base = others[others.count - (isInHead ? try bits.number(0...(others.count - 1)) + 1 : 1)]
            let isLess = try bits.flag()
            let distance = try bits.number(0...32_767) + 1
            let shift = isLess ? -distance : distance
            // Every picture of that set and then the one whose set that is, all of
            // them moved by the distance between the two.
            var moved: [Entry?] = []
            for entry in base.before + base.after + [Entry(away: 0, isUsed: true)] {
                let isUsed = try bits.flag()
                let isKept = isUsed ? true : try bits.flag()
                moved.append(isKept ? Entry(away: entry.away + shift, isUsed: isUsed) : nil)
            }
            let (lower, higher) = (moved[..<base.before.count], moved[base.before.count..<(moved.count - 1)])
            before = (higher.reversed() + [moved[moved.count - 1]] + lower).compactMap(\.self).filter { $0.away < 0 }
            after = (lower.reversed() + [moved[moved.count - 1]] + higher).compactMap(\.self).filter { $0.away > 0 }
        } else {
            let lower = try bits.number(0...room)
            let higher = try bits.number(0...(room - lower))
            before = try Self.entries(lower, -1, &bits)
            after = try Self.entries(higher, 1, &bits)
        }
        guard before.count + after.count <= room else { throw .value }
    }

    /// Each of them is told by how much farther away it is than the one before.
    private static func entries(_ count: Int, _ sign: Int, _ bits: inout HeadBits) throws(HeadRefusal) -> [Entry] {
        var entries: [Entry] = []
        for _ in 0..<count {
            let away = (entries.last?.away ?? 0) + sign * (try bits.number(0...32_767) + 1)
            entries.append(Entry(away: away, isUsed: try bits.flag()))
        }
        return entries
    }
}

/// What a sequence parameter set (type 33) says of the heads of strips. What
/// stands behind that is not read.
struct SequenceSet: Equatable {
    let id: Int
    /// Three separate colours: each head says of which it is.
    let hasSeparatePlanes: Bool
    /// How many bits of a strip's count stand in its head.
    let countBits: Int
    /// How many pictures a decoder keeps beside the one that it is at.
    let room: Int
    let near: [NearSet]
    /// The far ones that a head can name by an index, with the lower bits of
    /// their counts. Nil: no head names any far one.
    let far: [NearSet.Entry]?

    init(_ unit: [UInt8]) throws(HeadRefusal) {
        var bits = HeadBits(unit)
        try bits.skip(4)
        let layers = try bits.bits(3) + 1
        guard layers <= 7 else { throw .value }
        // The profile, 88 bits, and the level, 8; then the same for each layer
        // below the highest, where a layer has them.
        try bits.skip(1 + 96)
        var widths = 0
        for _ in 1..<layers { widths += (try bits.flag() ? 88 : 0) + (try bits.flag() ? 8 : 0) }
        try bits.skip((layers > 1 ? 2 * (9 - layers) : 0) + widths)
        id = try bits.number(0...15)
        hasSeparatePlanes = try bits.number(0...3) == 3 ? try bits.flag() : false
        for _ in 0..<2 { try bits.number(1...65_535) }
        // What of the picture is not shown; the depths of light and colour.
        if try bits.flag() { for _ in 0..<4 { try bits.number() } }
        for _ in 0..<2 { try bits.number(0...8) }
        countBits = try bits.number(0...12) + 4
        // Told for each layer or for all at once. The last one holds for all.
        var room = 0
        for _ in 0..<(try bits.flag() ? layers : 1) {
            room = try bits.number(0...15)
            try bits.number(0...room)
            try bits.number()
        }
        self.room = room
        // The sizes of blocks.
        for allowed in [0...3, 0...3, 0...3, 0...3, 0...4, 0...4] { try bits.number(allowed) }
        if try bits.flag(), try bits.flag() { try Self.skipScaling(&bits) }
        try bits.skip(2)
        // Blocks without any compression: two depths, two sizes, and a flag.
        if try bits.flag() {
            try bits.skip(8)
            for _ in 0..<2 { try bits.number(0...3) }
            try bits.skip(1)
        }
        var near: [NearSet] = []
        for _ in 0..<(try bits.number(0...64)) {
            near.append(try NearSet(&bits, others: near, isInHead: false, room: room))
        }
        self.near = near
        guard try bits.flag() else {
            far = nil
            return
        }
        var far: [NearSet.Entry] = []
        for _ in 0..<(try bits.number(0...32)) {
            far.append(NearSet.Entry(away: try bits.bits(countBits), isUsed: try bits.flag()))
        }
        self.far = far
    }

    /// The tables with which the parts of a block are weighed: 6 for each of the
    /// three smaller sizes and 2 for the largest. Each is another one again, or
    /// has up to 64 numbers.
    private static func skipScaling(_ bits: inout HeadBits) throws(HeadRefusal) {
        for (size, tables) in [6, 6, 6, 2].enumerated() {
            for _ in 0..<tables {
                guard try bits.flag() else {
                    try bits.number(0...5)
                    continue
                }
                for _ in 0..<(min(64, 16 << (2 * size)) + (size > 1 ? 1 : 0)) { try bits.number() }
            }
        }
    }
}

/// What a picture parameter set (type 34) says of the heads of strips: all of it
/// is at its beginning.
struct PictureSet: Equatable {
    let id: Int
    let sequence: Int
    /// A head says whether its picture is to be shown.
    let hasOutputFlag: Bool
    /// Bits of a head that mean nothing.
    let extraBits: Int

    init(_ unit: [UInt8]) throws(HeadRefusal) {
        var bits = HeadBits(unit)
        id = try bits.number(0...63)
        sequence = try bits.number(0...15)
        try bits.skip(1)
        hasOutputFlag = try bits.flag()
        extraBits = try bits.bits(3)
    }
}

/// The beginning of a strip: its own count, and the pictures that it names. For
/// the decoder each strip is a picture (24.2), so these are strips.
struct StripHead: Equatable {
    /// The count's lower bits, and how many there are.
    let count: Int
    let countBits: Int
    /// All that a decoder still keeps when it comes to this strip. In a key
    /// picture there is none, whatever its head says.
    let references: [NearSet.Entry]
    /// A decoder takes the higher bits of the next count from this one (8.3.1).
    let isAnchor: Bool

    init(_ unit: [UInt8], limits: ARDLimits, sets: (Int) -> (PictureSet, SequenceSet)?) throws(HeadRefusal) {
        guard unit.count >= VideoUnit.headerBytes else { throw .cut }
        let type = Int(VideoUnit.type(unit[0]))
        // Another layer, or a type that the standard keeps for later.
        guard unit[0] & 0x81 == 0, unit[1] >> 3 == 0, type < 10 || (16...21).contains(type) else { throw .unknown }
        guard unit[1] & 7 > 0 else { throw .value }
        let isKey = type >= 16
        // Those that nothing in their own layer is made from, and the types 6 to 9,
        // which come behind a key picture and are shown in front of it.
        isAnchor = unit[1] & 7 == 1 && (isKey || type < 6 && type % 2 == 1)

        var bits = HeadBits(unit, limit: limits.stripHeadBytes)
        // The first part of its picture.
        guard try bits.flag() else { throw .unknown }
        if isKey { try bits.skip(1) }
        guard let (picture, sequence) = sets(try bits.number(0...63)) else { throw .noSet }
        try bits.skip(picture.extraBits)
        // How it is made: from two pictures at a time, from one, from none.
        try bits.number(0...2)
        try bits.skip((picture.hasOutputFlag ? 1 : 0) + (sequence.hasSeparatePlanes ? 2 : 0))
        countBits = sequence.countBits
        // The types 19 and 20 have no count: it is 0.
        guard type < 19 || type == 21 else {
            (count, references) = (0, [])
            return
        }
        count = try bits.bits(countBits)
        guard !isKey else {
            references = []
            return
        }
        let near = if try bits.flag() {
            // One of the parameter set's.
            sequence.near.isEmpty ? nil : sequence.near[try bits.index(of: sequence.near.count)]
        } else {
            try NearSet(&bits, others: sequence.near, isInHead: true, room: sequence.room)
        }
        guard let near else { throw .value }
        let entries = near.before + near.after
        references = entries + (try Self.far(&bits, sequence, room: sequence.room - entries.count, count: count))
    }

    private static func far(_ bits: inout HeadBits, _ sequence: SequenceSet, room: Int,
                            count: Int) throws(HeadRefusal) -> [NearSet.Entry] {
        guard let listed = sequence.far else { return [] }
        let known = listed.isEmpty ? 0 : try bits.number(0...min(listed.count, room))
        let own = try bits.number(0...(room - known))
        var references: [NearSet.Entry] = []
        var rounds = 0
        for at in 0..<(known + own) {
            let entry = at < known ? listed[try bits.index(of: listed.count)]
                : NearSet.Entry(away: try bits.bits(sequence.countBits), isUsed: try bits.flag())
            // A head may say no more than the lower bits. Then a decoder takes
            // whatever it has with those, and when the one that was meant is lost
            // nobody notices (8.3.2).
            guard try bits.flag() else { throw .unknown }
            // How many rounds of them it lies back. Each adds to the one before it of
            // the same kind.
            rounds = (at == 0 || at == known ? 0 : rounds) + (try bits.number())
            references.append(NearSet.Entry(away: entry.away - count - rounds << sequence.countBits, isUsed: entry.isUsed))
        }
        return references
    }
}
