import Foundation
import RemoteCore
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// Whole sessions with video, and a network that lets nothing through for a
/// while, or a main connection that ends (docs/protocol/ard.md 29.4 and 29.5):
/// as in `HighPerformanceTests`. What the receiver makes of a gap is
/// `MediaGapTests`' business, on a clock of its own.
@MainActor
final class NetworkGapTests: XCTestCase {
    private typealias Habits = MediaPlay.Habits
    private static let stopped = "High Performance stopped; using Standard"

    /// Video that is missed soon, and a Mac whose signs of life come often
    /// enough to wait for.
    private static func limits(_ change: (inout ARDLimits) -> Void = { _ in }) -> ARDLimits {
        var limits = ARDLimits.patient
        limits.mediaSilenceWait = 3_000_000_000
        limits.lifeSignSpacing = 50_000_000
        limits.lifeSignWait = 100_000_000
        limits.videoReturnPause = 1_000_000
        change(&limits)
        return limits
    }

    private nonisolated static let often: @Sendable (FakeMac, Int) -> Void = { mac, _ in
        mac.media?.fake.change { $0.signOfLife = 200_000_000 }
    }

    private func modes(_ session: VideoSession) -> [String] {
        session.watcher.modes.map { $0.name + ($0.videoFailure.map { ": \($0.rawValue)" } ?? "") }
    }

    /// Video is on, and the client knows that this Mac gives signs of life.
    private func connect(_ session: VideoSession) {
        session.connectWithVideo()
        session.waitUntilTheMacHearsUs()
        session.wait("no sign of life") { ($0.shared.receivers.last?.counts.lifeSigns ?? 0) > 1 }
    }

    private func letPass(_ session: VideoSession, seconds: Double) {
        session.watcher.wait(seconds: seconds) { session.watcher.end != nil }
    }

    /// Nothing gets through for longer than any silence is borne, on neither
    /// connection. The session stays as it is, with its last picture, and goes
    /// on by itself; what was typed meanwhile arrives.
    func testASessionOutlivesAGap() {
        // On a slow machine the first packet can be long behind the second
        // sign of life.
        let session = VideoSession(limits: Self.limits { $0.lifeSignWait = 600_000_000_000 }, prepare: Self.often)
        connect(session)
        for key in [0x61, 0x62] as [UInt8] {
            session.mac.cutOff(true)
            letPass(session, seconds: 4.5)
            session.backend.key(RemoteKeysym(UInt32(key)), down: true)
            XCTAssertTrue(session.screen.isShowingVideo)
            XCTAssertEqual(session.watcher.states, [.connecting, .connected])
            session.mac.cutOff(false)
            session.watch(20)
            session.wait { $0.mac.seen.contains { $0.first == 4 && $0.last == key } }
        }
        XCTAssertEqual(session.shared.connections, 1)
        XCTAssertEqual(session.play.offers, 1)
        XCTAssertEqual(modes(session), ["Standard", "High Performance"])
        session.finish()
    }

    /// Only the video is blocked: the Mac's signs of life arrive, and the way
    /// back is taken as ever.
    func testVideoThatIsBlockedAloneGivesWay() {
        let session = VideoSession(limits: Self.limits(), prepare: Self.often)
        connect(session)
        session.play.fake.loses { _ in true }
        session.wait { $0.macs.count == 2 && $0.watcher.states.last == .connected && $0.screen.isShowingSurface }
        XCTAssertEqual(modes(session), ["Standard", "High Performance", "Standard: stopped"])
        XCTAssertEqual(session.watcher.modes.last?.notice, Self.stopped)
        XCTAssertTrue(session.watcher.stats.notes.contains { $0.code == "media.over" && $0.detail == "stopped: stopped" })
        session.finish()
    }

    // MARK: The Mac's word, late

    /// A refusal took a real Mac up to 4 seconds. It is still heard as one, and
    /// nothing on the screen says meanwhile that video is on its way.
    func testARefusalThatTakesFourSeconds() {
        var habits = Habits()
        (habits.replies, habits.sendsVideo, habits.answersAfter) = ([.refusal], false, 4)
        let session = VideoSession(habits, limits: Self.limits { $0.mediaAnswerWait = ARDLimits.standard.mediaAnswerWait })
        session.connect { $0.codes.contains("media.offer") }
        letPass(session, seconds: 1)
        XCTAssertEqual(session.watcher.modes.map { $0.notice ?? $0.name }, ["Standard"])
        XCTAssertTrue(session.screen.isShowingSurface)
        session.wait { $0.macs.count == 2 && $0.watcher.states.last == .connected && $0.screen.recorded.last == .end }
        XCTAssertEqual(session.failure, .notOffered)
        XCTAssertTrue(session.watcher.stats.notes.contains { $0.code == "media.over" && $0.detail == "notOffered: refused" })
        session.finish()
    }

    // MARK: The Mac's clean-up behind video

    /// The connection behind video comes when the Mac is done with the last
    /// one. By the real clock and the real rest: a little more than the second
    /// it was seen to need.
    func testTheNextConnectionComesBehindTheMacsCleanUp() {
        let service = FakeService()
        var habits = Habits()
        (habits.replies, habits.sendsVideo) = ([.refusal], false)
        var options = RFBOptions.patient
        options.limits.macRestMilliseconds = RFBOptions.standard.limits.macRestMilliseconds
        let session = VideoSession(habits, limits: Self.limits(), options: options, prepare: { mac, _ in
            mac.onEnd = { service.left() }
        }, makeMac: { _ in FakeMac(fault: service.takes() ? .none : .closesUnheard) })
        session.connect { $0.failure != nil && $0.watcher.states.last == .connected && $0.screen.recorded.last == .end }
        XCTAssertEqual(service.refused, 0)
        XCTAssertEqual(session.macs.count, 2)
        session.finish()
    }
}
