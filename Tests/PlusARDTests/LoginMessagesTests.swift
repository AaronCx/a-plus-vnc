import Foundation
import XCTest
@testable import PlusARD

/// The messages of login type 33 against docs/protocol/ard.md 34.3, and the
/// refusals of 5.4, 5.6 and 5.9 one by one.
final class LoginMessagesTests: XCTestCase {
    private var vectors: [String: [UInt8]] = [:]
    private var small: [String: [UInt8]] = [:]

    override func setUpWithError() throws {
        vectors = try Notes.vectors(after: "### 34.3")
        small = try Notes.vectors(after: "### 34.2")
    }

    /// The limits opened for the small group of 34.2 (row 8 would refuse it).
    private var smallLimits: ARDLimits {
        var limits = ARDLimits.standard
        limits.trustedPrime = small["N"] ?? []
        return limits
    }

    private func body(after first: [UInt8]) -> [UInt8] { Array(first.dropFirst(4)) }

    private func field(_ message: [UInt8]) -> Int { Int(LoginMessages.number(message, at: 0, width: 4)) }

    // MARK: What we send

    func testTheKeyRequestIsFormAAndLeavesWithItsTypeByte() {
        XCTAssertEqual(LoginMessages.keyRequest, vectors["key request, form A"])
        XCTAssertEqual(LoginMessages.typeAndKeyRequest, [33] + (vectors["key request, form A"] ?? []))
        XCTAssertEqual(LoginMessages.typeAndKeyRequest.count, 15)
    }

    func testTheNameBlockAndTheHello() throws {
        var block: [UInt8] = []
        Array("ann".utf8).withUnsafeBytes { LoginMessages.nameBlock($0, into: &block) }
        XCTAssertEqual(block, vectors["name to encrypt"])
        let key = TestKey.shared
        let host = try XCTUnwrap(HostKey(der: key.der, bits: ARDLimits.standard.rsaKeyBits))
        let encrypted = try XCTUnwrap(block.withUnsafeBytes { host.encrypt($0) })
        XCTAssertEqual(encrypted.count, 256)
        XCTAssertEqual(key.decrypt(encrypted), block)
        // The padding is new every time.
        XCTAssertNotEqual(block.withUnsafeBytes { host.encrypt($0) }, encrypted)
        let hello = try XCTUnwrap(LoginMessages.hello(encrypted: encrypted))
        XCTAssertEqual(Array(hello.prefix(14)), vectors["hello, first 14"])
        XCTAssertEqual(hello.count, 654)
        XCTAssertTrue(hello[270...].allSatisfy { $0 == 0 })
        XCTAssertNil(LoginMessages.hello(encrypted: [UInt8](repeating: 1, count: 641)))
    }

    func testOurProofUpToItsFiller() throws {
        let random: [UInt8] = Array(0xc0...0xcf)
        let message = try XCTUnwrap(LoginMessages.proofMessage(
            publicValue: small["A"] ?? [], proof: small["our proof"] ?? [], options: Notes.optionText, random: random))
        let expected = try XCTUnwrap(vectors["proof, up to filler"])
        XCTAssertEqual(Array(message.prefix(expected.count)), expected)
        XCTAssertEqual(message.count, expected.count + 384)
        XCTAssertTrue(message[expected.count...].allSatisfy { $0 == 0 })
    }

    // MARK: The key reply

    func testAKeyReplyWithAndWithoutItsZeroByte() throws {
        let key = TestKey.shared
        XCTAssertEqual(key.der.count, 294)
        var reply = try XCTUnwrap(vectors["key reply, first 10"])
        reply += key.der + [0]
        let read = try LoginMessages.readKeyReply(field: field(reply), body: body(after: reply))
        XCTAssertEqual(read.der, key.der)
        XCTAssertEqual(read.mark, [0, 1, 0, 0])
        // Without the zero byte: a field one less.
        var short = reply.dropLast().map { $0 }
        short[3] -= 1
        XCTAssertEqual(try LoginMessages.readKeyReply(field: field(short), body: body(after: short)).der, key.der)
        // Row 3: a key size of 0, and one beyond the field less 6.
        var none = reply
        none[8] = 0
        none[9] = 0
        XCTAssertThrowsError(try LoginMessages.readKeyReply(field: field(none), body: body(after: none)))
        var over = reply
        over[8] = 0x01
        over[9] = 0x28
        XCTAssertThrowsError(try LoginMessages.readKeyReply(field: field(over), body: body(after: over)))
    }

    func testTheSystemTakesKeysOfBothFormsAndOnlyOfTheAllowedSizes() throws {
        let key = TestKey.shared
        XCTAssertNotNil(HostKey(der: key.der, bits: 2_048...4_096))
        XCTAssertNotNil(HostKey(der: key.bare, bits: 2_048...4_096))
        XCTAssertNil(HostKey(der: Array(key.der.dropLast()), bits: 2_048...4_096))
        XCTAssertNil(HostKey(der: key.der, bits: 3_072...4_096))
        XCTAssertNil(HostKey(der: [0x30, 0x03, 0x02, 0x01, 0x05], bits: 2_048...4_096))
        let big = try XCTUnwrap(TestKey(bits: 4_096))
        XCTAssertEqual(big.der.count, 550)
        XCTAssertEqual(HostKey(der: big.der, bits: 2_048...4_096)?.blockSize, 512)
        XCTAssertEqual(HostKey(der: key.der, bits: 2_048...4_096)?.digest, Digest.sha256(key.der))
    }

    // MARK: The challenge

    func testTheChallengeOfTheVectors() throws {
        let challenge = try XCTUnwrap(vectors["challenge"])
        let payload = try XCTUnwrap(LoginMessages.readFrame(field: field(challenge), body: body(after: challenge)))
        let read = try LoginMessages.readChallenge(payload, limits: smallLimits)
        XCTAssertEqual(read.prime, small["N"])
        XCTAssertEqual(read.generator, [5])
        XCTAssertEqual(read.salt, small["salt"])
        XCTAssertEqual(read.hostPublic, small["B"])
        XCTAssertEqual(read.rounds, 1_000)
        XCTAssertEqual(read.options, Notes.optionText)
        // The real limits do not trust the small group.
        XCTAssertThrowsError(try LoginMessages.readChallenge(payload, limits: .standard))
    }

    /// The challenge's payload with one block changed.
    private func challenge(control: [UInt8] = [0], prime: [UInt8]? = nil, generator: [UInt8] = [5],
                           salt: [UInt8]? = nil, hostPublic: [UInt8]? = nil, rounds: UInt64 = 1_000,
                           options: [UInt8] = Notes.optionText) -> [UInt8] {
        func long(_ bytes: [UInt8]) -> [UInt8] { [UInt8(bytes.count >> 8), UInt8(bytes.count & 0xff)] + bytes }
        var payload = control + long(prime ?? small["N"]!) + long(generator)
        let salt = salt ?? small["salt"]!
        payload += [UInt8(salt.count)] + salt + long(hostPublic ?? small["B"]!)
        payload += (0..<8).map { UInt8(truncatingIfNeeded: rounds >> (56 - 8 * $0)) }
        return payload + long(options)
    }

    private func refused(_ payload: [UInt8], file: StaticString = #filePath, line: UInt = #line) -> LoginMessages.Problem? {
        do {
            _ = try LoginMessages.readChallenge(payload, limits: smallLimits)
            XCTFail("accepted", file: file, line: line)
            return nil
        } catch {
            return error
        }
    }

    func testEveryBoundOfTheChallenge() throws {
        XCTAssertNoThrow(try LoginMessages.readChallenge(challenge(), limits: smallLimits))
        let prime = small["N"]!
        var flipped = prime
        flipped[7] ^= 0x10
        var primeLessOne = prime
        primeLessOne[15] -= 1
        var primeLessTwo = prime
        primeLessTwo[15] -= 2
        let mismatches: [[UInt8]] = [
            challenge(control: [1]),
            challenge(prime: flipped),
            challenge(prime: [0] + prime),
            challenge(generator: [2]),
            challenge(generator: []),
            challenge(generator: [1, 5]),
            challenge(salt: [UInt8](repeating: 7, count: 15)),
            challenge(hostPublic: [1]),
            challenge(hostPublic: [0, 0, 1]),
            challenge(hostPublic: []),
            challenge(hostPublic: primeLessOne),
            challenge(hostPublic: prime),
            challenge(hostPublic: [1] + prime),
            challenge(rounds: 0),
            challenge(options: Array("mda=SHA-512,replay_detection".utf8)),
            challenge(options: Array("mda=SHA-512x,kdf=SALTED-SHA512-PBKDF2".utf8)),
            challenge(options: Notes.optionText + [0x0a]),
            challenge(options: [UInt8](repeating: 0x61, count: 1_025)),
            challenge() + [0],
            Array(challenge().dropLast()),
        ]
        for (index, payload) in mismatches.enumerated() {
            guard case .mismatch = refused(payload) else { return XCTFail("case \(index) was not a mismatch") }
        }
        XCTAssertNoThrow(try LoginMessages.readChallenge(challenge(hostPublic: [2]), limits: smallLimits))
        XCTAssertNoThrow(try LoginMessages.readChallenge(challenge(hostPublic: primeLessTwo), limits: smallLimits))
        XCTAssertNoThrow(try LoginMessages.readChallenge(challenge(generator: [0, 5]), limits: smallLimits))
        XCTAssertNoThrow(try LoginMessages.readChallenge(challenge(rounds: 5_000_000), limits: smallLimits))
        XCTAssertEqual(refused(challenge(rounds: 5_000_001)), .tooMuchWork(rounds: 5_000_001))
    }

    // MARK: Frames

    func testFramesWhoseCountsDoNotFit() throws {
        let refusal = try XCTUnwrap(vectors["refusal"])
        XCTAssertNil(try LoginMessages.readFrame(field: field(refusal), body: body(after: refusal)))
        // c not the field less 6; c of 1 to 3; p not c less 4.
        let wrong: [[UInt8]] = [
            [0, 0, 0, 2, 0, 9, 0, 0, 0, 5, 1, 2, 3],
            [0, 0, 0, 2, 0, 1, 0],
            [0, 0, 0, 2, 0, 5, 0, 0, 0, 2, 9],
        ]
        for body in wrong {
            XCTAssertThrowsError(try LoginMessages.readFrame(field: body.count, body: body), "\(body)")
        }
        // A body shorter than its field is not read.
        XCTAssertThrowsError(try LoginMessages.readFrame(field: 10, body: [0, 0, 0, 2, 0, 0]))
    }

    func testTheMacsFinalFrame() throws {
        let final = try XCTUnwrap(vectors["final frame"])
        let payload = try XCTUnwrap(LoginMessages.readFrame(field: field(final), body: body(after: final)))
        let read = try LoginMessages.readHostProof(payload)
        XCTAssertEqual(read.proof, small["the Mac's proof"])
        XCTAssertEqual(read.number, 0)
        // A proof of another length is read as it is, for the comparison
        // to refuse; a block that runs over, or bytes left over, are not.
        XCTAssertEqual(try LoginMessages.readHostProof([2, 7, 7, 0, 0, 0, 0, 0, 0, 0]).proof, [7, 7])
        XCTAssertThrowsError(try LoginMessages.readHostProof(payload + [0]))
        XCTAssertThrowsError(try LoginMessages.readHostProof([70, 1, 2]))
    }

    func testTheComparisonLooksAtEveryByte() {
        XCTAssertTrue(LoginMessages.equalInFull([1, 2, 3], [1, 2, 3]))
        XCTAssertFalse(LoginMessages.equalInFull([1, 2, 3], [1, 2, 4]))
        XCTAssertFalse(LoginMessages.equalInFull([1, 2, 3], [1, 2]))
        XCTAssertFalse(LoginMessages.equalInFull([], [0]))
    }
}
