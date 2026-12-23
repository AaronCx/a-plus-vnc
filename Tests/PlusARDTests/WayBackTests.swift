import Foundation
import RemoteCore
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// From the end of video to the new connection without it, when that one does
/// not come up at the first try (docs/protocol/ard.md 29.5, "While the Mac
/// cannot be reached"): whole sessions as in `HighPerformanceTests`. How long
/// the tries go on is `ARDAttemptsTests`' business, on a clock of its own.
@MainActor
final class WayBackTests: XCTestCase {
    private typealias Habits = MediaPlay.Habits
    private static let stopped = "High Performance stopped; using Standard"

    /// Video that stops soon after its last packet, and tries that follow each
    /// other at once.
    private static var limits: ARDLimits {
        var limits = ARDLimits.patient
        limits.mediaSilenceWait = 3_000_000_000
        limits.lifeSignWait = 100_000_000
        limits.videoReturnPause = 1_000_000
        return limits
    }

    /// Ends the video of the first Mac, as a network does that lets nothing
    /// through.
    private func cut(_ session: VideoSession) {
        session.play.fake.change { $0.isSilent = { _ in true } }
    }

    private func assertThePictureWasKept(_ session: VideoSession, _ name: String = "", file: StaticString = #filePath,
                                         line: UInt = #line) {
        let calls = session.screen.recorded
        // The end of a session, where there is one, is its last call.
        XCTAssertFalse(calls.contains(.videoEnd) || calls.dropLast().contains(.detach), name, file: file, line: line)
        // Behind the last picture of video comes the next connection.
        let last = calls.lastIndex(of: .video(128, 128)) ?? 0
        XCTAssertEqual(calls[last + 1], .attach, name, file: file, line: line)
    }

    /// Everything a network without a way says, one after the other: the
    /// session goes on by itself, and nobody hears of an error.
    func testAMacOutOfReachIsTriedAgainUntilItIsBack() {
        let ends: [RemoteByteStreamEnd] = [
            .unreachable("No route to host"), .unreachable("Operation timed out"), .refused("Connection refused"),
            .failed("Network is down"), .unreachable("Network is unreachable"), .reset("Connection reset by peer"),
        ]
        let session = VideoSession(limits: Self.limits, noWay: { number in
            ends.indices.contains(number - 1) ? ends[number - 1] : nil
        })
        session.connectWithVideo()
        cut(session)
        session.wait { $0.macs.count == 2 && $0.watcher.states.last == .connected && $0.screen.isShowingSurface }
        XCTAssertEqual(session.shared.connections, 1 + ends.count + 1)
        XCTAssertEqual(session.watcher.states, [.connecting, .connected, .connecting, .connected])
        // Only the closed door is spoken of, as always (rfb.md 19, row 37).
        XCTAssertEqual(session.watcher.modes.map { $0.notice ?? $0.name }, [
            "Standard", "High Performance", Self.stopped,
            "Standard: the host closed the connection before it answered; trying again", Self.stopped,
        ])
        XCTAssertEqual(session.watcher.modes.last?.videoFailure, .stopped)
        XCTAssertEqual(session.watcher.requests, 2, "a try that reaches no Mac asks for nothing")
        XCTAssertEqual(session.macs[1].seen.filter { $0.first == 28 }.count, 0)
        assertThePictureWasKept(session)
        session.finish()
    }

    /// Right after a session a Mac closes for some seconds before it greets
    /// (33.10), here for longer than the tries of rfb.md 19, row 37, last.
    func testAMacThatDoesNotGreetYetIsTriedAgainAndThePictureStays() {
        let session = VideoSession(limits: Self.limits, makeMac: { number in
            FakeMac(fault: (1...7).contains(number) ? (number % 2 == 0 ? .closesUnheard : .closesAfterGreeting) : .none)
        })
        session.connectWithVideo()
        cut(session)
        session.wait { $0.macs.count == 9 && $0.watcher.states.last == .connected && $0.screen.isShowingSurface }
        XCTAssertEqual(session.watcher.states, [.connecting, .connected, .connecting, .connected])
        XCTAssertEqual(session.watcher.requests, 2)
        XCTAssertEqual(session.watcher.modes.last?.notice, Self.stopped)
        assertThePictureWasKept(session)
        session.finish()
    }

    /// A network that breaks again inside the login says nothing about the
    /// account: the login is made once more, wherever the first one was. The
    /// Mac refuses the offer here, so that no silence has to be waited for.
    func testALoginThatTheNetworkBreaksIsMadeAgain() {
        var habits = Habits()
        (habits.replies, habits.sendsVideo) = ([.refusal], false)
        for moment in FakeMac.Moment.allCases {
            let session = VideoSession(habits, limits: Self.limits, makeMac: {
                FakeMac(fault: $0 == 1 ? .networkBreaks(moment) : .none)
            })
            session.connect("\(moment)") {
                $0.macs.count == 3 && $0.watcher.states.last == .connected && $0.screen.recorded.last == .end
            }
            XCTAssertEqual(session.watcher.states, [.connecting, .connected, .connecting, .connected], "\(moment)")
            XCTAssertEqual(session.failure, .notOffered, "\(moment)")
            // It is asked behind the Mac's key.
            XCTAssertEqual(session.watcher.requests, moment == .beforeItsKey ? 2 : 3, "\(moment)")
            XCTAssertFalse(session.screen.recorded.contains(.detach), "\(moment)")
            session.finish()
        }
    }

    /// The Mac has proved itself, and the network breaks before the session has a
    /// picture: made again as well, and counted like every login. After the
    /// third the session ends.
    func testASessionThatTheNetworkBreaksBeforeItsPictureIsMadeAgain() {
        var habits = Habits()
        (habits.replies, habits.sendsVideo) = ([.refusal], false)
        for broken in 1...2 {
            let session = VideoSession(habits, limits: Self.limits, makeMac: {
                FakeMac(fault: $0 > 0 && $0 <= broken ? .networkBreaksAtTheStart : .none)
            })
            if broken == 1 {
                session.connect { $0.macs.count == 3 && $0.watcher.states.last == .connected && $0.screen.recorded.last == .end }
                XCTAssertEqual(session.watcher.states, [.connecting, .connected, .connecting, .connected])
                XCTAssertFalse(session.screen.recorded.contains(.detach))
            } else {
                session.connect { $0.watcher.end != nil }
                XCTAssertEqual(session.macs.count, 3)
                XCTAssertEqual(session.watcher.end??.category, .connection)
            }
            session.finish()
        }
    }

    /// With its picture the way back is over: a network that breaks then ends
    /// the session, as it ends any other.
    func testANetworkThatBreaksBehindThePictureEndsTheSession() {
        var habits = Habits()
        (habits.replies, habits.sendsVideo) = ([.refusal], false)
        let session = VideoSession(habits, limits: Self.limits)
        session.connect { $0.macs.count == 2 && $0.watcher.states.last == .connected && $0.screen.recorded.last == .end }
        session.macs[1].breakOff()
        session.wait { $0.watcher.end != nil }
        XCTAssertEqual(session.macs.count, 2)
        XCTAssertEqual(session.watcher.end??.category, .connection)
        session.finish()
    }

    /// Between the last picture of video and the first one of the new
    /// connection the sink is given no surface to show, which would be black
    /// (`RemoteFrameSink`, call 7): the layouts before it are updates too.
    func testNothingIsShownBeforeTheFirstPictureOfTheNewConnection() throws {
        let session = VideoSession(limits: Self.limits)
        session.connectWithVideo()
        cut(session)
        session.wait { $0.macs.count == 2 && $0.watcher.states.last == .connected && $0.screen.isShowingSurface }
        let calls = session.screen.recorded
        let begin = try XCTUnwrap(calls.lastIndex(of: .attach))
        let first = try XCTUnwrap(calls[begin...].firstIndex { if case .update = $0 { true } else { false } })
        XCTAssertFalse(calls[begin..<first].contains(.end), "\(calls[begin...first])")
        guard case .surface(_, _, let shade) = session.screen.shown else { return XCTFail("no surface") }
        XCTAssertNotEqual(shade, 0, "black")
        session.finish()
    }

    /// The Mac's word on the login ends the way back as it ends any other
    /// connection, at once.
    func testWhatTheMacSaysToTheLoginEndsTheWayBack() {
        let cases: [(String, RemoteBackendError.Category, String?, @Sendable () -> FakeMac)] = [
            ("another password", .authentication, "The Mac refused the name or the password.", { FakeMac(password: "new") }),
            ("a refused account", .authentication, nil, { FakeMac(fault: .refuseAccount) }),
            ("a wrong proof", .connection, nil, { FakeMac(fault: .wrongProof) }),
            ("another computer", .connection, nil, { FakeMac(fault: .greeting("RFB 003.008\n")) }),
        ]
        for (name, category, sentence, make) in cases {
            let session = VideoSession(limits: Self.limits, makeMac: { $0 == 0 ? FakeMac() : make() })
            session.connectWithVideo()
            cut(session)
            session.watcher.wait { session.watcher.end != nil }
            XCTAssertEqual(session.macs.count, 2, name)
            XCTAssertEqual(session.watcher.end??.category, category, name)
            if let sentence { XCTAssertEqual(session.watcher.end??.message, sentence, name) }
            XCTAssertEqual(session.watcher.modes.filter { !$0.isEncrypted }, [], name)
            assertThePictureWasKept(session, name)
            session.finish()
        }
    }

    /// A key that is not the saved one is told, and the Mac's proof decides,
    /// as at every login (5.11).
    func testAnotherKeyOnTheWayBackIsToldAndTheProofDecides() {
        let session = VideoSession(limits: Self.limits, makeMac: { $0 == 0 ? FakeMac() : FakeMac(key: .other) })
        session.connectWithVideo()
        cut(session)
        session.wait { $0.macs.count == 2 && $0.watcher.states.last == .connected && $0.screen.isShowingSurface }
        XCTAssertTrue(session.watcher.modes.contains { $0.notice == "This Mac's key has changed" })
        assertThePictureWasKept(session)
        session.finish()
    }

    /// The person closes at each moment of the way back: the end has no error,
    /// nothing is tried any more, and the kept picture is let go of.
    func testClosingAtEveryMomentOfTheWayBack() {
        var rest = RFBOptions.patient
        rest.limits.macRestMilliseconds = 600_000
        var pause = Self.limits
        // Longer than this test looks, and short enough for one more try
        // before the time for them is over (row 98).
        pause.videoReturnPause = 40_000_000_000
        var door = RFBOptions.patient
        door.limits.greetingWaits = [15_000]
        let silent: @Sendable (Int) -> FakeMac = { FakeMac(fault: $0 == 0 ? .none : .silentAfterProof) }
        let shut: @Sendable (Int) -> FakeMac = { FakeMac(fault: $0 == 0 ? .none : .closesUnheard) }
        let noWay: @Sendable (Int) -> RemoteByteStreamEnd? = { $0 == 0 ? nil : .unreachable("No route to host") }
        let moments: [(String, VideoSession, (VideoSession) -> Bool)] = [
            ("the Mac's rest", VideoSession(limits: Self.limits, options: rest), { $0.watcher.states.last == .connecting }),
            ("between two tries", VideoSession(limits: pause, noWay: noWay), { $0.shared.connections == 2 }),
            ("a closed door", VideoSession(limits: Self.limits, options: door, makeMac: shut),
             { $0.watcher.modes.last?.notice?.hasSuffix("trying again") == true }),
            ("the login", VideoSession(limits: Self.limits, makeMac: silent), { $0.watcher.requests == 2 }),
        ]
        for (name, session, moment) in moments {
            session.connectWithVideo()
            cut(session)
            session.wait(name, until: moment)
            XCTAssertTrue(session.screen.isShowingVideo, "\(name): the last picture is still there")
            let connections = session.shared.connections
            session.backend.disconnect()
            session.watcher.wait { session.watcher.end != nil }
            XCTAssertEqual(session.watcher.end, .some(nil), name)
            let deadline = Date().addingTimeInterval(0.1)
            session.watcher.wait { Date() > deadline }
            XCTAssertEqual(session.shared.connections, connections, name)
            session.finish()
        }
    }

    /// What is typed until the new connection is up goes nowhere, and neither
    /// does it wait.
    func testWhatIsTypedOnTheWayBackIsDropped() {
        let session = VideoSession(limits: Self.limits, makeMac: { FakeMac(fault: $0 == 1 ? .closesUnheard : .none) })
        session.connectWithVideo()
        cut(session)
        session.wait { $0.watcher.states.last == .connecting }
        session.backend.key(RemoteKeysym(0x61), down: true)
        XCTAssertFalse(session.backend.chooseDisplay(nil))
        session.wait { $0.macs.count == 3 && $0.watcher.states.last == .connected }
        session.backend.key(RemoteKeysym(0x62), down: true)
        session.wait { !$0.mac.seen.filter { $0.first == 4 }.isEmpty }
        XCTAssertEqual(session.mac.seen.filter { $0.first == 4 }, [[4, 1, 0, 0, 0, 0, 0, 0x62]])
        session.finish()
    }

    // MARK: Video once more

    /// Video that had worked for long enough and stopped is offered again in
    /// the new connection; how it ends there decides whether it is once more.
    func testVideoThatWorkedAndStoppedIsOfferedAgain() {
        var limits = Self.limits
        limits.undecodedWait = 1_000_000_000
        limits.videoThatWorked = 100_000_000
        let session = VideoSession(limits: limits)
        for number in 1...4 {
            if number == 1 { session.connectWithVideo() }
            session.wait("\(number)") { $0.macs.count == number && $0.isVideoOn && $0.play.offers == 1 }
            session.watch()
            session.wait("\(number)") { $0.shared.receivers.last!.counts.running >= limits.videoThatWorked }
            if number < 4 { cut(session) }
        }
        XCTAssertEqual(session.watcher.modes.map { $0.name + ($0.videoFailure.map { ": \($0.rawValue)" } ?? "") },
                       ["Standard", "High Performance"]
                           + (1...3).flatMap { _ in ["Standard: stopped", "High Performance"] })
        // Four logins, of which the first one counts: there is room for the
        // one that every other end of video costs.
        session.decoder.answer { _ in .failed(-12_909) }
        session.wait { $0.macs.count == 5 && $0.watcher.states.last == .connected && $0.screen.isShowingSurface }
        XCTAssertEqual(session.failure, .unreadable)
        XCTAssertEqual(session.mac.seen.filter { $0.first == 28 }.count, 0)
        XCTAssertFalse(session.screen.recorded.contains(.videoEnd))
        session.finish()
    }
}
