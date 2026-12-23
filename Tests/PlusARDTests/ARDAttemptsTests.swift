import Foundation
import RemoteCore
import Synchronization
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// What follows the end of video, by the attempt policy alone (docs/protocol/
/// ard.md 29.5): how long a Mac that cannot be reached is tried, what counts
/// as a login, and when video may be offered again. The network and its time
/// are the test's, so that a gap of 40 seconds takes none.
@MainActor
final class ARDAttemptsTests: XCTestCase {
    private final class Clock: Sendable {
        private let time = Mutex<UInt64>(1_000_000_000_000)
        /// In milliseconds since the test began.
        var now: Int {
            get { Int(time.withLock { $0 } / 1_000_000) - 1_000_000 }
            set { time.withLock { $0 = UInt64(newValue + 1_000_000) * 1_000_000 } }
        }
        var read: @Sendable () -> UInt64 { { self.time.withLock { $0 } } }
    }

    private struct Bench {
        let clock = Clock()
        let attempts: ARDAttempts
        /// The parts of the connection in hand.
        var parts: LinkParts

        @MainActor
        init(_ mode: PlusARDConfiguration.Mode = .automatic) {
            var options = RFBOptions.standard
            options.clock = clock.read
            var configuration = PlusARDConfiguration(host: "example.invalid", mode: mode, highPerformance: true)
            configuration.mediaProposals = MediaPlay.proposals
            // The small group of the vectors, for a login's arithmetic.
            var limits = ARDLimits.standard
            limits.trustedPrime = (try? Notes.vectors(after: "### 34.2")["N"]) ?? []
            attempts = ARDAttempts(configuration: configuration, limits: limits, options: options)
            parts = attempts.first().0
            attempts.hostProved(publicKeyDigest: [1])
        }

        /// Whether a session with these parts would ask for video.
        var hasVideo: Bool { (parts.makeSession() as? StandardSession)?.director != nil }

        /// Time passes, up to then, and the app runs: it looks at its clock
        /// twice a second.
        @MainActor
        func run(until end: Int) {
            while clock.now < end {
                clock.now = min(end, clock.now + 500)
                attempts.wayBackGoesOn()
            }
        }

        /// The connection in hand has ended. Its successor's pause in
        /// milliseconds, or the end's error.
        @MainActor
        mutating func ended(_ failure: RFBFailure) -> (pause: Int?, error: RemoteBackendError?) {
            switch attempts.next(after: failure, wasConnected: true) {
            case .end(let error):
                return (nil, error)
            case .attempt(let next, _, let keepsPicture, let pause):
                XCTAssertTrue(keepsPicture, "\(failure)")
                parts = next
                return (pause, nil)
            }
        }

        /// Video ends, as the director leaves it behind.
        @MainActor
        mutating func videoEnded(_ reason: RemoteSessionMode.VideoFailure = .stopped, mayComeBack: Bool = false)
            -> (pause: Int?, error: RemoteBackendError?) {
            attempts.memory.change { ($0.videoFailure, $0.offersVideo) = (reason, mayComeBack) }
            return ended(ARDFailure(.videoEnded(reason), .hostProved).rfb)
        }

        /// The login of the connection in hand gets as far as our key request,
        /// behind the Mac's list, or to our proof.
        @MainActor
        func login(to progress: LoginProgress, file: StaticString = #filePath, line: UInt = #line) throws {
            var mac = Array("RFB 003.889\n".utf8) + [1, 33]
            if progress == .proofSent {
                let login = try Notes.vectors(after: "### 34.3")
                mac += (login["key reply, first 10"] ?? []) + TestKey.shared.der + [0] + (login["challenge"] ?? [])
            }
            let driver = OpeningDriver(parts.makeOpening(.standard))
            driver.feed(mac)
            XCTAssertNil(driver.failure, file: file, line: line)
            driver.opening.cancel()
            XCTAssertEqual(attempts.seen.offered, [33], file: file, line: line)
            XCTAssertEqual(attempts.seen.progress, progress, file: file, line: line)
        }
    }

    // MARK: A gap in the network

    /// How a connection fails while nothing gets through: at once, because the
    /// device knows that there is no way; or after 15 seconds without an answer
    /// (rfb.md 19, row 33), and one that is still under way when the network
    /// comes back gets through.
    private enum Gap: CaseIterable { case noRoute, lost }

    /// The Mac's rest (rfb.md 19, row 38).
    private static let rest = RFBLimits.standard.macRestMilliseconds
    /// When video ends in a gap: only when the main connection does, by its
    /// keep-alive (29.5).
    private static let ofTheConnection = RFBLimits.standard.silentPathSeconds * 1_000

    /// Plays a gap that begins at 0, and in which video ended at `ended`.
    /// Returns when the Mac is reached again, or nil if the session has ended,
    /// and when each try began.
    private func play(_ gap: Gap, ended: Int = ofTheConnection, until end: Int) -> (reached: Int?, tries: [Int]) {
        var bench = Bench()
        bench.run(until: ended)
        var (pause, error) = bench.videoEnded()
        var next = bench.clock.now + Self.rest
        var tries: [Int] = []
        while pause != nil {
            tries.append(next)
            let fails = gap == .noRoute ? next : next + 15_000
            if end <= fails {
                XCTAssertNil(error)
                return (max(end, next), tries)
            }
            bench.run(until: fails)
            (pause, error) = bench.ended(.transport(.unreachable(gap == .noRoute ? "No route to host" : "Operation timed out")))
            next = fails + (pause ?? 0)
        }
        XCTAssertEqual(error?.category, .connection)
        XCTAssertEqual(error?.offersUnencryptedRetry, false)
        XCTAssertEqual(bench.attempts.logins, 2, "a try that reached nobody is no login")
        return (nil, tries)
    }

    /// A gap that is too long for the main connection is survived all the
    /// same, for as long again; and so is one that follows a video that was
    /// blocked alone and had ended after 7 seconds.
    func testGapsAreSurvivedAfterVideo() throws {
        for (gap, ended, seconds) in Gap.allCases.flatMap({ gap in
            [46, 50, 60, 80, 88].map { (gap, Self.ofTheConnection, $0) } + [8, 20, 40, 50].map { (gap, 7_000, $0) }
        }) {
            let (reached, tries) = play(gap, ended: ended, until: seconds * 1_000)
            let after = try XCTUnwrap(reached, "\(gap), \(seconds) s: the session has ended")
            XCTAssertLessThanOrEqual(after - seconds * 1_000, 2_000, "\(gap), \(seconds) s")
            // One at a time, with a pause between.
            for (one, two) in zip(tries, tries.dropFirst()) {
                XCTAssertEqual(two - one, gap == .noRoute ? 2_000 : 17_000, "\(gap), \(seconds) s")
            }
        }
    }

    /// The tries have an end: none begins later than 45 seconds after the
    /// end of video, which is as long as a connection of Standard's lives
    /// without its path.
    func testTheTriesHaveAnEnd() {
        XCTAssertEqual(RFBLimits.standard.silentPathSeconds, 45)
        for (gap, count, last) in [(Gap.noRoute, 22, 45_000 + 1_200 + 42_000), (.lost, 3, 45_000 + 1_200 + 34_000)] {
            let (reached, tries) = play(gap, until: 3_600_000)
            XCTAssertNil(reached, "\(gap)")
            XCTAssertEqual(tries.count, count, "\(gap)")
            XCTAssertEqual(tries.last, last, "\(gap)")
        }
    }

    /// The system stops the app at some moment of the way back, for as long as
    /// it likes, while the device's clock goes on. That time is none of the 45
    /// seconds: when the app runs again there is a try as if nothing had been.
    func testTimeInWhichTheAppIsStoppedIsNoTimeForTries() {
        let noRoute = RFBFailure.transport(.unreachable("No route to host"))
        for before in [0, 10, 30, 42] {
            for stopped in [60, 3_600] {
                let name = "\(before) s, then stopped for \(stopped) s"
                var bench = Bench()
                XCTAssertEqual(bench.videoEnded().pause, 0)
                for _ in 0..<(before / 2) {
                    bench.run(until: bench.clock.now + 2_000)
                    XCTAssertEqual(bench.ended(noRoute).pause, 2_000, name)
                }
                bench.clock.now += stopped * 1_000
                XCTAssertEqual(bench.ended(noRoute).pause, 2_000, name)
                // What is left of the time is left, and no more.
                var more = 0
                repeat {
                    bench.run(until: bench.clock.now + 2_000)
                    more += 2
                } while bench.ended(noRoute).pause != nil && more < 100
                XCTAssertEqual(before + more, 44, accuracy: 2, name)
            }
        }
    }

    /// While the app runs it looks at the clock by itself, whether a try fails
    /// meanwhile or not, and it stops when there is nothing left to look for.
    func testTheTimeForTriesPassesByItself() {
        var limits = ARDLimits.standard
        limits.unattendedGap = 20_000_000
        var options = RFBOptions.standard
        options.limits.keepAliveIdleSeconds = 1
        options.limits.keepAliveProbes = 0
        let attempts = ARDAttempts(configuration: PlusARDConfiguration(host: "example.invalid"), limits: limits,
                                   options: options)
        attempts.hostProved(publicKeyDigest: [1])
        _ = attempts.next(after: ARDFailure(.displayTurns, .hostProved).rfb, wasConnected: true)
        XCTAssertGreaterThan(attempts.wayBackLeft ?? 0, 900_000_000)
        let deadline = Date().addingTimeInterval(60)
        while attempts.wayBackLeft ?? 0 > 0, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(attempts.wayBackLeft, 0)
    }

    /// Behind such a gap the old connection's end and the new connection can
    /// reach the Mac together. Then it closes that one and every other until 15
    /// seconds have passed (33.16), and the tries, those before a greeting
    /// (rfb.md 19, row 37) and row 98's, go on for longer.
    func testAMacThatRefusesEverybodyFor15SecondsIsReached() {
        for isTurn in [false, true] { refuseEverybody(isTurn: isTurn) }
    }

    /// `isTurn`: the display turned, and that ended the old connection.
    private func refuseEverybody(isTurn: Bool) {
        var bench = Bench()
        XCTAssertEqual(isTurn ? bench.ended(ARDFailure(.displayTurns, .hostProved).rfb).pause : bench.videoEnded().pause, 0)
        let begin = bench.clock.now + Self.rest
        var time = begin
        let service = FakeService()
        func at(_ time: Int) -> UInt64 { UInt64(time) * 1_000_000 }
        service.left(at: at(begin))
        while !([0] + RFBLimits.standard.greetingWaits).contains(where: { wait in
            time += wait
            return service.takes(at: at(time))
        }) {
            bench.run(until: time)
            guard let pause = bench.ended(.closedUnanswered).pause else {
                return XCTFail("the end at \(time - begin), a turn: \(isTurn)")
            }
            time += pause
        }
        XCTAssertEqual(service.refused, 5)
        XCTAssertGreaterThanOrEqual(time - begin, 15_000)
        XCTAssertLessThanOrEqual(time - begin, 17_000)
        XCTAssertEqual(bench.attempts.logins, isTurn ? 1 : 2, "none of them was a login")
    }

    // MARK: Which failure is what

    /// Everything that says no more than that the Mac was not reached. The
    /// first ones have reached no login, and there can be any number of them.
    func testWhatIsTriedAgainAndWhatOfItCounts() throws {
        let unheard: [RFBFailure] = [
            .transport(.refused), .transport(.unreachable("no route")), .transport(.failed("reset")), .closedUnanswered,
            .closedDuringHandshake(.version), .closedDuringHandshake(.security), .handshakeTimeout(.version),
            .handshakeTimeout(.security),
        ]
        var bench = Bench()
        XCTAssertEqual(bench.videoEnded().pause, 0)
        for failure in unheard + unheard {
            XCTAssertEqual(bench.ended(failure).pause, 2_000, "\(failure)")
        }
        XCTAssertEqual(bench.attempts.logins, 2)
        XCTAssertFalse(bench.hasVideo)
        // Behind the Mac's list the owner is asked, and it counts.
        try bench.login(to: .nothingDerivedSent)
        XCTAssertEqual(bench.ended(ARDFailure(.silence, .nothingDerivedSent).rfb).pause, 2_000)
        XCTAssertEqual(bench.attempts.logins, 3)
        XCTAssertEqual(bench.ended(.transport(.refused)).pause, 2_000, "no list in this one")
        try bench.login(to: .nothingDerivedSent)
        let end = bench.ended(ARDFailure(.silence, .nothingDerivedSent).rfb)
        XCTAssertEqual(end.error?.message, "This Mac did not answer.", "three logins are all there are")
        XCTAssertEqual(end.error?.offersUnencryptedRetry, false)
    }

    /// A login under way that the network breaks, wherever it is, and one that
    /// has used up the time for all of it before our proof went out (rfb.md 19,
    /// row 34): tried again, and counted.
    func testALoginThatTheNetworkEndsIsTriedAgainAndCounts() throws {
        for (progress, failure) in [
            (.nothingDerivedSent, .transport(.failed("Network is down"))), (.proofSent, .transport(.failed("Network is down"))),
            (.nothingDerivedSent, .handshakeTimeout(.credential)),
        ] as [(LoginProgress, RFBFailure)] {
            var bench = Bench()
            _ = bench.videoEnded()
            try bench.login(to: progress)
            XCTAssertEqual(bench.ended(failure).pause, 2_000, "\(failure), \(progress)")
            XCTAssertEqual(bench.attempts.logins, 3, "\(failure), \(progress)")
            try bench.login(to: progress)
            let end = bench.ended(failure)
            XCTAssertEqual(end.error?.category, .connection, "\(failure), \(progress)")
            XCTAssertEqual(end.error?.offersUnencryptedRetry, false, "\(failure), \(progress)")
        }
    }

    /// The time for the whole login is over with our proof at the Mac, which
    /// can be holding a refusal back (5.9): no second proof goes out, whichever
    /// limit was the first to pass, and the end is that of a first connection.
    func testALoginThatStallsBehindOurProofIsTheEnd() throws {
        var bench = Bench()
        _ = bench.videoEnded()
        try bench.login(to: .proofSent)
        let end = bench.ended(.handshakeTimeout(.credential))
        XCTAssertNil(end.pause)
        XCTAssertEqual(end.error?.category, .connection)
        XCTAssertEqual(end.error?.message, "The host stopped answering while waiting for the password.")
        XCTAssertEqual(end.error?.offersUnencryptedRetry, false)
        XCTAssertEqual(bench.attempts.logins, 2)
    }

    /// Behind the Mac's right proof the same limit is what the wait for the key
    /// change is (29.2, step 9): once more, and no word of something that could
    /// not be read.
    func testALoginThatStallsBehindTheMacsProofIsMadeOnceMore() throws {
        var bench = Bench()
        _ = bench.videoEnded()
        bench.attempts.hostProved(publicKeyDigest: [1])
        guard case .attempt(let next, let mode, _, 0) = bench.attempts.next(after: .handshakeTimeout(.serverInit),
                                                                            wasConnected: true) else {
            return XCTFail("the end")
        }
        XCTAssertEqual(mode?.notice, "Standard: connecting again, the first try did not start")
        XCTAssertTrue(next.makeSession() is StandardSession)
        bench.parts = next
        bench.attempts.hostProved(publicKeyDigest: [1])
        let end = bench.ended(.handshakeTimeout(.serverInit))
        XCTAssertEqual(end.error?.message, "This Mac's encrypted session could not be started.")
    }

    /// The Mac's word ends it at once, and so does silence behind our proof,
    /// which can be a refusal that the Mac holds back (5.9).
    func testWhatIsNotTriedAgain() {
        for failure in [ARDFailure(.refused, .proofSent), ARDFailure(.accountNotAccepted, .nothingDerivedSent),
                        ARDFailure(.wrongProof, .proofSent), ARDFailure(.silence, .proofSent),
                        ARDFailure(.emptyList(reason: nil), .nothingSent), ARDFailure(.notAMac, .nothingSent),
                        ARDFailure(.credentialMissing, .nothingDerivedSent)] {
            var bench = Bench()
            _ = bench.videoEnded()
            XCTAssertNotNil(bench.ended(failure.rfb).error, "\(failure)")
        }
    }

    /// Behind the first picture the way back is over: a network that breaks then
    /// ends the session as it ends any other, and so it does without video. The
    /// Mac's right proof alone does not end it.
    func testWithoutAnEndOfVideoNothingIsTriedAgain() {
        var bench = Bench()
        XCTAssertNotNil(bench.ended(.transport(.unreachable("no route"))).error)
        bench = Bench()
        _ = bench.videoEnded()
        XCTAssertEqual(bench.ended(.transport(.refused)).pause, 2_000)
        bench.attempts.hostProved(publicKeyDigest: [1])
        XCTAssertEqual(bench.ended(.transport(.failed("Network is down"))).pause, 2_000)
        bench.attempts.hostProved(publicKeyDigest: [1])
        bench.attempts.memory.change { $0.hasPicture = true }
        XCTAssertNotNil(bench.ended(.transport(.unreachable("no route"))).error)
    }

    // MARK: Logins, and video once more

    /// Video that may not come back costs a login, and there are three.
    func testTheEndOfVideoCountsAndHasAnEnd() {
        var bench = Bench()
        XCTAssertTrue(bench.hasVideo)
        XCTAssertEqual(bench.attempts.logins, 1)
        for logins in [2, 3] {
            XCTAssertEqual(bench.videoEnded(.unreadable).pause, 0)
            XCTAssertEqual(bench.attempts.logins, logins)
            XCTAssertFalse(bench.hasVideo)
        }
        let end = bench.videoEnded(.unreadable)
        XCTAssertEqual(end.error?.message, "This Mac's encrypted session could not be kept going.")
        XCTAssertEqual(end.error?.offersUnencryptedRetry, false)
    }

    /// Video that had worked and stopped comes back as often as that happens,
    /// and no login is counted for it, also with none left.
    func testVideoThatWorkedCostsNoLogin() {
        var bench = Bench()
        for _ in 0..<20 {
            XCTAssertEqual(bench.videoEnded(mayComeBack: true).pause, 0)
            XCTAssertTrue(bench.hasVideo)
            bench.attempts.hostProved(publicKeyDigest: [1])
        }
        XCTAssertEqual(bench.attempts.logins, 1)
        _ = bench.videoEnded()
        XCTAssertEqual(bench.attempts.logins, 2)
        XCTAssertFalse(bench.hasVideo)
    }

    /// The tries of the way back keep what it was begun for.
    func testVideoIsStillWantedWhenTheMacWasOutOfReach() {
        var bench = Bench()
        _ = bench.videoEnded(mayComeBack: true)
        XCTAssertEqual(bench.ended(.transport(.unreachable("no route"))).pause, 2_000)
        XCTAssertTrue(bench.hasVideo)
        XCTAssertEqual(bench.attempts.logins, 1)
    }
}
