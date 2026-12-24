import Foundation
import RemoteCore
import Synchronization
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// Whole sessions with video where everything but the Mac is real: the
/// public backend, TCP and UDP through the system's sockets on the loopback,
/// and the system's decoder in software. What reaches the frame sink has to
/// be the pixels that were encoded.
@MainActor
final class HighPerformanceLoopbackTests: XCTestCase {
    /// The ports of the client, told to whichever Mac is the one in use.
    private final class Lookout: Sendable {
        let play = Mutex<MediaPlay?>(nil)
        let receivers = Mutex<[MediaReceiver]>([])
        func opened(_ receiver: MediaReceiver) {
            receivers.withLock { $0.append(receiver) }
            play.withLock { $0 }?.opened(receiver)
        }
    }

    private struct Loop {
        let mac: LoopbackMac
        let play: MediaPlay
        let backend: PlusARDBackend
        let watcher: Watcher
        let screen: ScreenRecorder
        let lookout: Lookout
    }

    private func connect(_ habits: MediaPlay.Habits = MediaPlay.Habits(), limits: ARDLimits,
                         prepare: (inout MediaMac) -> Void = { _ in }) throws -> Loop {
        let play = MediaPlay(habits, films: [128: Film(CarriedStrips.small, picturesInGroup: 3)])
        play.fake.change(prepare)
        let fake = FakeMac()
        fake.points = (64, 64)
        fake.media = play
        // For the way back: it has no video to show.
        let second = FakeMac()
        second.points = (64, 64)
        let mac = try XCTUnwrap(LoopbackMac(mac: fake, then: second))
        let lookout = Lookout()
        lookout.play.withLock { $0 = play }
        var configuration = PlusARDConfiguration(host: "127.0.0.1", port: mac.port, highPerformance: true)
        configuration.mediaProposals = MediaPlay.proposals
        let tools = MediaTools(loopbackCounts: true, wantedPorts: PerChannel { _ in 0 }, macPorts: { play.ports },
                               probe: { $0(.yes) }, makeDecoder: StripDecoderVideoTests.software,
                               opened: { lookout.opened($0) })
        let backend = PlusARDBackend(configuration: configuration, options: .patient, limits: limits,
                                     mediaTools: tools) { NetworkByteStream(host: "127.0.0.1", port: mac.port)! }
        let watcher = Watcher()
        let screen = ScreenRecorder()
        backend.delegate = watcher
        backend.statsSink = watcher.stats
        backend.frameSink = screen
        backend.connect()
        return Loop(mac: mac, play: play, backend: backend, watcher: watcher, screen: screen, lookout: lookout)
    }

    private func end(_ loop: Loop) {
        loop.backend.disconnect()
        loop.watcher.wait { loop.watcher.end != nil }
        // It has stopped by itself, because 1010 was on our list.
        loop.watcher.wait(seconds: 20) { !loop.play.isSending }
        XCTAssertFalse(loop.play.isSending)
        loop.play.stop()
        loop.mac.stop()
        XCTAssertEqual(loop.screen.problems, [])
        XCTAssertEqual(loop.play.problems, [])
        XCTAssertEqual(loop.screen.recorded.last, .detach)
    }

    /// Login, Standard, video, nothing more by UDP, and on in Standard over a
    /// new connection.
    func testFromTheLoginToVideoAndBackOverRealSockets() throws {
        try VideoMachine.needAnyDecoder()
        var limits = ARDLimits.patient
        limits.mediaSilenceWait = 3_000_000_000
        let loop = try connect(limits: limits)
        loop.watcher.wait { loop.screen.videoCount >= 10 || loop.watcher.end != nil }
        XCTAssertGreaterThanOrEqual(loop.screen.videoCount, 10, "\(loop.watcher.stats.notes.map(\.code))")
        loop.watcher.wait { loop.watcher.modes.last?.name == "High Performance" }
        XCTAssertEqual(loop.watcher.modes.map(\.name), ["Standard", "High Performance"])
        // The pixels are those of the strip that was sent under this time.
        let picture = try XCTUnwrap(loop.screen.lastPicture)
        let sent = try XCTUnwrap(loop.play.fake.mac.pictures.last { $0.timeStamp == picture.timeStamp })
        XCTAssertEqual(picture.strips.map { Pixels.sum($0.pixels) },
                       Array(CarriedStrips.smallSums[(4 * sent.picture)...].prefix(4)))
        XCTAssertEqual([picture.pixelWidth, picture.pixelHeight], [128, 128])
        // Its figures come the way that the others come.
        loop.watcher.wait { !loop.watcher.stats.video.isEmpty || loop.watcher.end != nil }
        XCTAssertGreaterThan(loop.watcher.stats.video.first?.keyPicturesReceived ?? 0, 0)

        loop.play.fake.change { $0.isSilent = { _ in true } }
        loop.watcher.wait { loop.screen.isShowingSurface || loop.watcher.end != nil }
        XCTAssertEqual(loop.watcher.modes.last?.videoFailure, .stopped)
        XCTAssertFalse(loop.screen.recorded.contains(.videoEnd) || loop.screen.recorded.contains(.detach))
        XCTAssertFalse(loop.play.isSending)
        loop.watcher.wait { loop.watcher.states.last == .connected }
        let updates = loop.watcher.stats.updates
        loop.mac.macs[1].paint()
        loop.watcher.wait { loop.watcher.stats.updates > updates }
        XCTAssertEqual(loop.watcher.states, [.connecting, .connected, .connecting, .connected])
        XCTAssertFalse(loop.mac.macs[1].seen.contains { $0.first == 28 })
        end(loop)
    }

    /// Without the tests' switch the same connection is one through a tunnel,
    /// as far as anybody can tell.
    func testTheLoopbackIsNoDirectPathForAnApp() throws {
        let fake = FakeMac()
        fake.media = MediaPlay()
        let mac = try XCTUnwrap(LoopbackMac(mac: fake))
        defer { mac.stop() }
        var configuration = PlusARDConfiguration(host: "127.0.0.1", port: mac.port, highPerformance: true)
        configuration.mediaProposals = MediaPlay.proposals
        let backend = PlusARDBackend(configuration: configuration, options: .patient, limits: .patient) {
            NetworkByteStream(host: "127.0.0.1", port: mac.port)!
        }
        let watcher = Watcher()
        let screen = ScreenRecorder()
        backend.delegate = watcher
        backend.frameSink = screen
        backend.connect()
        watcher.wait { watcher.modes.last?.videoFailure != nil || watcher.end != nil }
        XCTAssertEqual(watcher.modes.last?.videoFailure, .needsDirectConnection)
        XCTAssertFalse(fake.seen.contains { $0.first == 28 })
        backend.disconnect()
        watcher.wait { watcher.end != nil }
        XCTAssertEqual(screen.problems, [])
    }
}
