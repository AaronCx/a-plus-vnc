import Foundation
import RemoteCore
import Synchronization
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// The opening of a Mac's session, state by state (design 3.1), against the
/// vectors of docs/protocol/ard.md 34.2 to 34.5: a whole login in the small
/// group, cut at every byte, and every way it can end, each with the login's
/// progress.
final class AppleOpeningTests: XCTestCase {
    private var small: [String: [UInt8]] = [:]
    private var login: [String: [UInt8]] = [:]
    private var records: [String: [UInt8]] = [:]
    private var clear: [String: [UInt8]] = [:]

    override func setUpWithError() throws {
        small = try Notes.vectors(after: "### 34.2")
        login = try Notes.vectors(after: "### 34.3")
        records = try Notes.vectors(after: "### 34.4")
        clear = try Notes.vectors(after: "### 34.5")
    }

    /// A record layer that only keeps the keys it was made from.
    private final class KeptKeys: RecordLayer {
        let keys: [UInt8]
        /// The opening's own buffer, to see that it is wiped.
        let buffer: SecretBuffer
        init(_ keys: SessionKeys) {
            self.keys = keys.bytes.bytes
            buffer = keys.bytes
        }
        func append(_ bytes: ChunkSlice) {}
        func nextRecord(ledger: ChunkLedger) -> Result<Chunk?, RFBFailure> { .success(nil) }
        func seal(_ message: [UInt8]) -> [UInt8]? { message }
        var bufferedBytes: Int { 0 }
    }

    private static func source(_ blocks: [[UInt8]]) -> @Sendable (UnsafeMutableRawBufferPointer) -> Bool {
        let left = Mutex(blocks)
        return { buffer in
            left.withLock { blocks in
                guard !blocks.isEmpty, blocks[0].count == buffer.count else { return false }
                let block = blocks.removeFirst()
                for index in block.indices { buffer[index] = block[index] }
                return true
            }
        }
    }

    private func opening(_ change: (inout AppleOpening.Settings) -> Void = { _ in }) -> AppleOpening {
        var limits = ARDLimits.standard
        limits.trustedPrime = small["N"] ?? []
        let a = [UInt8](repeating: 0, count: 48) + (small["a"] ?? [])
        var settings = AppleOpening.Settings(limits: limits, encodings: ARDNumbers.standardEncodings,
                                             random: Self.source([a, Array(0xc0...0xcf)]),
                                             makeRecords: { keys in KeptKeys(keys) })
        change(&settings)
        return AppleOpening(settings: settings)
    }

    // MARK: What the Mac sends

    private let greeting = Array("RFB 003.889\n".utf8)
    private let list: [UInt8] = [4, 30, 33, 36, 35]
    private var keyReply: [UInt8] { (login["key reply, first 10"] ?? []) + TestKey.shared.der + [0] }
    private var challenge: [UInt8] { login["challenge"] ?? [] }
    private var final: [UInt8] { login["final frame"] ?? [] }
    private let accepted: [UInt8] = [0, 0, 0, 0]
    /// 64 by 48, the 32-bit format, and a name field of 22 bytes in front
    /// of the name, as a Mac sends it (7.1).
    private var serverInit: [UInt8] {
        let prefix: [UInt8] = [0, 0, 0, 0, 0, 0, 3, 9, 4, 1, 7, 2] + [UInt8](repeating: 0, count: 10)
        let field = prefix + Array("Mac1".utf8)
        let format: [UInt8] = [0x20, 0x18, 0x00, 0x01, 0x00, 0xff, 0x00, 0xff, 0x00, 0xff, 0x10, 0x08, 0, 0, 0, 0]
        return [0x00, 0x40, 0x00, 0x30] + format + [0, 0, 0, UInt8(field.count)] + field
    }
    private var stream: [UInt8] { records["in one stream"] ?? [] }

    private var wholeMac: [UInt8] {
        greeting + list + keyReply + challenge + final + accepted + serverInit + stream
    }

    // MARK: The whole login

    private func assertTheWholeLogin(_ driver: OpeningDriver, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(driver.failure, "\(String(describing: driver.failure))", file: file, line: line)
        guard driver.written.count == 10 else {
            return XCTFail("\(driver.written.count) writes", file: file, line: line)
        }
        XCTAssertEqual(driver.written[0], .bytes(greeting), file: file, line: line)
        XCTAssertEqual(driver.written[1], .alone([33] + (login["key request, form A"] ?? [])), file: file, line: line)
        guard case .bytes(let hello) = driver.written[2] else { return XCTFail("no hello", file: file, line: line) }
        XCTAssertEqual(Array(hello.prefix(14)), login["hello, first 14"], file: file, line: line)
        XCTAssertEqual(TestKey.shared.decrypt(Array(hello[14..<270])), login["name to encrypt"], file: file, line: line)
        guard case .bytes(let proof) = driver.written[3] else { return XCTFail("no proof", file: file, line: line) }
        let expected = login["proof, up to filler"] ?? []
        XCTAssertEqual(Array(proof.prefix(expected.count)), expected, file: file, line: line)
        XCTAssertEqual(driver.written[4], .bytes([0xc1]), file: file, line: line)
        let step8 = driver.written[5...8].flatMap { written -> [UInt8] in
            if case .bytes(let bytes) = written { return bytes } else { return [] }
        }
        let wanted = ["viewer description", "encryption request", "control mode", "SetEncodings, ours"]
        XCTAssertEqual(step8, wanted.flatMap { clear[$0] ?? [] }, file: file, line: line)
        XCTAssertEqual(step8.count, 138, file: file, line: line)
        XCTAssertEqual(driver.written[9], .bytes(clear["encryption follow-up"] ?? []), file: file, line: line)
        XCTAssertEqual(driver.events, [.hostProved(publicKeyDigest: Digest.sha256(TestKey.shared.der))],
                       file: file, line: line)
        XCTAssertEqual(driver.asked, 1, file: file, line: line)
        let kept = (driver.result?.records as? KeptKeys)?.keys
        XCTAssertEqual(kept, (records["session key"] ?? []) + (records["start block"] ?? []), file: file, line: line)
        XCTAssertEqual(driver.result?.serverInit.width, 64, file: file, line: line)
        XCTAssertEqual(driver.result?.serverInit.name, "Mac1", file: file, line: line)
        XCTAssertEqual(driver.result?.listedEncodings, ARDNumbers.standardEncodings, file: file, line: line)
    }

    private func isWiped(_ secret: SecretBytes?) -> Bool {
        secret?.withBytes { $0.allSatisfy { $0 == 0 } } ?? false
    }

    func testAWholeLoginWithTheVectors() {
        let driver = OpeningDriver(opening())
        driver.feed(wholeMac)
        assertTheWholeLogin(driver)
        // What the opening held is wiped: the name, the expected proof,
        // the login key, the session key and the start block.
        if case .namePassword(let name, let password)? = driver.lastCredential {
            XCTAssertTrue(isWiped(name))
            XCTAssertTrue(isWiped(password))
        } else {
            XCTFail("no credential")
        }
        let result = driver.lastResult as? SRPResult
        XCTAssertTrue(isWiped(result?.expectedHostProof))
        XCTAssertTrue(isWiped(result?.loginKey))
        let buffer = (driver.result?.records as? KeptKeys)?.buffer
        XCTAssertEqual(buffer?.bytes, [UInt8](repeating: 0, count: 32))
        // The record behind the key change is the session's.
        XCTAssertEqual(driver.rest, Array(stream.suffix(34)))
    }

    func testTheSameLoginCutAtEveryByte() {
        let driver = OpeningDriver(opening())
        driver.feed(wholeMac, pieces: 1)
        assertTheWholeLogin(driver)
        for size in [2, 3, 7, 13, 64, 500] {
            let cut = OpeningDriver(opening())
            cut.feed(wholeMac, pieces: size)
            assertTheWholeLogin(cut)
        }
    }

    func testNothingButTheMacsGreetingIsAnswered() {
        let driver = OpeningDriver(opening())
        driver.feed(Array("RFB 003.008\n".utf8))
        XCTAssertEqual(driver.ardFailure, ARDFailure(.notAMac, .nothingSent))
        XCTAssertTrue(driver.written.isEmpty)
    }

    // MARK: The list

    func testAListWithout33EndsBeforeAnythingIsSent() {
        let driver = OpeningDriver(opening())
        driver.feed(greeting + [3, 30, 36, 35])
        XCTAssertEqual(driver.ardFailure, ARDFailure(.noSRP(offered: [30, 36, 35]), .nothingSent))
        // At most the greeting went back, when it came in a piece of its own.
        XCTAssertTrue(driver.written.allSatisfy { $0 == .bytes(greeting) })
        let cut = OpeningDriver(opening())
        cut.feed(greeting + [3, 30, 36, 35], pieces: 12)
        XCTAssertEqual(cut.written, [.bytes(greeting)])
    }

    func testAnEmptyListEndsWithTheMacsReason() {
        let driver = OpeningDriver(opening())
        driver.feed(greeting + [0, 0, 0, 0, 4] + Array("busy".utf8))
        XCTAssertEqual(driver.ardFailure, ARDFailure(.emptyList(reason: "busy"), .nothingSent))
    }

    // MARK: The key reply

    func testTheKeyReplysBounds() {
        for first in [[0, 0, 0, 7], [0, 0, 8, 1]] as [[UInt8]] {
            let driver = OpeningDriver(opening())
            driver.feed(greeting + list + first)
            guard case .mismatch = driver.ardFailure?.kind else { return XCTFail("\(first)") }
            XCTAssertEqual(driver.ardFailure?.progress, .nothingDerivedSent)
        }
        // A key the system refuses.
        let driver = OpeningDriver(opening())
        var bad = keyReply
        bad.replaceSubrange(10..<(10 + TestKey.shared.der.count),
                            with: [UInt8](repeating: 0, count: TestKey.shared.der.count))
        driver.feed(greeting + list + bad)
        guard case .mismatch = driver.ardFailure?.kind else { return XCTFail("a bad key was taken") }
        XCTAssertEqual(driver.asked, 0)
    }

    func testACloseRightAfterTheKeyRequestIsToldApartFromOneInsideTheReply() {
        let early = OpeningDriver(opening())
        early.feed(greeting + list)
        early.streamEnds()
        XCTAssertEqual(early.ardFailure, ARDFailure(.closedAfterKeyRequest, .nothingDerivedSent))
        let late = OpeningDriver(opening())
        late.feed(greeting + list + Array(keyReply.prefix(30)))
        late.streamEnds()
        XCTAssertEqual(late.ardFailure?.progress, .nothingDerivedSent)
        guard case .mismatch = late.ardFailure?.kind else { return XCTFail("\(String(describing: late.failure))") }
    }

    func testSilenceBeforeOurProof() {
        let driver = OpeningDriver(opening())
        driver.feed(greeting + list)
        XCTAssertEqual(driver.opening.waitLimit, 5_000_000_000)
        driver.timeIsUp()
        XCTAssertEqual(driver.ardFailure, ARDFailure(.silence, .nothingDerivedSent))
    }

    // MARK: The credential

    func testTheCredentialsBoundsAndItsAbsence() {
        let cases: [(RemoteCredential?, ARDFailure.Kind)] = [
            (nil, .credentialMissing),
            (.password("xyz"), .credentialWrongKind),
            (.usernamePassword(username: "", password: "xyz"), .credentialUnusable),
            (.usernamePassword(username: String(repeating: "n", count: 235), password: "xyz"), .credentialUnusable),
            (.usernamePassword(username: "ann", password: String(repeating: "p", count: 1_025)), .credentialUnusable),
            (.usernamePassword(username: "a\u{0}n", password: "xyz"), .credentialUnusable),
            (.usernamePassword(username: "ann", password: "x\u{0}z"), .credentialUnusable),
        ]
        for (credential, kind) in cases {
            let driver = OpeningDriver(opening(), credential: credential)
            driver.feed(greeting + list + keyReply)
            XCTAssertEqual(driver.ardFailure, ARDFailure(kind, .nothingDerivedSent))
            XCTAssertEqual(driver.ardFailure?.category, .authentication)
            // Nothing of the account went out.
            XCTAssertEqual(driver.written.count, 2)
        }
        let longest = OpeningDriver(opening(), credential: .usernamePassword(
            username: String(repeating: "n", count: 234), password: String(repeating: "p", count: 1_024)))
        longest.holdsComputation = true
        longest.feed(greeting + list + keyReply + challenge)
        XCTAssertNil(longest.failure)
        XCTAssertEqual(longest.computed, 1)
    }

    // MARK: The challenge

    func testWhatCanStandInPlaceOfTheChallenge() {
        let cases: [([UInt8], ARDFailure.Kind?)] = [
            ([0, 0, 0, 0], nil),
            ([0, 0, 0, 3], .accountNotAccepted),
            (login["refusal"] ?? [], .accountNotAccepted),
            ([0, 0, 0x10, 0x01], nil),
        ]
        for (bytes, kind) in cases {
            let driver = OpeningDriver(opening())
            driver.feed(greeting + list + keyReply + bytes)
            if let kind {
                XCTAssertEqual(driver.ardFailure, ARDFailure(kind, .nothingDerivedSent), "\(bytes)")
            } else {
                guard case .mismatch = driver.ardFailure?.kind else { return XCTFail("\(bytes)") }
            }
        }
        let closed = OpeningDriver(opening())
        closed.feed(greeting + list + keyReply)
        closed.streamEnds()
        XCTAssertEqual(closed.ardFailure, ARDFailure(.accountNotAccepted, .nothingDerivedSent))
    }

    func testAChallengeWithTheRealLimitsIsRefusedBeforeAnythingIsComputed() {
        let driver = OpeningDriver(opening { $0.limits.trustedPrime = ARDNumbers.prime })
        driver.feed(greeting + list + keyReply + challenge)
        guard case .mismatch = driver.ardFailure?.kind else { return XCTFail("the small group was trusted") }
        XCTAssertEqual(driver.computed, 0)
        XCTAssertEqual(driver.written.count, 3)
    }

    func testTooManyRoundsHaveTheirOwnEnd() {
        var heavy = challenge
        // The rounds' 8 bytes lie right in front of the option text.
        let at = heavy.count - 82 - 8
        heavy.replaceSubrange(at..<(at + 8), with: [0, 0, 0, 0, 0, 0x4c, 0x4b, 0x41])
        let driver = OpeningDriver(opening())
        driver.feed(greeting + list + keyReply + heavy)
        XCTAssertEqual(driver.ardFailure, ARDFailure(.tooMuchWork(rounds: 5_000_001), .nothingDerivedSent))
        XCTAssertEqual(driver.computed, 0)
    }

    // MARK: After our proof

    private var upToTheProof: [UInt8] { greeting + list + keyReply + challenge }

    func testWhatCanFollowOurProof() {
        var wrong = final
        wrong[20] ^= 1
        var lastByte = final
        lastByte[15 + 63] ^= 0x80
        var short = final
        short.replaceSubrange(14..<15, with: [63])
        short.remove(at: 15)
        // short: the first field is now one less, its counts too.
        short[3] -= 1
        short[9] -= 1
        short[13] -= 1
        let cases: [([UInt8], ARDFailure.Kind?)] = [
            ([0, 0, 0, 0], .wrongProof),
            ([0, 0, 0, 1], .refused),
            (login["refusal"] ?? [], .refused),
            (wrong, .wrongProof),
            (lastByte, .wrongProof),
            (short, .wrongProof),
            ([0, 0, 0, 7, 0, 0, 0, 2, 0, 1, 0], nil),
            (Array(final.prefix(4)) + [0, 0, 0, 2, 0, 0x5c, 0, 0, 0, 0x57] + Array(final.dropFirst(14)), nil),
        ]
        for (bytes, kind) in cases {
            let driver = OpeningDriver(opening())
            driver.feed(upToTheProof + bytes)
            if let kind {
                XCTAssertEqual(driver.ardFailure, ARDFailure(kind, .proofSent), "\(bytes.prefix(12))")
            } else {
                XCTAssertEqual(driver.ardFailure?.progress, .proofSent)
                guard case .mismatch = driver.ardFailure?.kind else { return XCTFail("\(bytes.prefix(12))") }
            }
            // No right proof, no proved host.
            XCTAssertTrue(driver.events.isEmpty)
        }
        let silent = OpeningDriver(opening())
        silent.feed(upToTheProof)
        XCTAssertEqual(silent.opening.waitLimit, 10_000_000_000)
        silent.timeIsUp()
        XCTAssertEqual(silent.ardFailure, ARDFailure(.silence, .proofSent))
        let closed = OpeningDriver(opening())
        closed.feed(upToTheProof)
        closed.streamEnds()
        XCTAssertEqual(closed.ardFailure, ARDFailure(.refused, .proofSent))
        XCTAssertEqual(closed.ardFailure?.category, .authentication)
    }

    /// The password waits in the opening from the owner's answer to the
    /// challenge: a cancel wipes it at once, and so does letting go.
    func testACancelOrTheEndOfTheOpeningWipesThePasswordThatWaits() {
        let upToTheHello = greeting + list + keyReply
        let cancelled = OpeningDriver(opening())
        cancelled.feed(upToTheHello)
        XCTAssertEqual(cancelled.asked, 1)
        guard case .namePassword(_, let password)? = cancelled.lastCredential else { return XCTFail("no credential") }
        XCTAssertFalse(isWiped(password))
        cancelled.opening.cancel()
        XCTAssertTrue(isWiped(password))
        guard case .failure = cancelled.opening.consume(Data(challenge)) else { return XCTFail("it went on") }
        var released: OpeningDriver? = OpeningDriver(opening())
        released?.feed(upToTheHello)
        guard case .namePassword(_, let kept)? = released?.lastCredential else { return XCTFail("no credential") }
        XCTAssertFalse(isWiped(kept))
        released = nil
        XCTAssertTrue(isWiped(kept))
    }

    func testAFailureAfterOurProofWipesTheLoginKey() {
        let driver = OpeningDriver(opening())
        driver.feed(upToTheProof + [0, 0, 0, 1])
        XCTAssertEqual(driver.ardFailure?.kind, .refused)
        let result = driver.lastResult as? SRPResult
        XCTAssertTrue(isWiped(result?.expectedHostProof))
        XCTAssertTrue(isWiped(result?.loginKey))
    }

    func testAKeyOtherThanTheSavedOneIsToldAndTheLoginGoesOn() {
        let changed = RemoteSessionMode(name: "Standard (basic)", isEncrypted: true, notice: "This Mac's key has changed")
        let other = OpeningDriver(opening {
            $0.savedKeyDigest = [1, 2, 3]
            $0.modeIfKeyChanged = changed
        })
        other.feed(wholeMac)
        XCTAssertEqual(other.events.first, .mode(changed))
        XCTAssertNotNil(other.result)
        let same = OpeningDriver(opening {
            $0.savedKeyDigest = Digest.sha256(TestKey.shared.der)
            $0.modeIfKeyChanged = changed
        })
        same.feed(wholeMac)
        XCTAssertFalse(same.events.contains(.mode(changed)))
    }

    func testARightProofIsToldBeforeAnythingAfterItFails() {
        let driver = OpeningDriver(opening())
        driver.feed(upToTheProof + final + [0, 0, 0, 1])
        XCTAssertEqual(driver.events, [.hostProved(publicKeyDigest: Digest.sha256(TestKey.shared.der))])
        XCTAssertEqual(driver.ardFailure, ARDFailure(.securityResult(status: 1, reason: nil), .hostProved))
        // In one piece with its reason.
        let reasoned = OpeningDriver(opening())
        reasoned.feed(upToTheProof + final + [0, 0, 0, 1, 0, 0, 0, 2] + Array("no".utf8))
        XCTAssertEqual(reasoned.ardFailure, ARDFailure(.securityResult(status: 1, reason: "no"), .hostProved))
        XCTAssertEqual(reasoned.events.count, 1)
    }

    // MARK: ServerInit and the clear phase

    func testServerInitOutsideItsLimits() {
        var huge = serverInit
        huge.replaceSubrange(0..<4, with: [0xff, 0xff, 0x00, 0x30])
        let driver = OpeningDriver(opening())
        driver.feed(upToTheProof + final + accepted + huge)
        guard case .serverInit = driver.ardFailure?.kind else { return XCTFail("\(String(describing: driver.failure))") }
        XCTAssertEqual(driver.ardFailure?.progress, .hostProved)
    }

    func testTheNameRuleOfServerInit() {
        XCTAssertEqual(AppleOpening.name(in: [1, 0, 2, 0] + Array("Mac".utf8), kept: 1_024), "Mac")
        XCTAssertEqual(AppleOpening.name(in: Array("Mac".utf8), kept: 1_024), "Mac")
        XCTAssertEqual(AppleOpening.name(in: [0x41, 0], kept: 1_024), "")
        XCTAssertEqual(AppleOpening.name(in: [0, 0xff, 0xfe], kept: 1_024), "")
    }

    private var upToTheClearPhase: [UInt8] { upToTheProof + final + accepted + serverInit }

    func testTheClearReadersRefusals() {
        let notice: [UInt8] = clear["status notice"] ?? []
        let change = Array(stream[8..<60])
        let cases: [[UInt8]] = [
            Array(repeating: notice, count: 17).flatMap { $0 } + change,
            [0x14, 0x00, 0x01, 0x01] + [UInt8](repeating: 0, count: 257) + change,
            [0x02] + change,
            [0, 0, 0, 2] + Array(change.dropFirst(4)),
        ]
        for (index, bytes) in cases.enumerated() {
            let driver = OpeningDriver(opening())
            driver.feed(upToTheClearPhase + bytes)
            guard case .clearPhase = driver.ardFailure?.kind else { return XCTFail("case \(index)") }
            XCTAssertEqual(driver.ardFailure?.progress, .hostProved)
            // The follow-up never went out.
            XCTAssertNotEqual(driver.written.last, .bytes(clear["encryption follow-up"] ?? []))
        }
        // Sixteen notices are passed over; so is none.
        let sixteen = OpeningDriver(opening())
        sixteen.feed(upToTheClearPhase + Array(repeating: notice, count: 16).flatMap { $0 } + change)
        XCTAssertNotNil(sixteen.result)
        let none = OpeningDriver(opening())
        none.feed(upToTheClearPhase + change)
        XCTAssertNotNil(none.result)
        let silent = OpeningDriver(opening())
        silent.feed(upToTheClearPhase)
        XCTAssertEqual(silent.opening.waitLimit, 10_000_000_000)
        silent.timeIsUp()
        guard case .clearPhase = silent.ardFailure?.kind else { return XCTFail("no end without a key change") }
    }

    func testAFailedOpeningStaysFailed() {
        let driver = OpeningDriver(opening())
        driver.feed(Array("RFB 003.008\n".utf8))
        let first = driver.failure
        let again = driver.opening.consume(Data(list))
        XCTAssertEqual(again.failure, first)
    }
}

private extension Result {
    var failure: Failure? {
        if case .failure(let failure) = self { return failure }
        return nil
    }
}
