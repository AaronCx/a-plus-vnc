import Foundation

/// One unit of the video: its own 2-byte header and what follows, as a
/// decoder takes it (docs/protocol/ard.md 23.2).
struct VideoUnit: Equatable, Sendable {
    static let headerBytes = 2

    /// At least the header.
    var bytes: [UInt8]
    /// The decoding number of the packet it came in; of several, of the
    /// first.
    var number: UInt16

    var type: UInt8 { Self.type(bytes[0]) }
    /// A part of a picture; any other unit describes one.
    var isPicture: Bool { type < 32 }
    var isKey: Bool { (16...23).contains(type) }
    var isParameterSet: Bool { (32...34).contains(type) }
    /// The first part of its picture: the top bit behind the header says so
    /// (23.2).
    var beginsPicture: Bool { isPicture && bytes.count > Self.headerBytes && bytes[Self.headerBytes] & 0x80 != 0 }

    static func type(_ first: UInt8) -> UInt8 { first >> 1 & 0x3f }
}

/// Why a payload is refused (23.2, 34.9).
enum VideoUnitRefusal: Error, Equatable, Sendable {
    /// Too short for the head of its shape.
    case short
    /// A unit, a piece or a packet of units with nothing in it.
    case empty
    /// The lengths in a packet of several units do not add up.
    case length
    /// A packet of units or a piece inside a packet of units or a piece.
    case nested
    /// A piece without a beginning, or something else in the middle of a
    /// unit.
    case pieces
    /// Row 64.
    case tooLarge
}

/// Takes the units out of the payloads of one source, which must come in
/// the order of their sequence numbers.
///
/// This is Apple's form and not the standard's: a decoding number is in
/// every packet and in every piece, and a packet of several units has one
/// for all of them and no differences between them (23.2).
struct VideoUnitReader {
    /// The types of the two shapes that are not one whole unit.
    private enum Shape {
        static let several: UInt8 = 48
        static let piece: UInt8 = 49
    }

    /// The most that stands in front of a unit's content: a piece's.
    static let headBytes = 5

    private let limits: ARDLimits
    /// The unit being put together: empty when there is none.
    private var open: [UInt8] = []
    private var openNumber: UInt16 = 0

    init(limits: ARDLimits = .standard) {
        self.limits = limits
    }

    /// Whether the last piece of a unit has not come yet.
    var isOpen: Bool { !open.isEmpty }
    var openBytes: Int { open.count }

    /// Whether there are units in it, or a piece of one. Types above 49
    /// have fields of their own, and are dropped without a word (23.2, item
    /// 4).
    static func isVideo(_ content: UnsafeRawBufferPointer) -> Bool {
        content.isEmpty || VideoUnit.type(content[0]) <= Shape.piece
    }

    /// Whether it is a packet of a key picture: a part of one, or parameter
    /// sets, which come with nothing else (24.1).
    static func isOfKeyPicture(_ content: UnsafeRawBufferPointer) -> Bool {
        guard !content.isEmpty else { return false }
        var type = VideoUnit.type(content[0])
        if type == Shape.piece {
            type = content.count > 2 ? content[2] & 0x3f : type
        } else if type == Shape.several {
            type = content.count > 6 ? VideoUnit.type(content[6]) : type
        }
        return (16...23).contains(type) || (32...34).contains(type)
    }

    /// The decoding number, which stands behind the head of every shape.
    static func number(of content: UnsafeRawBufferPointer) -> UInt16? {
        guard content.count >= VideoUnit.headerBytes else { return nil }
        let at = VideoUnit.type(content[0]) == Shape.piece ? 3 : 2
        guard content.count >= at + 2 else { return nil }
        return UInt16(LayoutReader.u16(content, at))
    }

    /// Lets go of a unit whose rest will not come.
    mutating func abandon() {
        open = []
    }

    /// The units that are whole with this payload: none in the middle of a
    /// unit. After a refusal no unit is open.
    mutating func read(_ content: UnsafeRawBufferPointer) throws(VideoUnitRefusal) -> [VideoUnit] {
        guard Self.isVideo(content) else { return [] }
        guard let number = Self.number(of: content) else {
            abandon()
            throw .short
        }
        let type = VideoUnit.type(content[0])
        if type == Shape.piece { return try piece(content, number) }
        guard !isOpen else {
            abandon()
            throw .pieces
        }
        if type == Shape.several { return try several(content, number) }
        guard content.count > 4 else { throw .empty }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(content.count - 2)
        bytes.append(contentsOf: content[..<2])
        bytes.append(contentsOf: content[4...])
        return [VideoUnit(bytes: bytes, number: number)]
    }

    private func several(_ content: UnsafeRawBufferPointer, _ number: UInt16) throws(VideoUnitRefusal) -> [VideoUnit] {
        var units: [VideoUnit] = []
        var at = 4
        guard content.count > at else { throw .empty }
        while at < content.count {
            guard content.count - at >= 2 else { throw .length }
            let length = LayoutReader.u16(content, at)
            at += 2
            guard length >= VideoUnit.headerBytes, length <= content.count - at else { throw .length }
            let type = VideoUnit.type(content[at])
            guard type != Shape.several, type != Shape.piece else { throw .nested }
            if type < Shape.several {
                units.append(VideoUnit(bytes: Array(content[at..<(at + length)]), number: number))
            }
            at += length
        }
        return units
    }

    private mutating func piece(_ content: UnsafeRawBufferPointer,
                                _ number: UInt16) throws(VideoUnitRefusal) -> [VideoUnit] {
        let mark = content[2]
        let type = mark & 0x3f
        // The unit's type goes where the packet's was.
        let header = [content[0] & 0x81 | type << 1, content[1]]
        let isFirst = mark & 0x80 != 0
        let fault: VideoUnitRefusal? = if content.count <= 5 {
            .empty
        } else if type == Shape.several || type == Shape.piece {
            .nested
        } else if isFirst == isOpen || !isFirst && VideoUnit.type(open[0]) != type {
            .pieces
        } else if (isFirst ? VideoUnit.headerBytes : open.count) + content.count - 5 > limits.videoUnitBytes {
            .tooLarge
        } else {
            nil
        }
        if let fault {
            abandon()
            throw fault
        }
        if isFirst {
            open = header
            openNumber = number
        }
        open.append(contentsOf: content[5...])
        guard mark & 0x40 != 0 else { return [] }
        defer { abandon() }
        return type < Shape.several ? [VideoUnit(bytes: open, number: openNumber)] : []
    }
}
