import Foundation
import RemoteCore
import Synchronization
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// PlusARD's backend against the fake Mac: a whole session, and the attempt
/// table of design 3.2 row by row, on a new host and on a proved one, with
/// the next attempt, its mode line, and the retry offer.
@MainActor
final class PlusARDBackendTests: XCTestCase {
    /// Hands out one fake Mac per connection, with the faults in turn (the
    /// last one again when they run out).
    final class Macs: @unchecked Sendable {
        private let lock = NSLock()
        private let faults: [FakeMac.Fault]
        private let prepare: (FakeMac) -> Void
        private var made: [FakeMac] = []

        init(_ faults: [FakeMac.Fault], prepare: @escaping (FakeMac) -> Void = { _ in }) {
            self.faults = faults
            self.prepare = prepare
        }

        func next() -> FakeMac {
            lock.lock()
            defer { lock.unlock() }
            let mac = FakeMac(fault: faults[min(made.count, faults.count - 1)])
            prepare(mac)
            made.append(mac)
            return mac
        }

        var all: [FakeMac] {
            lock.lock()
            defer { lock.unlock() }
            return made
        }
    }

    private func run(_ faults: [FakeMac.Fault], proved: Bool = false, mode: PlusARDConfiguration.Mode = .automatic,
                     fallback: PlusARDConfiguration.UnencryptedFallback = .ifNeverProved,
                     options: RFBOptions = .patient, prepare: @escaping (FakeMac) -> Void = { _ in },
                     until: ((Watcher) -> Bool)? = nil) -> (Macs, Watcher, PlusARDBackend, [PlusARDConfiguration.HostRecord]) {
        let macs = Macs(faults, prepare: prepare)
        let record = proved ? PlusARDConfiguration.HostRecord(hasProvedAccount: true, publicKeyDigest: [1]) :
            PlusARDConfiguration.HostRecord()
        let configuration = PlusARDConfiguration(host: "example.invalid", mode: mode, hostRecord: record,
                                                 unencryptedFallback: fallback)
        let backend = PlusARDBackend(configuration: configuration, options: options,
                                     limits: .suited(to: faults[0])) { macs.next() }
        let watcher = Watcher()
        backend.delegate = watcher
        backend.statsSink = watcher.stats
        var records: [PlusARDConfiguration.HostRecord] = []
        backend.onHostRecordChange = { record in
            records.append(record)
            // Told before the attempt it came from has ended.
            XCTAssertTrue(watcher.end == nil, "the record came after the end")
        }
        backend.connect()
        watcher.wait { (until?(watcher) ?? false) || watcher.end != nil }
        return (macs, watcher, backend, records)
    }

    private let plainNotices = ["VNC, not encrypted: this Mac did not offer its encrypted sign-in; the password went "
        + "to a computer that has not proved who it is", "VNC, not encrypted: this computer did not answer as a Mac does; "
        + "your password may go to it"]

    // MARK: A whole session

    func testAWholeBasicSession() {
        let (macs, watcher, backend, records) = run([.none], mode: .standardBasic,
                                                    until: { $0.isConnected && $0.stats.updates >= 1 })
        XCTAssertTrue(watcher.isConnected, "\(watcher.states)")
        XCTAssertEqual(watcher.modes.first?.name, "Standard (basic)")
        XCTAssertEqual(watcher.modes.first?.isEncrypted, true)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(backend.hostRecord.hasProvedAccount, true)
        XCTAssertEqual(backend.hostRecord.publicKeyDigest, Digest.sha256(TestKey.shared.der))
        XCTAssertEqual(macs.all.count, 1)
        // No clipboard either way.
        XCTAssertFalse(backend.capabilities.contains(.clipboardReceive))
        XCTAssertFalse(backend.sendClipboard("text"))
        // The list of the basic session went in step 8, and the format and
        // a request went in records.
        let messages = macs.all[0].seen
        XCTAssertEqual(messages.first?.first, 0)
        XCTAssertTrue(messages.contains { $0.first == 3 })
        backend.disconnect()
        watcher.wait { watcher.end != nil }
        XCTAssertEqual(watcher.end, .some(nil))
    }

    /// The basic session asks a Mac as plain VNC does: when its update has
    /// been read, and never while it writes one (rfb.md 13.3). The net is
    /// off, so that it cannot help.
    func testTheBasicSessionAsksWhenTheUpdateHasBeenRead() {
        let updates = 10
        var options = RFBOptions.patient
        options.limits.silenceMilliseconds = 0
        // Without the ceiling, which would hold a request back until the
        // update is through.
        options.limits.requestsPerSecond = 0
        // An update is 12 KiB: three records and a bit, each a piece of its
        // own or nearly.
        options.limits.receiveChunk = 4_096
        let deadline = Date().addingTimeInterval(30)
        let (macs, watcher, backend, _) = run([.none], mode: .standardBasic, options: options, prepare: { mac in
            mac.recordContent = 4_000
            mac.losesRequestsWhileWriting = true
        }, until: { $0.stats.updates >= updates || (Date() > deadline && $0.isConnected) })
        XCTAssertGreaterThanOrEqual(watcher.stats.updates, updates, "the picture froze; the Mac lost "
            + "\(macs.all[0].requestsLost) of \(macs.all[0].seen.filter { $0.first == 3 }.count) requests")
        XCTAssertEqual(macs.all[0].requestsLost, 0)
        backend.disconnect()
        watcher.wait { watcher.end != nil }
    }

    /// The Mac answers at once, so the ceiling, here a quarter of a second,
    /// holds back the request of the update with the rectangle nobody can
    /// read, and everything is asked for in its place (rfb.md 13.3, rule 4).
    /// Without the net.
    func testAnUnreadableRectangleInTheBasicSessionBringsThePictureAgain() {
        var options = RFBOptions.patient
        options.limits.silenceMilliseconds = 0
        options.limits.requestsPerSecond = 4
        let deadline = Date().addingTimeInterval(30)
        let (macs, watcher, backend, _) = run([.none], mode: .standardBasic, options: options,
                                              prepare: { $0.unreadableAnswer = 2 },
                                              until: { $0.stats.updates >= 5 || (Date() > deadline && $0.isConnected) })
        let requests = macs.all[0].seen.filter { $0.first == 3 }.map { $0[1] }
        XCTAssertGreaterThanOrEqual(watcher.stats.updates, 5, "the picture froze; the requests, 0 for everything: \(requests)")
        XCTAssertEqual(requests.prefix(2), [0, 1])
        XCTAssertTrue(requests.dropFirst(2).contains(0), "\(requests)")
        backend.disconnect()
        watcher.wait { watcher.end != nil }
    }

    /// Keys let go right before `disconnect()`, while an earlier write is
    /// still on its way: each leaves in a record of its own, and the Mac
    /// opens them in order.
    func testWhatWaitsWhenTheOwnerClosesStillLeavesInRecords() {
        for mode in [PlusARDConfiguration.Mode.standardBasic, .standard] {
            let (macs, watcher, backend, _) = run([.none], mode: mode, until: { $0.isConnected && $0.stats.updates >= 1 })
            XCTAssertTrue(watcher.isConnected, "\(watcher.states)")
            let mac = macs.all[0]
            mac.holdUp()
            // One more write leaves, this key or a request that came before
            // it, and everything after that one waits.
            backend.key(.tab, down: true)
            for key: RemoteKeysym in [.tab, .escape, .return] { backend.key(key, down: false) }
            backend.disconnect()
            watcher.wait { watcher.end != nil }
            XCTAssertEqual(watcher.end, .some(nil))
            XCTAssertEqual(mac.seen.filter { $0.first == 4 },
                           [hex("04 01 0000 0000ff09"), hex("04 00 0000 0000ff09"), hex("04 00 0000 0000ff1b"),
                            hex("04 00 0000 0000ff0d")])
        }
    }

    /// The Mac drives Standard mode's pictures (ard.md 11.2): however long it
    /// is silent, and whatever the person does, no request for changes goes
    /// out (rfb.md 13.4).
    func testAStandardSessionIsNeverAskedForChanges() {
        var options = RFBOptions.patient
        options.limits.silenceMilliseconds = 5
        let (macs, watcher, backend, _) = run([.none], mode: .standard, options: options,
                                              until: { $0.isConnected && $0.stats.updates >= 1 })
        XCTAssertTrue(watcher.isConnected, "\(watcher.states)")
        for down in [true, false] {
            let deadline = Date().addingTimeInterval(0.05)
            watcher.wait { Date() > deadline }
            backend.key(.tab, down: down)
        }
        watcher.wait { macs.all[0].seen.filter { $0.first == 4 }.count == 2 }
        XCTAssertEqual(macs.all[0].seen.filter { $0.first == 4 }.count, 2)
        XCTAssertFalse(macs.all[0].seen.contains { $0.starts(with: [3, 1]) })
        backend.disconnect()
        watcher.wait { watcher.end != nil }
    }

    // MARK: Before our proof

    func testNotAMacOnANewHostGoesToPlainVNCAndOnAProvedOneEndsWithTheOffer() {
        let (macs, watcher, _, _) = run([.greeting("RFB 003.008\n")])
        XCTAssertEqual(macs.all.count, 2)
        XCTAssertEqual(watcher.modes.last?.name, "VNC")
        XCTAssertEqual(watcher.modes.last?.isEncrypted, false)
        // A plain attempt that ends ends the backend, with no offer.
        XCTAssertEqual(watcher.end??.offersUnencryptedRetry, false)

        let (provedMacs, proved, _, _) = run([.greeting("RFB 003.008\n")], proved: true)
        XCTAssertEqual(provedMacs.all.count, 1)
        XCTAssertEqual(proved.end??.message, ARDFailure.notAMacAnyMore)
        XCTAssertEqual(proved.end??.offersUnencryptedRetry, true)

        let (neverMacs, never, _, _) = run([.greeting("RFB 003.008\n")], fallback: .never)
        XCTAssertEqual(neverMacs.all.count, 1)
        XCTAssertEqual(never.end??.offersUnencryptedRetry, true)
    }

    func testAListWithout33() {
        let (macs, watcher, _, _) = run([.list([30, 36, 35])])
        XCTAssertEqual(macs.all.count, 2)
        XCTAssertEqual(watcher.modes.last?.notice, plainNotices[0])
        let (provedMacs, proved, _, _) = run([.list([30, 36, 35])], proved: true)
        XCTAssertEqual(provedMacs.all.count, 1)
        XCTAssertEqual(proved.end??.message, ARDFailure.betterSignInBefore)
        XCTAssertEqual(proved.end??.offersUnencryptedRetry, true)
        // Nothing usable: no offer, never type 2.
        let (onlyMacs, only, _, _) = run([.list([2, 35])])
        XCTAssertEqual(onlyMacs.all.count, 1)
        XCTAssertEqual(only.end??.offersUnencryptedRetry, false)
    }

    func testACloseAfterTheKeyRequestIsTriedOnceMore() {
        let (macs, watcher, _, _) = run([.closeAfterKeyRequest, .closeAfterKeyRequest])
        // The retry, then row 8: plain VNC on a new host whose list had 30.
        XCTAssertEqual(macs.all.count, 3)
        XCTAssertEqual(watcher.modes.count, 3)
        XCTAssertEqual(watcher.modes[1].notice, "Standard: connecting again, the first try did not start")
        XCTAssertEqual(watcher.modes[2].name, "VNC")
        XCTAssertFalse(watcher.states.dropLast().contains { if case .disconnected = $0 { return true } else { return false } })
    }

    func testSilenceBeforeOurProofOnAProvedHost() {
        let (macs, watcher, _, _) = run([.silentKeyReply], proved: true)
        XCTAssertEqual(macs.all.count, 1)
        XCTAssertEqual(watcher.end??.message, "This Mac did not answer.")
        XCTAssertEqual(watcher.end??.offersUnencryptedRetry, true)
    }

    func testARefusedAccountIsNeverTriedUnderAnotherLogin() {
        let (macs, watcher, _, _) = run([.refuseAccount])
        XCTAssertEqual(macs.all.count, 1)
        XCTAssertEqual(watcher.end??.category, .authentication)
        XCTAssertEqual(watcher.end??.offersUnencryptedRetry, false)
    }

    func testTooManyRoundsEndWithoutAFallback() {
        let (macs, watcher, _, _) = run([.rounds(9_000_000)])
        XCTAssertEqual(macs.all.count, 1)
        XCTAssertEqual(watcher.end??.message, "This Mac asks for more work than this app does for a sign-in.")
        XCTAssertEqual(watcher.end??.offersUnencryptedRetry, false)
    }

    // MARK: After our proof

    func testAfterOurProofWithoutARightProofNothingFollowsAndNothingIsOffered() {
        for fault in [FakeMac.Fault.silentAfterProof, .wrongProof, .garbledAfterProof] {
            let (macs, watcher, backend, records) = run([fault])
            XCTAssertEqual(macs.all.count, 1, "\(fault)")
            XCTAssertEqual(watcher.end??.offersUnencryptedRetry, false, "\(fault)")
            XCTAssertTrue(records.isEmpty, "\(fault)")
            XCTAssertFalse(backend.hostRecord.hasProvedAccount)
        }
    }

    func testAWrongPasswordIsAnAuthenticationFailure() {
        let macs = Macs([.none])
        let configuration = PlusARDConfiguration(host: "example.invalid")
        let backend = PlusARDBackend(configuration: configuration, options: .patient, limits: .patient) { macs.next() }
        let watcher = Watcher()
        watcher.credential = .usernamePassword(username: "ann", password: "wrong")
        backend.delegate = watcher
        backend.connect()
        watcher.wait { watcher.end != nil }
        XCTAssertEqual(watcher.end??.category, .authentication)
        XCTAssertEqual(watcher.end??.message, "The Mac refused the name or the password.")
        XCTAssertEqual(watcher.end??.offersUnencryptedRetry, false)
        XCTAssertEqual(macs.all.count, 1)
    }

    func testARightProofIsKeptAlsoWhenTheSessionFails() {
        let (_, watcher, backend, records) = run([.resultNotAccepted])
        XCTAssertEqual(records.count, 1)
        XCTAssertTrue(backend.hostRecord.hasProvedAccount)
        XCTAssertEqual(watcher.end??.category, .authentication)
        XCTAssertEqual(watcher.end??.offersUnencryptedRetry, false)
    }

    func testNoKeyChangeIsTriedOnceMoreThenEndsWithTheOffer() {
        let (macs, watcher, _, _) = run([.noKeyChange])
        XCTAssertEqual(macs.all.count, 2)
        XCTAssertEqual(watcher.end??.message, "This Mac's encrypted session could not be started.")
        XCTAssertEqual(watcher.end??.offersUnencryptedRetry, true)
        // The host proved itself: no plain VNC by itself.
        XCTAssertFalse(watcher.modes.contains { $0.name == "VNC" })
    }

    func testTheNetworkAfterOurProofBeforeConnectedEndsWithoutTheOffer() {
        let (macs, watcher, _, _) = run([.networkBreaksAtTheStart])
        XCTAssertEqual(macs.all.count, 1)
        XCTAssertFalse(watcher.isConnected)
        XCTAssertNotNil(watcher.end ?? nil)
        XCTAssertEqual(watcher.end??.offersUnencryptedRetry, false)
    }

    /// A break is no close: where the Mac's silence would be its word on the
    /// account, the network's says nothing (5.9).
    func testTheNetworkInsideTheLoginIsNoWordOfTheMacs() {
        for moment in FakeMac.Moment.allCases {
            let (macs, watcher, _, _) = run([.networkBreaks(moment)])
            XCTAssertEqual(macs.all.count, 1, "\(moment)")
            XCTAssertEqual(watcher.end??.category, .connection, "\(moment)")
            XCTAssertEqual(watcher.end??.message, "Could not reach example.invalid: the network went away.", "\(moment)")
            XCTAssertEqual(watcher.end??.offersUnencryptedRetry, false, "\(moment)")
        }
    }

    func testABadRecordBeforeTheFirstPictureIsTriedOnceMore() {
        let (macs, watcher, _, _) = run([.badRecord(0), .badRecord(0)])
        XCTAssertEqual(macs.all.count, 2)
        XCTAssertEqual(watcher.end??.offersUnencryptedRetry, true)
        XCTAssertFalse(watcher.isConnected)
    }

    func testASecondKeyChangeEndsTheConnectionAndNothingIsSent() {
        let (macs, watcher, _, _) = run([.secondKeyChange], mode: .standardBasic)
        XCTAssertEqual(macs.all.count, 1)
        XCTAssertEqual(watcher.end??.offersUnencryptedRetry, false)
        XCTAssertTrue(watcher.stats.notes.contains { $0.code == "keychange.second" })
        // Nothing but the format and requests ever went to the Mac.
        XCTAssertTrue(macs.all[0].seen.allSatisfy { $0.first == 0 || $0.first == 3 })
    }

    private let basicNotice = "Standard (basic): this Mac sent something this app could not read"

    func testNoPictureTakesTheBasicSessionOnceAndItsEndHasTheOffer() {
        let (macs, watcher, _, _) = run([.noPicture])
        XCTAssertEqual(macs.all.count, 2)
        XCTAssertEqual(watcher.modes.map { $0.name }, ["Standard", "Standard (basic)"])
        XCTAssertEqual(watcher.modes.last?.notice, basicNotice)
        XCTAssertEqual(watcher.end??.message, "This Mac's encrypted session could not be kept going.")
        XCTAssertEqual(watcher.end??.offersUnencryptedRetry, true)
    }

    func testTheStandardPinNeverTakesTheBasicSession() {
        let (macs, watcher, _, _) = run([.noPicture], mode: .standard)
        XCTAssertEqual(macs.all.count, 1)
        XCTAssertEqual(watcher.end??.offersUnencryptedRetry, true)
    }

    func testAfterConnectedWhatCannotBeReadTakesTheBasicSessionStillEncrypted() {
        let connectedTwice: (Watcher) -> Bool = { $0.states.filter { $0 == .connected }.count >= 2 }
        let (macs, watcher, backend, _) = run([.garbageAfterPicture, .none], until: connectedTwice)
        XCTAssertTrue(connectedTwice(watcher), "\(watcher.states)")
        XCTAssertEqual(macs.all.count, 2)
        XCTAssertEqual(watcher.modes.last?.name, "Standard (basic)")
        XCTAssertEqual(watcher.modes.last?.isEncrypted, true)
        XCTAssertEqual(watcher.modes.last?.notice, basicNotice)
        // The basic session's list went in step 8 of the second login.
        XCTAssertFalse(macs.all[1].seen.contains { $0.first == 9 })
        backend.disconnect()
        watcher.wait { watcher.end != nil }
        XCTAssertEqual(watcher.end, .some(nil))
    }

    /// The Mac has taken the login, and the session never gets as far as
    /// `.connected`: the next login waits for the Mac's rest all the same
    /// (rfb.md 19, row 38).
    func testTheNextLoginWaitsAlsoAfterASessionThatNeverCameUp() {
        let time = Mutex<UInt64>(1)
        var options = RFBOptions.patient
        options.limits.macRestMilliseconds = 20
        options.clock = { time.withLock { $0 } }
        let (macs, watcher, backend, _) = run([.badRecord(0), .none], options: options, until: { $0.modes.count == 2 })
        XCTAssertFalse(watcher.isConnected)
        let deadline = Date().addingTimeInterval(0.2)
        watcher.wait { Date() > deadline }
        XCTAssertEqual(macs.all.count, 1, "the Mac is left alone")
        time.withLock { $0 += 1_000_000_000 }
        watcher.wait { watcher.isConnected }
        XCTAssertEqual(macs.all.count, 2)
        XCTAssertTrue(watcher.isConnected, "\(watcher.states)")
        backend.disconnect()
        watcher.wait { watcher.end != nil }
    }

    // MARK: A Mac that closes before it answers (ard.md 33.10)

    private func unheard(_ name: String) -> String {
        "\(name): the host closed the connection before it answered; trying again"
    }

    func testAMacThatClosesBeforeItsGreetingIsTriedAgainAndNothingIsSpent() {
        // Two closed doors, one of them after the greeting as right after a
        // session, then every step that has a retry of its own: a
        // close after the key request once, and what cannot be read after it.
        // Both still have their attempt, and three logins are made.
        let connectedTwice: (Watcher) -> Bool = { $0.states.filter { $0 == .connected }.count >= 2 }
        let (macs, watcher, _, _) = run([.closesAfterGreeting, .closesUnheard, .closeAfterKeyRequest, .closesUnheard,
                                         .garbageAfterPicture, .closesAfterGreeting, .closesUnheard, .none],
                                        until: connectedTwice)
        XCTAssertTrue(connectedTwice(watcher), "\(watcher.states)")
        XCTAssertEqual(macs.all.count, 8)
        for mac in macs.all where mac.fault == .closesUnheard { XCTAssertEqual(mac.writes, [], "nothing was sent") }
        for mac in macs.all where mac.fault == .closesAfterGreeting {
            // Our version, unless the end came first.
            XCTAssertTrue(mac.writes.isEmpty || mac.writes == [Array("RFB 003.889\n".utf8)], "\(mac.writes)")
        }
        XCTAssertEqual(watcher.modes.map(\.notice), [
            nil, unheard("Standard"), unheard("Standard"),
            "Standard: connecting again, the first try did not start", unheard("Standard"),
            "Standard: connecting again, the first try did not start",
            basicNotice, unheard("Standard (basic)"), unheard("Standard (basic)"), basicNotice,
        ])
        XCTAssertTrue(watcher.modes.allSatisfy(\.isEncrypted))
        XCTAssertEqual(watcher.requests, 2, "asked once for each login that got as far as the password")
        XCTAssertFalse(watcher.states.contains { if case .disconnected = $0 { return true } else { return false } })
    }

    /// Five closed doors end the backend: no other login, plain VNC least of
    /// all, and no offer of it.
    func testAMacThatOnlyClosesEndsWithoutAFallback() {
        for (proved, mode, door) in [(false, PlusARDConfiguration.Mode.automatic, FakeMac.Fault.closesUnheard),
                                     (true, .automatic, .closesUnheard), (false, .standard, .closesUnheard),
                                     (false, .vnc, .closesUnheard), (false, .automatic, .closesAfterGreeting),
                                     (true, .automatic, .closesAfterGreeting), (false, .vnc, .closesAfterGreeting)] {
            let (macs, watcher, _, _) = run([door], proved: proved, mode: mode)
            XCTAssertEqual(macs.all.count, 5)
            XCTAssertEqual(watcher.modes.count, 5)
            XCTAssertEqual(Set(watcher.modes.map(\.name)), [mode == .vnc ? "VNC" : "Standard"])
            XCTAssertEqual(watcher.end??.category, .connection)
            XCTAssertEqual(watcher.end??.message, "example.invalid closed the connection each time before it answered. "
                           + "Try again in a moment.")
            XCTAssertEqual(watcher.end??.offersUnencryptedRetry, false)
            XCTAssertEqual(watcher.requests, 0)
        }
    }

    /// The way back after a session that worked: a Mac that stays shut ends
    /// it as the network's end does, without the offer.
    func testTheWayBackToAMacThatStaysShutHasNoOffer() {
        let (macs, watcher, _, _) = run([.garbageAfterPicture, .closesUnheard])
        XCTAssertEqual(macs.all.count, 6)
        XCTAssertTrue(watcher.isConnected)
        XCTAssertEqual(watcher.end??.message, "example.invalid closed the connection each time before it answered. "
                       + "Try again in a moment.")
        XCTAssertEqual(watcher.end??.offersUnencryptedRetry, false)
    }

    // MARK: Pins

    func testTheVNCPinIsOneLoginOfPlainVNC() {
        let (macs, watcher, _, _) = run([.none], mode: .vnc)
        XCTAssertEqual(macs.all.count, 1)
        XCTAssertEqual(watcher.modes.first?.name, "VNC")
        XCTAssertEqual(watcher.end??.offersUnencryptedRetry, false)
    }

    func testAPinToAnEncryptedSessionNeverFallsBack() {
        let (macs, watcher, _, _) = run([.list([30])], mode: .standard)
        XCTAssertEqual(macs.all.count, 1)
        XCTAssertEqual(watcher.end??.offersUnencryptedRetry, true)
    }
}
