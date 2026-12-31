import CommonCrypto
import Foundation
import XCTest
@testable import PlusARD
import PlusRFB
import RemoteCore

/// The numbers, limits, failures and sentences of PlusARD against the notes
/// (docs/protocol/ard.md 5.6, 7, 32, 34.5).
final class ARDNumbersTests: XCTestCase {
    func testThePrimeIsTheNotesPrimeAndHasItsDigest() throws {
        XCTAssertEqual(ARDNumbers.prime.count, 512)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        ARDNumbers.prime.withUnsafeBytes { _ = CC_SHA256($0.baseAddress, CC_LONG($0.count), &digest) }
        XCTAssertEqual(digest, hex(ARDNumbers.primeDigest))
        // The notes give the same digest in 5.6, and the same 512 bytes.
        let notes = try Notes.text()
        XCTAssertTrue(notes.contains("`\(ARDNumbers.primeDigest)`"))
        XCTAssertEqual(try Notes.primeBytes(), ARDNumbers.prime)
    }

    func testTheClearMessagesAreThoseOfTheNotes() throws {
        let vectors = try Notes.vectors(after: "### 34.5")
        XCTAssertEqual(ARDNumbers.viewerDescription, vectors["viewer description"])
        XCTAssertEqual(ARDNumbers.viewerDescription.count, 66)
        XCTAssertEqual(ARDNumbers.encryptionRequest, vectors["encryption request"])
        XCTAssertEqual(ARDNumbers.controlMode, vectors["control mode"])
        XCTAssertEqual(ARDNumbers.encryptionFollowUp, vectors["encryption follow-up"])
        XCTAssertEqual(ClientMessage.setEncodings(ARDNumbers.standardEncodings), vectors["SetEncodings, ours"])
    }

    func testTheGreetingAndTheOptionItems() throws {
        XCTAssertEqual(ARDNumbers.greeting, Array("RFB 003.889\n".utf8))
        let notes = try Notes.text()
        for item in ARDNumbers.optionItems { XCTAssertTrue(notes.contains("`\(item)`"), item) }
        XCTAssertEqual(ARDNumbers.basicEncodings, [6, 1, 0])
    }

    func testTheLimitsAreTheRowsOfSection32() {
        let limits = ARDLimits.standard
        XCTAssertEqual(limits.keyReplyField, 8...2_048)
        XCTAssertEqual(limits.loginFrameField, 6...4_096)
        XCTAssertEqual(limits.saltBytes, 16...255)
        XCTAssertEqual(limits.rounds, 1...5_000_000)
        XCTAssertEqual(limits.optionTextBytes, 1_024)
        XCTAssertEqual(limits.clearNotices, 16)
        XCTAssertEqual(limits.clearNoticeBytes, 256)
        XCTAssertEqual(limits.recordSizes, 32...65_520)
        XCTAssertEqual(limits.nameBytes, 1...234)
        XCTAssertEqual(limits.passwordBytes, 1...1_024)
        XCTAssertEqual(limits.recordContentMaximum, ARDNumbers.Record.contentMaximum)
        XCTAssertEqual(limits.mediaPacketBytes, 9_216)
        XCTAssertEqual(limits.mediaPacketChecks, 2)
        XCTAssertEqual(limits.refusalsBeforeSearch, 4)
        XCTAssertEqual(limits.mediaPacketReach, 64)
        XCTAssertEqual(limits.refusalsBetweenSearches, 64)
        XCTAssertEqual(limits.mediaPacketWindow, 1_024)
        XCTAssertEqual(limits.reportNumberMaximum, 2_147_483_647)
        XCTAssertEqual(limits.answerWait, 5_000_000_000)
        XCTAssertEqual(limits.proofAnswerWait, 10_000_000_000)
        XCTAssertEqual(limits.keyChangeWait, 10_000_000_000)
        XCTAssertEqual(limits.trustedPrime, ARDNumbers.prime)
        XCTAssertEqual(limits.mediaProposalBytes, 16_384)
        XCTAssertEqual(limits.sourceDraws, 8)
        XCTAssertEqual(limits.mediaAnswerListBytes, 16_384)
        XCTAssertEqual(limits.mediaAnswerListEntries, 64)
        XCTAssertEqual(limits.mediaPortMinimum, 1_024)
        XCTAssertEqual(limits.displayAnswerWait, 3_000_000_000)
        XCTAssertEqual(limits.displayRequestWait, 5_000_000_000)
        XCTAssertEqual(limits.firstLayoutWait, 1_000_000_000)
        XCTAssertEqual(limits.displayRequestSpacing, 500_000_000)
        XCTAssertEqual(limits.mediaAnswersBeyond, 4)
        XCTAssertEqual(limits.mediaRoundSpacing, 1_000_000_000)
        XCTAssertEqual(limits.mediaRoundsPerMinute, 10)
        XCTAssertEqual(limits.videoReturnPause, 2_000_000_000)
        XCTAssertEqual(limits.videoThatWorked, 60_000_000_000)
        XCTAssertEqual(limits.lowPictureBits, 8_000_000)
        XCTAssertEqual(limits.crowdedSecondPackets, 100)
        XCTAssertEqual(limits.crowdedSeconds, 2)
        XCTAssertEqual(limits.crowdedSecondsWatched, 30)
        XCTAssertEqual(limits.rateSecondsToSettle, 2)
        XCTAssertEqual(limits.stripHeadBytes, 256)
    }

    /// 20.1, 21.1 and 29.5: what stands in front of the list that goes out with
    /// the first offer, and where the Mac's packets come from.
    func testVideoAddsOneNumberInFrontOfTheList() {
        XCTAssertEqual(ARDNumbers.videoEncodings, [1_010] + ARDNumbers.standardEncodings)
        XCTAssertFalse(ARDNumbers.standardEncodings.contains(1_010))
        XCTAssertEqual([ARDNumbers.MediaExchange.ports[.sound], ARDNumbers.MediaExchange.ports[.picture]], [5_900, 5_901])
    }

    // MARK: Failures

    func testOnlyWhatTheNameOrThePasswordCausesIsAnAuthenticationFailure() {
        let authentication: [ARDFailure.Kind] = [
            .accountNotAccepted, .refused, .securityResult(status: 1, reason: nil), .credentialMissing,
            .credentialWrongKind, .credentialUnusable,
        ]
        let connection: [ARDFailure.Kind] = [
            .notAMac, .emptyList(reason: nil), .noSRP(offered: [30]), .closedAfterKeyRequest, .mismatch("x"),
            .silence, .tooMuchWork(rounds: 6_000_000), .wrongProof, .serverInit("x"), .clearPhase("x"),
            .badRecord("digest", counter: 0), .counterLimit, .secondKeyChange(number: 2), .noPicture, .system("x"),
            .videoEnded(.stopped), .displayTurns,
        ]
        for kind in authentication {
            XCTAssertEqual(ARDFailure(kind, .proofSent).rfb.category, .authentication, "\(kind)")
        }
        for kind in connection {
            XCTAssertEqual(ARDFailure(kind, .proofSent).rfb.category, .connection, "\(kind)")
        }
    }

    func testAFailureComesBackOutOfTheLinksFailure() {
        let failure = ARDFailure(.wrongProof, .proofSent)
        XCTAssertEqual(ARDFailure(failure.rfb), failure)
        XCTAssertNil(ARDFailure(RFBFailure.internalError))
        XCTAssertEqual(failure.rfb, failure.rfb)
        XCTAssertNotEqual(failure.rfb, ARDFailure(.wrongProof, .hostProved).rfb)
    }

    func testTheSentencesOfTheAttemptTable() {
        func sentence(_ kind: ARDFailure.Kind, _ progress: LoginProgress = .nothingDerivedSent) -> String {
            ARDFailure(kind, progress).rfb.message(host: "h", port: 5900)
        }
        XCTAssertEqual(sentence(.silence, .proofSent), "This Mac did not answer.")
        XCTAssertEqual(sentence(.refused, .proofSent), "The Mac refused the name or the password.")
        XCTAssertEqual(sentence(.wrongProof, .proofSent), "This computer could not prove that it knows the account.")
        XCTAssertEqual(sentence(.mismatch("frame"), .proofSent), "This Mac's answer was not understood.")
        XCTAssertEqual(sentence(.mismatch("key reply")), "This Mac answered in a way this app does not understand.")
        XCTAssertEqual(sentence(.accountNotAccepted), "The Mac did not accept this account.")
        XCTAssertEqual(sentence(.tooMuchWork(rounds: 9_000_000)),
                       "This Mac asks for more work than this app does for a sign-in.")
        XCTAssertEqual(sentence(.noSRP(offered: [2, 35])),
                       "This Mac offers no sign-in this app can use for a Mac. "
                       + "Add it as another computer with its VNC password.")
        XCTAssertEqual(sentence(.clearPhase("notices"), .hostProved),
                       "This Mac's encrypted session could not be started.")
        XCTAssertEqual(sentence(.emptyList(reason: " busy ")), "The Mac refused the connection: busy.")
    }

    func testAFailureShowsNoSecretAndNoBytes() {
        let failure = ARDFailure(.badRecord("digest", counter: 7), .hostProved)
        XCTAssertEqual("\(failure.rfb)", "host(ARDFailure(badRecord(\"digest\", counter: 7), hostProved))")
    }
}
