import CommonCrypto
import CryptoKit
import Foundation

/// Protected media packets as a Mac makes them (docs/protocol/ard.md 22),
/// computed in a second way that shares no code with the client: AES one
/// block at a time, the counter written out block by block, HMAC put
/// together from SHA-1. What the client opens was not made by the client.
struct PacketMaker {
    /// The six derived keys, by their label (22.2).
    let keys: [[UInt8]]

    init(keys: [[UInt8]]) { self.keys = keys }

    init(mediaKey: [UInt8]) {
        keys = [32, 20, 14, 32, 20, 14].enumerated().map { label, count in
            var block = Array(mediaKey[32..<46]) + [0, 0]
            block[7] ^= UInt8(label)
            return Self.stream(key: Array(mediaKey[0..<32]), from: block, count: count)
        }
    }

    /// A media packet: the header with its optional parts, then the content.
    func media(_ header: [UInt8], _ content: [UInt8], rollover: UInt32) -> [UInt8] {
        let place = UInt64(rollover) << 16 | UInt64(header[2]) << 8 | UInt64(header[3])
        let block = Self.block(salt: keys[2], source: Array(header[8..<12]), number: place)
        let body = header + Self.combined(content, Self.stream(key: keys[0], from: block, count: content.count))
        return body + Self.hmac(keys[1], body + Self.bytes(UInt64(rollover), 4)).prefix(10)
    }

    /// A packet of reports, with its number and its tag behind it (22.6).
    func report(_ plain: [UInt8], number: UInt32, encrypted: Bool = true) -> [UInt8] {
        let block = Self.block(salt: keys[5], source: Array(plain[4..<8]), number: UInt64(number))
        let rest = Array(plain[8...])
        let hidden = encrypted ? Self.combined(rest, Self.stream(key: keys[3], from: block, count: rest.count)) : rest
        let body = plain[0..<8] + hidden + Self.bytes(UInt64(number) | (encrypted ? 1 << 31 : 0), 4)
        return body + Self.hmac(keys[4], Array(body)).prefix(10)
    }

    /// A header of 12 bytes with payload type 100.
    static func header(source: UInt32, sequence: UInt16, first: UInt8 = 0x80, time: UInt32 = 0) -> [UInt8] {
        [first, 100] + bytes(UInt64(sequence), 2) + bytes(UInt64(time), 4) + bytes(UInt64(source), 4)
    }

    /// The counter block of 22.3, a byte at a time.
    static func block(salt: [UInt8], source: [UInt8], number: UInt64) -> [UInt8] {
        var block = salt + [0, 0]
        for index in 0..<4 { block[4 + index] ^= source[index] }
        for (index, byte) in bytes(number, 6).enumerated() { block[8 + index] ^= byte }
        return block
    }

    static func stream(key: [UInt8], from first: [UInt8], count: Int) -> [UInt8] {
        var blocks: [UInt8] = []
        for index in 0..<((count + 15) / 16) {
            // The last two bytes begin at zero in every block of 22.
            blocks += first[0..<14] + [UInt8(index >> 8), UInt8(index & 0xff)]
        }
        guard !blocks.isEmpty else { return [] }
        var out = [UInt8](repeating: 0, count: blocks.count)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                             key, key.count, nil, blocks, blocks.count, &out, out.count, &moved)
        precondition(status == kCCSuccess && moved == blocks.count)
        return Array(out[0..<count])
    }

    static func hmac(_ key: [UInt8], _ message: [UInt8]) -> [UInt8] {
        let padded = key + [UInt8](repeating: 0, count: 64 - key.count)
        let inner = Insecure.SHA1.hash(data: padded.map { $0 ^ 0x36 } + message)
        return Array(Insecure.SHA1.hash(data: padded.map { $0 ^ 0x5c } + Array(inner)))
    }

    static func bytes(_ value: UInt64, _ count: Int) -> [UInt8] {
        (0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    private static func combined(_ one: [UInt8], _ other: [UInt8]) -> [UInt8] {
        zip(one, other).map { $0 ^ $1 }
    }
}
