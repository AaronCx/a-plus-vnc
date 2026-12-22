import Foundation
@testable import PlusARD
@testable import PlusRFB

/// Reads a message in protobuf's wire format. Written from Google's encoding
/// guide, as docs/protocol/ard.md 20.6 cites it, and from nothing in
/// `Sources`: it shares no code with the writer it checks, and it takes all
/// that the guide allows of the kinds 0 and 2, not only what the writer
/// writes.
enum WireReader {
    enum Value: Equatable {
        case number(UInt64)
        case bytes([UInt8])
    }

    struct Field: Equatable {
        var number: UInt64
        var value: Value
    }

    struct Bad: Error, Equatable { let what: String }

    static func fields(of message: [UInt8]) throws -> [Field] {
        var rest = message[...]
        var fields: [Field] = []
        while !rest.isEmpty {
            // "Message Structure": the field's number and three bits of kind.
            let tag = try number(&rest)
            guard tag >> 3 > 0 else { throw Bad(what: "a field without a number") }
            switch tag & 7 {
            case 0:
                fields.append(Field(number: tag >> 3, value: .number(try number(&rest))))
            case 2:
                // "Length-Delimited Records".
                let count = try number(&rest)
                guard count <= UInt64(rest.count) else { throw Bad(what: "a length beyond the end") }
                fields.append(Field(number: tag >> 3, value: .bytes(Array(rest.prefix(Int(count))))))
                rest = rest.dropFirst(Int(count))
            default:
                throw Bad(what: "a field of kind \(tag & 7)")
            }
        }
        return fields
    }

    /// "Base 128 Varints": seven bits to a byte, the low ones first; the top
    /// bit says that another byte follows. Ten bytes hold 64 bits.
    private static func number(_ rest: inout ArraySlice<UInt8>) throws -> UInt64 {
        var value: UInt64 = 0
        for place in 0..<10 {
            guard let byte = rest.popFirst() else { throw Bad(what: "a number that is cut off") }
            value |= UInt64(byte & 0x7f) << UInt64(7 * place)
            if byte & 0x80 == 0 { return value }
        }
        throw Bad(what: "a number of more than ten bytes")
    }

    /// Every number of a message with the way to it, such as `5.3.2.1`, in
    /// the order of the bytes. `inside`: the ways that lead to a message.
    /// Bytes that are none of these stay as they are, under their way.
    static func leaves(of message: [UInt8], inside: Set<String>, under way: String = "") throws -> [Leaf] {
        try fields(of: message).flatMap { field -> [Leaf] in
            let here = way.isEmpty ? "\(field.number)" : "\(way).\(field.number)"
            guard case .bytes(let bytes) = field.value, inside.contains(here) else {
                return [Leaf(way: here, value: field.value)]
            }
            return try leaves(of: bytes, inside: inside, under: here)
        }
    }

    struct Leaf: Equatable, CustomStringConvertible {
        var way: String
        var value: Value

        init(way: String, value: Value) {
            self.way = way
            self.value = value
        }

        init(_ way: String, _ number: UInt64) { self.init(way: way, value: .number(number)) }

        var description: String {
            switch value {
            case .number(let number): "\(way) = \(number)"
            case .bytes(let bytes): "\(way): \(bytes.count) bytes"
            }
        }
    }
}

/// A proposal of ours, taken apart again: the list by the system's own
/// reader, the packed part by zlib, and the message by `WireReader`.
struct ReadProposal {
    /// Every name in the list.
    var names: Set<String>
    var mode: Int
    var packed: [UInt8]
    var message: [UInt8]
    var call: String

    /// The source identifier of ours: field 1 of the stream, which is field
    /// 3 of the sound's message and 5 of the picture's.
    var source: UInt32
    var isSound: Bool

    init(_ list: [UInt8]) throws {
        var format = PropertyListSerialization.PropertyListFormat.xml
        let read = try PropertyListSerialization.propertyList(from: Data(list), format: &format)
        guard format == .binary, let items = read as? [String: Any],
              let mode = items["avcMediaStreamNegotiatorMode"] as? Int,
              let packed = items["avcMediaStreamNegotiatorMediaBlob"] as? Data,
              let call = items["avcMediaStreamOptionCallID"] as? String else {
            throw WireReader.Bad(what: "a list without its entries")
        }
        names = Set(items.keys)
        self.mode = mode
        self.packed = [UInt8](packed)
        self.call = call
        message = try Self.unpacked(self.packed)
        let streams = try WireReader.fields(of: message).filter { [3, 5].contains($0.number) }
        guard streams.count == 1, case .bytes(let stream) = streams[0].value,
              let first = try WireReader.fields(of: stream).first, first.number == 1,
              case .number(let source) = first.value, let source = UInt32(exactly: source) else {
            throw WireReader.Bad(what: "a message without its stream")
        }
        self.source = source
        isSound = streams[0].number == 3
    }

    /// One whole zlib stream and nothing behind it.
    static func unpacked(_ bytes: [UInt8]) throws -> [UInt8] {
        guard let inflater = Inflater(named: "test") else { throw WireReader.Bad(what: "no zlib") }
        var room = [UInt8](repeating: 0, count: 65_536)
        let step = try bytes.withUnsafeBytes { bytes in
            try room.withUnsafeMutableBytes { try inflater.inflate(bytes, into: $0) }
        }
        guard step.ended, step.consumed == bytes.count else {
            throw WireReader.Bad(what: "no whole zlib stream")
        }
        return Array(room[..<step.written])
    }
}
