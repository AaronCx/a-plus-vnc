import Foundation

/// Why a media packet is dropped (docs/protocol/ard.md 23.1).
enum MediaRefusal: Error, Equatable {
    /// Another version than 2.
    case version
    /// The header, with the optional parts it names, is longer than the
    /// packet.
    case headerBeyondEnd
    /// A padding of no bytes, or of more than stand behind the header.
    case padding
    /// Nothing is left for the payload.
    case empty
}

/// The readable part of a media packet (23.1). It is needed before the
/// packet can be checked and decrypted, so nothing here has been proved:
/// whoever keeps state for `source` first lets the check pass.
struct MediaPacketHeader: Equatable, Sendable {
    /// The header without its optional parts.
    static let fixedBytes = 12

    var payloadType: UInt8
    var marker: Bool
    var isPadded: Bool
    var sequence: UInt16
    var timeStamp: UInt32
    var source: UInt32
    /// Where the payload begins: the header with its optional parts, which
    /// are passed over.
    var bytes: Int
}

extension MediaPacketHeader {
    init(_ raw: UnsafeRawBufferPointer) throws(MediaRefusal) {
        guard raw.count >= Self.fixedBytes else { throw .headerBeyondEnd }
        guard raw[0] >> 6 == ARDNumbers.MediaType.version else { throw .version }
        var end = Self.fixedBytes + 4 * Int(raw[0] & 0x0f)
        if raw[0] & 0x10 != 0 {
            guard raw.count >= end + 4 else { throw .headerBeyondEnd }
            end += 4 + 4 * LayoutReader.u16(raw, end + 2)
        }
        guard raw.count >= end else { throw .headerBeyondEnd }
        self.init(payloadType: raw[1] & 0x7f, marker: raw[1] & 0x80 != 0, isPadded: raw[0] & 0x20 != 0,
                  sequence: UInt16(LayoutReader.u16(raw, 2)), timeStamp: LayoutReader.u32(raw, 4),
                  source: LayoutReader.u32(raw, 8), bytes: end)
    }
}

/// A media packet that has passed its check and is decrypted, without its
/// tag. It keeps the packet's own bytes, so nothing is copied on the way to
/// the unit they become part of.
struct MediaPacket: Equatable, Sendable {
    let header: MediaPacketHeader
    let bytes: [UInt8]
    /// The payload's place in `bytes`, without the padding; never empty.
    let content: Range<Int>
    /// `OpenedMedia.ahead`, when it is known.
    let ahead: Int?

    init(opened bytes: [UInt8], ahead: Int? = nil) throws(MediaRefusal) {
        // Typed throws do not pass through a closure of the library's, so
        // the outcome is carried out as a value.
        let read = bytes.withUnsafeBytes { raw in
            Result { () throws(MediaRefusal) in try MediaPacketHeader(raw) }
        }
        let header = try read.get()
        var end = bytes.count
        if header.isPadded {
            let padding = Int(bytes[end - 1])
            guard padding > 0, padding <= end - header.bytes else { throw .padding }
            end -= padding
        }
        guard end > header.bytes else { throw .empty }
        self.header = header
        self.bytes = bytes
        self.ahead = ahead
        content = header.bytes..<end
    }

    /// How many steps this packet is ahead of the newest one of its source
    /// that somebody has, below zero when it is behind. The sequence number
    /// says it by the shorter way round, and so only near the place where the
    /// packet is known to be (22.5).
    func distance(from newest: UInt16) -> Int {
        let ahead = ahead ?? 0
        return ahead + MediaOrder.distance(from: newest &+ UInt16(truncatingIfNeeded: ahead), to: header.sequence)
    }
}

/// What a datagram claims to be, read from its first two bytes before it is
/// checked: both kinds share one port (21.1). Nil: dropped (rows 56, 57 and
/// 73).
enum MediaDatagram: Equatable, Sendable {
    case media
    case report

    /// `flow`: the payload type of the port it came to, picture or sound.
    init?(_ raw: UnsafeRawBufferPointer, flow: UInt8, limits: ARDLimits) {
        guard raw.count >= 2, raw[0] >> 6 == ARDNumbers.MediaType.version else { return nil }
        if ARDNumbers.MediaType.isReport(raw[1]) {
            // Whether it is long enough is for its own reader.
            guard raw.count <= limits.reportBytes else { return nil }
            self = .report
        } else {
            guard raw[1] & 0x7f == flow, raw.count >= limits.mediaPacketMinimum,
                  raw.count <= limits.mediaPacketBytes else { return nil }
            self = .media
        }
    }
}
