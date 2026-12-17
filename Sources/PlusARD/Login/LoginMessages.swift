import Foundation

/// The messages of login type 33 (docs/protocol/ard.md 5.2 to 5.9), as pure
/// functions from values to bytes and from bytes to values. Each reader
/// checks its sizes before it uses them (32, rows 2 to 13), and leaves the
/// decisions that depend on where the login is to `AppleOpening`.
enum LoginMessages {
    /// What a reader found that these notes do not describe: the field and
    /// the numbers, never the bytes.
    enum Problem: Error, Equatable {
        case mismatch(String)
        /// Row 12: more rounds than the limit (no other login may follow).
        case tooMuchWork(rounds: UInt64)
    }

    // MARK: What we send

    /// The login envelope (5.3): a count of what follows, version and mark,
    /// the kind, how many bytes of the content mean something, the content.
    static func envelope(kind: UInt16, used: UInt16, content: [UInt8]) -> [UInt8] {
        var body = ARDNumbers.Envelope.versionAndMark
        ARDNumbers.append(kind, to: &body)
        ARDNumbers.append(used, to: &body)
        body += content
        var message: [UInt8] = []
        ARDNumbers.append(UInt32(body.count), to: &message)
        return message + body
    }

    /// The key request, form A (5.4): an envelope of kind 0 with nothing
    /// in it. Form B is never built.
    static let keyRequest = envelope(kind: ARDNumbers.Envelope.kindKeyRequest, used: 0, content: [])

    /// The type byte and the key request, the 15 bytes that leave in one
    /// piece (5.2).
    static let typeAndKeyRequest = [ARDNumbers.LoginType.srp] + keyRequest

    /// What the hello encrypts (5.5), written into `into`, which the caller
    /// wipes: a count, the name's length, the name, an empty long block and
    /// an empty short block. `name` is at most 234 bytes (row 75).
    static func nameBlock(_ name: UnsafeRawBufferPointer, into block: inout [UInt8]) {
        block.removeAll(keepingCapacity: true)
        block.reserveCapacity(name.count + 11)
        ARDNumbers.append(UInt32(name.count + 7), to: &block)
        ARDNumbers.append(UInt32(name.count), to: &block)
        block.append(contentsOf: name)
        block += [0, 0, 0]
    }

    /// The hello (5.5): the encrypted block and zeros, 640 bytes of
    /// content, the block's size at offset 12. Nil for a block above 640
    /// bytes.
    static func hello(encrypted block: [UInt8]) -> [UInt8]? {
        let size = ARDNumbers.Login.helloContentBytes
        guard block.count <= size, let used = UInt16(exactly: block.count) else { return nil }
        let content = block + [UInt8](repeating: 0, count: size - block.count)
        return envelope(kind: ARDNumbers.Envelope.kindLogin, used: used, content: content)
    }

    /// Our proof's message (5.8): the inner part with its size in front,
    /// then 384 zero bytes. The inner part: A full, our proof, the option
    /// text exactly as the challenge had it, and our random block.
    static func proofMessage(publicValue: [UInt8], proof: [UInt8], options: [UInt8], random: [UInt8]) -> [UInt8]? {
        guard let aLength = UInt16(exactly: publicValue.count), let proofLength = UInt8(exactly: proof.count),
              let optionsLength = UInt16(exactly: options.count),
              let randomLength = UInt8(exactly: random.count) else { return nil }
        var inner: [UInt8] = []
        ARDNumbers.append(aLength, to: &inner)
        inner += publicValue
        inner.append(proofLength)
        inner += proof
        ARDNumbers.append(optionsLength, to: &inner)
        inner += options
        inner.append(randomLength)
        inner += random
        var content: [UInt8] = []
        ARDNumbers.append(UInt32(inner.count), to: &content)
        content += inner
        guard let used = UInt16(exactly: content.count) else { return nil }
        content += [UInt8](repeating: 0, count: ARDNumbers.Login.proofFillerBytes)
        return envelope(kind: ARDNumbers.Envelope.kindLogin, used: used, content: content)
    }

    // MARK: What the Mac sends

    /// A big-endian number of the bytes at `at`.
    static func number(_ bytes: [UInt8], at: Int, width: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in at..<(at + width) { value = value << 8 | UInt64(bytes[index]) }
        return value
    }

    /// The key reply after its first field (5.4): the bytes at offset 4,
    /// the key's size n, the key, and whatever the field still covers (the
    /// zero byte). `field` has passed row 2; `body` is its bytes.
    static func readKeyReply(field: Int, body: [UInt8]) throws(Problem) -> (der: [UInt8], mark: [UInt8]) {
        guard body.count == field, field >= 6 else { throw .mismatch("key reply of \(field) bytes") }
        let size = Int(number(body, at: 4, width: 2))
        // Row 3: at least 1, at most the field less 6.
        guard size >= 1, size <= field - 6 else { throw .mismatch("key size \(size) in a reply of \(field)") }
        return (Array(body[6..<(6 + size)]), Array(body[0..<4]))
    }

    /// A login frame after its first field (5.6), `field` already within
    /// row 5. Nil: the frame of 6 bytes with c of 0, the empty one a Mac
    /// refuses with. Otherwise the payload, whose counts end at the frame's
    /// last byte.
    static func readFrame(field: Int, body: [UInt8]) throws(Problem) -> [UInt8]? {
        guard body.count == field, field >= 6 else { throw .mismatch("frame of \(field) bytes") }
        let c = Int(number(body, at: 4, width: 2))
        // Row 6: c is the field less 6, at least 4 unless the field is 6.
        guard c == field - 6 else { throw .mismatch("frame count \(c) in a frame of \(field)") }
        if c == 0 { return nil }
        guard c >= 4 else { throw .mismatch("frame count \(c)") }
        let p = Int(number(body, at: 6, width: 4))
        guard p == c - 4 else { throw .mismatch("payload count \(p) for a count of \(c)") }
        return Array(body[10...])
    }

    /// How one block of a payload is written (2.4).
    enum Block {
        /// U16 length, then that many bytes.
        case long
        /// U8 length, then that many bytes.
        case short
        case fixed(Int)
    }

    /// The blocks of `payload`, one after another; each ends within the
    /// payload and nothing is left over (row 7).
    static func blocks(_ payload: [UInt8], _ layout: [Block]) throws(Problem) -> [[UInt8]] {
        var at = 0
        var result: [[UInt8]] = []
        for (index, kind) in layout.enumerated() {
            let size: Int
            switch kind {
            case .long:
                guard at + 2 <= payload.count else { throw .mismatch("block \(index + 1) has no length") }
                size = Int(number(payload, at: at, width: 2))
                at += 2
            case .short:
                guard at + 1 <= payload.count else { throw .mismatch("block \(index + 1) has no length") }
                size = Int(payload[at])
                at += 1
            case .fixed(let fixed):
                size = fixed
            }
            guard at + size <= payload.count else { throw .mismatch("block \(index + 1) runs past the payload") }
            result.append(Array(payload[at..<(at + size)]))
            at += size
        }
        guard at == payload.count else { throw .mismatch("\(payload.count - at) bytes after the last block") }
        return result
    }

    /// The challenge's values (5.6), each within its row.
    struct Challenge: Equatable {
        /// The prime, equal to the trusted one.
        var prime: [UInt8]
        /// g's block as it came.
        var generator: [UInt8]
        var salt: [UInt8]
        /// B's block as it came: 1 to 512 bytes.
        var hostPublic: [UInt8]
        var rounds: UInt64
        /// The option text, sent back exactly as it came (5.8).
        var options: [UInt8]
    }

    /// The challenge from its payload (5.6; 32 rows 7 to 13). The prime is
    /// compared with `limits.trustedPrime` over all its bytes, before
    /// anything else is read from the values.
    static func readChallenge(_ payload: [UInt8], limits: ARDLimits) throws(Problem) -> Challenge {
        let parts = try blocks(payload, [.fixed(1), .long, .long, .short, .long, .fixed(8), .long])
        guard parts[0] == [0] else { throw .mismatch("control \(parts[0].first ?? 0)") }
        let prime = parts[1]
        // Row 8: the size and every bit (5.6, "The comparison").
        guard prime.count == limits.trustedPrime.count, equalInFull(prime, limits.trustedPrime) else {
            throw .mismatch("a prime of \(prime.count) bytes that is not the trusted one, digest \(digestStart(prime))")
        }
        // Row 9: 1 to 512 bytes whose value is 5.
        let generator = parts[2]
        guard limits.generatorBytes.contains(generator.count), generator.last == ARDNumbers.generator,
              generator.dropLast().allSatisfy({ $0 == 0 }) else {
            throw .mismatch("a generator block of \(generator.count) bytes that is not 5")
        }
        // Row 10.
        let salt = parts[3]
        guard limits.saltBytes.contains(salt.count) else { throw .mismatch("a salt of \(salt.count) bytes") }
        // Row 11: above 1 and below N less 1.
        let hostPublic = parts[4]
        guard limits.publicValueBytes.contains(hostPublic.count), hostPublic.count <= prime.count,
              isAboveOne(hostPublic), isBelowPrimeLessOne(hostPublic, prime: prime) else {
            throw .mismatch("B of \(hostPublic.count) bytes out of range")
        }
        // Row 12.
        let rounds = number(parts[5], at: 0, width: 8)
        guard rounds >= limits.rounds.lowerBound else { throw .mismatch("\(rounds) rounds") }
        guard rounds <= limits.rounds.upperBound else { throw .tooMuchWork(rounds: rounds) }
        // Row 13: printable ASCII, with both items of 5.6 among its
        // comma-separated items.
        let options = parts[6]
        guard options.count <= limits.optionTextBytes, options.allSatisfy({ (0x20...0x7e).contains($0) }) else {
            throw .mismatch("an option text of \(options.count) bytes")
        }
        let items = String(decoding: options, as: UTF8.self).split(separator: ",").map(String.init)
        for wanted in ARDNumbers.optionItems where !items.contains(wanted) {
            throw .mismatch("an option text without \(wanted)")
        }
        return Challenge(prime: prime, generator: generator, salt: salt, hostPublic: hostPublic, rounds: rounds,
                         options: options)
    }

    /// The Mac's proof and the number after it (5.9). The proof is returned
    /// at whatever length it came; anything else that does not read is a
    /// mismatch.
    static func readHostProof(_ payload: [UInt8]) throws(Problem) -> (proof: [UInt8], number: UInt32) {
        let parts = try blocks(payload, [.short, .short, .long, .fixed(ARDNumbers.Login.trailingNumberBytes)])
        return (parts[0], UInt32(number(parts[3], at: 0, width: 4)))
    }

    // MARK: Helpers

    /// True when the two are equal, having looked at every byte whatever
    /// the first ones say.
    static func equalInFull(_ one: [UInt8], _ other: [UInt8]) -> Bool {
        guard one.count == other.count else { return false }
        var difference: UInt8 = 0
        for index in one.indices { difference |= one[index] ^ other[index] }
        return difference == 0
    }

    /// The same, with the second where it lies, so that a secret is not
    /// copied to be compared.
    static func equalInFull(_ one: [UInt8], _ other: UnsafeRawBufferPointer) -> Bool {
        guard one.count == other.count else { return false }
        var difference: UInt8 = 0
        for index in one.indices { difference |= one[index] ^ other[index] }
        return difference == 0
    }

    /// The value of the big-endian bytes is above 1.
    static func isAboveOne(_ value: [UInt8]) -> Bool {
        guard let last = value.last else { return false }
        return value.dropLast().contains { $0 != 0 } || last > 1
    }

    /// The value is below `prime` less 1. The prime is odd, so `prime` less
    /// 1 differs from it only in its last byte.
    static func isBelowPrimeLessOne(_ value: [UInt8], prime: [UInt8]) -> Bool {
        guard value.count <= prime.count, let last = prime.last, last & 1 == 1 else { return false }
        var limit = prime
        limit[limit.count - 1] = last - 1
        let padded = [UInt8](repeating: 0, count: prime.count - value.count) + value
        for index in padded.indices where padded[index] != limit[index] {
            return padded[index] < limit[index]
        }
        return false
    }

    /// The first 16 hexadecimal digits of the SHA-256 digest of `bytes`, for
    /// a log line (5.6).
    static func digestStart(_ bytes: [UInt8]) -> String {
        Digest.sha256(bytes).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
