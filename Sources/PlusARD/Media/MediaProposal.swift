import Foundation
import PlusRFB
import zlib

extension MediaProposals {
    /// The package's own proposals (docs/protocol/ard.md 20.6), made from
    /// nothing but fixed numbers and `random`. Nothing in them comes from the
    /// device or from the person who holds it: no model, no version, no name
    /// and no clock. Whoever adds a field asks first what it tells a Mac;
    /// `MediaProposalTests` names every one there may be.
    ///
    /// Made once for a connection: every offer in it has the same source
    /// identifiers of ours (27). Nil when `random`, the system's generator
    /// unless a test says otherwise, fails, or gives nothing but identifiers
    /// that will not do.
    static func own(limits: ARDLimits = .standard,
                    random: MediaOffer.RandomSource = RFBOptions.standard.random) -> MediaProposals? {
        guard let sound = MediaProposal.source(otherThan: nil, limits, random),
              let picture = MediaProposal.source(otherThan: sound, limits, random),
              let soundCall = MediaProposal.call(random), let pictureCall = MediaProposal.call(random)
        else { return nil }
        return made(Names(sound: sound, picture: picture), Calls(sound: soundCall, picture: pictureCall))
    }

    /// The same two with no rate in them above `limit` bits a second, for
    /// another offer of the same connection (26.4). Nil for proposals from
    /// outside: nobody here knows what is in them.
    func limited(to limit: UInt32) -> MediaProposals? {
        guard let names, let calls else { return nil }
        return Self.made(names, calls, limit: limit)
    }

    private static func made(_ names: Names, _ calls: Calls, limit: UInt32 = .max) -> MediaProposals? {
        guard let sound = MediaProposal.list(mode: ARDNumbers.Proposal.soundMode, call: calls.sound,
                                             of: MediaProposal.sound(source: names.sound, limit: limit)),
              let picture = MediaProposal.list(mode: ARDNumbers.Proposal.pictureMode, call: calls.picture,
                                               of: MediaProposal.picture(source: names.picture, limit: limit))
        else { return nil }
        return MediaProposals(sound: sound, picture: picture, names: names, calls: calls)
    }
}

/// How one proposal is put together (20.6): a message, packed with zlib, in a
/// property list.
enum MediaProposal {
    private typealias Numbers = ARDNumbers.Proposal

    /// The sound's message. `source`: our identifier on its flow. `limit`: no
    /// rate is above it, in bits a second.
    static func sound(source: UInt32, limit: UInt32) -> WireMessage {
        message(stream: WireMessage([(1, source), (2, 0), (3, 0), (4, Numbers.soundBits), (5, 0), (6, 0)]),
                field: Numbers.soundField, limit)
    }

    /// The picture's message: HEVC and nothing else, in four strips.
    static func picture(source: UInt32, limit: UInt32) -> WireMessage {
        var codec = WireMessage([(1, UInt32(ARDNumbers.MediaType.picture))])
        for number in Numbers.codecVariants {
            codec.add(2, WireMessage([(1, 1), (2, number), (3, Numbers.codecVariantBits), (4, 0)]))
        }
        codec.add(4, Numbers.codecKind)
        var stream = WireMessage([(1, source), (2, 0)])
        stream.add(3, codec)
        stream.add([(6, UInt32(ARDNumbers.MediaType.strips)), (7, 1), (8, Numbers.colours), (9, 1), (12, 1)])
        return message(stream: stream, field: Numbers.pictureField, limit)
    }

    /// What both have around their stream.
    private static func message(stream: WireMessage, field: UInt32, _ limit: UInt32) -> WireMessage {
        var message = WireMessage([(1, 1), (2, 1)])
        message.add(field, stream)
        for rate in Numbers.rates {
            message.add(9, WireMessage([(1, 0), (2, min(rate.bitsPerSecond, limit)), (3, rate.use)]))
        }
        return message
    }

    /// The property list with its three entries.
    static func list(mode: Int, call: String, of message: WireMessage) -> [UInt8]? {
        guard let packed = packed(message.bytes) else { return nil }
        let entries: [String: Any] = [Numbers.modeName: mode, ARDNumbers.MediaExchange.mediaBlobName: Data(packed),
                                      Numbers.callName: call]
        return (try? PropertyListSerialization.data(fromPropertyList: entries, format: .binary, options: 0))
            .map { [UInt8]($0) }
    }

    /// One whole zlib stream.
    private static func packed(_ bytes: [UInt8]) -> [UInt8]? {
        var count = compressBound(uLong(bytes.count))
        var packed = [UInt8](repeating: 0, count: Int(count))
        guard compress(&packed, &count, bytes, uLong(bytes.count)) == Z_OK else { return nil }
        return Array(packed[..<Int(count)])
    }

    // MARK: The random numbers

    /// An identifier for one of our two sources: neither 0 nor the other
    /// one's, drawn again until that is so, as often as row 100 allows.
    static func source(otherThan other: UInt32?, _ limits: ARDLimits, _ random: MediaOffer.RandomSource) -> UInt32? {
        for _ in 0..<limits.sourceDraws {
            guard let bytes = draw(4, random) else { return nil }
            let source = bytes.reduce(0) { $0 << 8 | UInt32($1) }
            if source != 0, source != other { return source }
        }
        return nil
    }

    /// A random UUID, with the marks of version 4 in its thirteenth and its
    /// seventeenth digit.
    static func call(_ random: MediaOffer.RandomSource) -> String? {
        guard var bytes = draw(16, random) else { return nil }
        bytes[6] = bytes[6] & 0x0f | 0x40
        bytes[8] = bytes[8] & 0x3f | 0x80
        return NSUUID(uuidBytes: bytes).uuidString
    }

    private static func draw(_ count: Int, _ random: MediaOffer.RandomSource) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count)
        return bytes.withUnsafeMutableBytes { random($0) } ? bytes : nil
    }
}

/// Writes a message in the wire format of Google's protobuf (20.6), as far as
/// a proposal needs it: fields that are numbers, and fields that are messages
/// themselves. A field that is not added is not there, and one that is 0 is.
struct WireMessage {
    private(set) var bytes: [UInt8] = []

    init(_ numbers: [(field: UInt32, value: UInt32)] = []) { add(numbers) }

    mutating func add(_ numbers: [(field: UInt32, value: UInt32)]) {
        for (field, value) in numbers { add(field, value) }
    }

    mutating func add(_ field: UInt32, _ value: UInt32) {
        write(field << 3)
        write(value)
    }

    mutating func add(_ field: UInt32, _ message: WireMessage) {
        write(field << 3 | 2)
        write(UInt32(message.bytes.count))
        bytes += message.bytes
    }

    /// Seven bits to a byte, the low ones first; the top bit says that
    /// another byte follows.
    private mutating func write(_ number: UInt32) {
        var rest = number
        while rest > 0x7f {
            bytes.append(UInt8(rest & 0x7f) | 0x80)
            rest >>= 7
        }
        bytes.append(UInt8(rest))
    }
}
