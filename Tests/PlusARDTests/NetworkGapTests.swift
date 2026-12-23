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

    /// The gap is too long for the main connection: then it is the way back,
    /// with the last picture and as many tries as it takes.
    func testAMainConnectionThatEndsInAGapTakesTheWayBack() {
        for hasWorked in [false, true] {
            let session = VideoSession(limits: Self.limits { $0.videoThatWorked = hasWorked ? 0 : 600_000_000_000 },
                                       prepare: Self.often,
                                       noWay: { (1...3).contains($0) ? .unreachable("No route to host") : nil })
            connect(session)
            session.mac.cutOff(true)
            letPass(session, seconds: 0.2)
            session.mac.breakOff()
            session.wait("\(hasWorked)") {
                $0.macs.count == 2 && $0.watcher.states.last == .connected
                    && (hasWorked ? $0.isVideoOn : $0.screen.isShowingSurface)
            }
            XCTAssertEqual(session.shared.connections, 5)
            XCTAssertEqual(session.watcher.states, [.connecting, .connected, .connecting, .connected])
            XCTAssertEqual(modes(session), ["Standard", "High Performance", "Standard: stopped"]
                + (hasWorked ? ["High Performance"] : []))
            XCTAssertFalse(session.screen.recorded.contains(.videoEnd) || session.screen.recorded.contains(.detach))
            session.macs[0].cutOff(false)
            session.finish()
        }
    }

    // MARK: A main connection that ends behind the offer

    /// An older Mac may close at a message it does not know. That is a failure
    /// of video, and the session goes on without it: once, whatever the second
    /// connection does.
    func testAMacThatClosesAtTheOfferIsConnectedToWithoutVideo() {
        for (end, reason) in [(MediaPlay.End.close, RemoteSessionMode.VideoFailure.notOffered), (.network, .stopped)] {
            var habits = Habits()
            (habits.endsAtOffer, habits.sendsVideo) = (end, false)
            let session = VideoSession(habits, limits: Self.limits())
            session.connect("\(end)") {
                $0.macs.count == 2 && $0.watcher.states.last == .connected && $0.screen.isShowingSurface
            }
            XCTAssertEqual(session.failure, reason, "\(end)")
            XCTAssertEqual(session.watcher.states, [.connecting, .connected, .connecting, .connected], "\(end)")
            XCTAssertEqual(session.macs.map { $0.seen.filter { $0.first == 28 }.count }, [1, 0], "\(end)")
            XCTAssertFalse(session.screen.recorded.contains(.detach), "\(end)")
            if end == .close {
                session.mac.hangUp()
                session.watcher.wait { session.watcher.end != nil }
                XCTAssertEqual(session.watcher.end, .some(nil))
                XCTAssertEqual(session.macs.count, 2, "a session without video ends as ever")
            }
            session.finish()
        }
    }

    /// The same behind its answer or its first packet, with no picture yet.
    func testAMacThatClosesBeforeTheFirstPicture() {
        for (code, replies) in [("media.announcement", [MediaPlay.Reply.answer]), ("media.firstPacket", [.answer]),
                                ("media.firstPacket", [])] {
            var habits = Habits()
            habits.replies = replies
            let session = VideoSession(habits, limits: Self.limits { $0.mediaSilenceWait = 600_000_000_000 })
            session.decoder.answer(nil)
            session.connect(code) { $0.codes.contains(code) && $0.codes.contains("media.firstPacket") }
            session.mac.hangUp()
            session.wait(code) {
                $0.macs.count == 2 && $0.watcher.states.last == .connected && $0.screen.isShowingSurface
            }
            XCTAssertEqual(session.failure, .stopped, code)
            session.decoder.finishAll()
            session.finish()
        }
    }

    /// Once video has been on the screen, a Mac that closes ends the session:
    /// somebody there may have wanted that.
    func testAMacThatClosesDuringVideoEndsTheSession() {
        let session = VideoSession(limits: Self.limits())
        session.connectWithVideo()
        session.mac.hangUp()
        session.watcher.wait { session.watcher.end != nil }
        XCTAssertEqual(session.macs.count, 1)
        session.finish()
    }

    /// But while the client did not run, nobody could tell a wish from a Mac
    /// that had given it up, whatever the system calls the end: then it is the
    /// way back (29.5).
    func testAMacThatHangsUpDuringAPauseIsConnectedToAgain() throws {
        for end in [RemoteByteStreamEnd.closedByPeer, .reset("Connection reset by peer"), .failed("Broken pipe")] {
            let session = VideoSession(limits: Self.limits {
                ($0.mediaSilenceWait, $0.lull) = (600_000_000_000, 1_000_000_000)
            })
            session.connectWithVideo()
            session.waitUntilTheMacHearsUs()
            let goOn = MediaReceiverTests.hold(try XCTUnwrap(session.shared.receivers.first))
            letPass(session, seconds: 1.2)
            session.mac.breakOff(end)
            letPass(session, seconds: 0.2)
            goOn()
            session.wait("\(end)") {
                $0.macs.count == 2 && $0.watcher.states.last == .connected && $0.screen.isShowingSurface
            }
            XCTAssertEqual(modes(session), ["Standard", "High Performance", "Standard: stopped"], "\(end)")
            XCTAssertEqual(session.watcher.states, [.connecting, .connected, .connecting, .connected], "\(end)")
            XCTAssertFalse(session.screen.recorded.contains(.videoEnd) || session.screen.recorded.contains(.detach))
            session.macs[0].cutOff(false)
            session.finish()
        }
    }

    // MARK: A display that sleeps

    /// The display goes to sleep with a loss that nothing can make good before
    /// it wakes, and stays asleep for longer than any wait lasts. On waking the
    /// Mac ends its media, and the video goes on in the same session.
    func testADisplayThatSleepsAndWakes() {
        let session = VideoSession(limits: Self.limits {
            ($0.keyPictureWait, $0.pictureSilenceWait) = (1_000_000_000, 1_000_000_000)
        }, prepare: Self.often)
        connect(session)
        for offers in 2...3 {
            session.play.fake.loses { if case .strip = $0.label { true } else { false } }
            letPass(session, seconds: 0.1)
            session.mac.sleep(true)
            session.wait { $0.codes.filter { $0 == "notice.5" }.count == offers - 1 }
            session.play.fake.loses { _ in false }
            letPass(session, seconds: 2.5)
            XCTAssertEqual(session.watcher.states, [.connecting, .connected])
            session.mac.sleep(false)
            session.wait { $0.play.offers == offers }
            session.watch(20)
        }
        XCTAssertEqual(modes(session), ["Standard", "High Performance"])
        XCTAssertEqual(session.shared.connections, 1)
        session.finish()
    }

    /// The display was awake for too short a time for an offer, so the Mac has
    /// ended its media and sends none while it sleeps again. That is no pause: it
    /// still says that it is there, and one that closes now ends the session as at
    /// any other time.
    func testAMacThatClosesWhileItsDisplaySleepsAgain() throws {
        let session = VideoSession(limits: Self.limits {
            ($0.mediaSilenceWait, $0.lull) = (600_000_000_000, 2_000_000_000)
        }, prepare: Self.often)
        connect(session)
        session.mac.sleep(true)
        session.mac.sleep(false, isShort: true)
        session.mac.sleep(true)
        session.wait { $0.codes.filter { $0 == "notice.5" }.count == 2 }
        letPass(session, seconds: 2.5)
        let receiver = try XCTUnwrap(session.shared.receivers.first)
        // A machine that stood still for so long meanwhile was away.
        session.wait("away") { _ in !receiver.hasJustBeenAway }
        session.mac.hangUp()
        session.watcher.wait { session.watcher.end != nil }
        XCTAssertEqual(session.watcher.end, .some(nil))
        XCTAssertEqual(session.macs.count, 1)
        session.finish()
    }

    /// A Mac that has ended nothing on waking: the video it still sends goes on,
    /// with a key picture for what was lost.
    func testADisplayThatWakesAndGoesOn() {
        let session = VideoSession(limits: Self.limits { $0.displayWakeWait = 300_000_000 }, prepare: Self.often)
        connect(session)
        session.play.fake.loses { if case .strip = $0.label { true } else { false } }
        letPass(session, seconds: 0.1)
        session.mac.sleep(true)
        session.wait { $0.codes.contains("notice.5") }
        session.play.fake.loses { _ in false }
        letPass(session, seconds: 0.5)
        session.mac.sleep(false, goesOn: true)
        session.wait { $0.codes.contains("notice.6") }
        session.watch(20)
        XCTAssertEqual(session.play.offers, 1)
        XCTAssertEqual(modes(session), ["Standard", "High Performance"])
        session.finish()
    }

    // MARK: Our own word

    /// Row 105: nobody types, and the client says something all the same. The
    /// Mac takes it for what it is, and the video goes on.
    func testTheClientSaysSomethingDuringVideo() {
        let session = VideoSession(limits: Self.limits { $0.clientWordSpacing = 50_000_000 })
        session.connectWithVideo()
        let before = session.mac.seen.count
        session.wait { $0.mac.seen.count >= before + 5 }
        XCTAssertEqual(Set(session.mac.seen[before...]), [[3, 1, 0, 0, 0, 0, 0, 64, 0, 64]])
        session.watch(20)
        XCTAssertEqual(session.shared.connections, 1)
        session.finish()
    }

    /// Whatever comes on the main connection says that the network is there, a
    /// rectangle as well.
    func testARectangleIsASignOfLifeToo() {
        let session = VideoSession(limits: Self.limits(), prepare: { mac, _ in mac.media?.fake.change { $0.signOfLife = nil } })
        session.connectWithVideo()
        session.waitUntilTheMacHearsUs()
        func signs() -> Int { session.shared.receivers.last?.counts.lifeSigns ?? 0 }
        let before = signs()
        session.wait { session in
            session.mac.paint()
            return signs() > before + 2
        }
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

    /// Behind a gap that ended the old connection both reach the Mac together,
    /// which no wait can help. It closes the new one and every other for 15
    /// seconds, here of 40 milliseconds each, and the tries outlast that.
    func testTheTriesOutlastAMacThatRefusesEverybody() {
        let service = FakeService(second: 40_000_000)
        var options = RFBOptions.patient
        options.limits.greetingWaits = RFBOptions.standard.limits.greetingWaits.map { $0 / 25 }
        let session = VideoSession(limits: Self.limits { $0.videoReturnPause = ARDLimits.standard.videoReturnPause / 25 },
                                   options: options, prepare: { mac, number in
            Self.often(mac, number)
            if number == 0 { mac.onEnd = { service.left() } }
        }, makeMac: { number in
            // The network is back, and brings the old connection's end first.
            if number == 1 { service.left() }
            return FakeMac(fault: number == 0 || service.takes() ? .none : .closesUnheard)
        })
        connect(session)
        session.mac.cutOff(true)
        session.mac.breakOff()
        session.wait { $0.watcher.states.last == .connected && $0.macs.count > 2 && $0.screen.isShowingSurface }
        XCTAssertGreaterThan(service.refused, 0)
        XCTAssertEqual(session.macs.count, 2 + service.refused)
        XCTAssertEqual(session.watcher.states, [.connecting, .connected, .connecting, .connected])
        XCTAssertFalse(session.screen.recorded.contains(.videoEnd) || session.screen.recorded.contains(.detach))
        XCTAssertEqual(session.watcher.modes.last?.notice, Self.stopped)
        session.macs[0].cutOff(false)
        session.finish()
    }
}
