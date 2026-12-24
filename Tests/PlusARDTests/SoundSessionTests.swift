import Foundation
import RemoteCore
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// The Mac's sound in whole sessions (docs/protocol/ard.md 28.5): the public
/// backend, and a fake Mac that sends packets of real sound over the loopback
/// beside its video. The test reads the app's buffer, and no audio device is
/// ever opened.
@MainActor
final class SoundSessionTests: XCTestCase {
    private static let ms = SoundMaker.ms

    /// A session whose Macs all play the tone.
    private func session(limits: ARDLimits = .patient, make: @escaping SoundDecoderMaker = SoundConverter.make,
                         displays: Int = 1) -> VideoSession {
        VideoSession(limits: limits, makeSound: make, prepare: { mac, _ in
            mac.displays = displays
            mac.media!.fake.change { $0.plays = SoundMaker.loop }
        })
    }

    /// Reads as much as comes, for so long that a second and more of it is
    /// there. It never reads the buffer empty: how fast this machine is makes no
    /// difference then.
    ///
    /// Where nothing waits it reads all the same, and keeps nothing of that. A
    /// test that is held up for longer than the buffer has room finds it
    /// cleared, and nothing more finds room in it until somebody has read.
    private func listen(_ session: VideoSession, _ buffer: RemoteSoundBuffer, blocks: Int = 160,
                        file: StaticString = #filePath, line: UInt = #line) -> Heard {
        var (heard, nothing) = (Heard(), Heard())
        session.wait("no sound", file: file, line: line) { _ in
            if buffer.waiting == 0 { nothing.read(buffer, SoundMaker.frames) }
            while buffer.waiting >= buffer.target + SoundMaker.frames { heard.read(buffer, SoundMaker.frames) }
            return heard.left.count >= blocks * SoundMaker.frames
        }
        return heard
    }

    /// Whether the backend had sound each time it told a mode.
    private func hadSound(_ session: VideoSession) -> [Bool] { session.watcher.capabilities.map { $0.contains(.sound) } }
    private func counts(_ session: VideoSession) -> SoundCounts { session.shared.receivers.last?.counts.sound ?? SoundCounts() }

    /// In both channels. They are not compared sample by sample: where the
    /// decoder made up a block for the buffer they differ a little.
    private func assertTheTone(_ heard: Heard, file: StaticString = #filePath, line: UInt = #line) {
        for channel in [heard.left, heard.right] {
            // Behind the beginning.
            let samples = channel.dropFirst(20 * SoundMaker.frames)
            XCTAssertEqual(Heard.frequency(samples), 440, accuracy: 5, file: file, line: line)
            XCTAssertEqual(Heard.loudness(samples), 0.3, accuracy: 0.02, file: file, line: line)
        }
    }

    // MARK: Heard

    func testWhatTheMacPlaysComesToTheAppsBuffer() {
        let log = WatchedSoundDecoder.Log()
        let session = self.session(make: log.maker)
        let buffer = RemoteSoundBuffer()
        session.backend.sound = buffer
        XCTAssertFalse(session.backend.capabilities.contains(.sound))
        session.connectWithVideo()
        assertTheTone(listen(session, buffer))
        XCTAssertEqual(hadSound(session), [false, true], "with High Performance, and at the moment it is told")
        XCTAssertTrue(session.backend.capabilities.contains(.sound))
        session.wait { counts($0).decoded > 150 }
        XCTAssertEqual(counts(session).refused, 0)
        session.finish()
        XCTAssertFalse(session.backend.capabilities.contains(.sound))
        session.watcher.wait { log.alive == 0 }
        XCTAssertEqual([log.made, log.alive], [1, 0])
    }

    /// The app does not read for as long as the buffer has room and longer, as
    /// when something else took its audio away. Then it reads again.
    func testAnAppThatDidNotReadHearsTheSoundAgain() {
        let session = self.session()
        let buffer = RemoteSoundBuffer()
        session.backend.sound = buffer
        session.connectWithVideo()
        session.wait { counts($0).decoded > 120 }
        XCTAssertEqual(buffer.waiting, 0, "nothing from the absence is kept")
        assertTheTone(listen(session, buffer))
        session.finish()
    }

    /// Off: the packets come and are counted, as before there was any sound,
    /// and there is no decoder. The owner hears that there could be sound.
    func testWithoutABufferNothingIsDecoded() {
        let log = WatchedSoundDecoder.Log()
        let session = self.session(make: log.maker)
        session.connectWithVideo()
        session.wait { ($0.shared.receivers.last?.counts.soundPackets ?? 0) > 60 }
        XCTAssertTrue(session.backend.capabilities.contains(.sound))
        XCTAssertEqual(log.made, 0)
        XCTAssertEqual(counts(session), SoundCounts())
        session.finish()
        XCTAssertEqual(log.made, 0)
    }

    func testOnOffAndOnAgainInOneSession() {
        let log = WatchedSoundDecoder.Log()
        let session = self.session(make: log.maker)
        let buffer = RemoteSoundBuffer()
        session.connectWithVideo()
        session.backend.sound = buffer
        assertTheTone(listen(session, buffer))
        session.backend.sound = nil
        session.watcher.wait { log.alive == 0 }
        XCTAssertEqual([log.made, log.alive], [1, 0])
        let (waiting, decoded) = (buffer.waiting, log.given.count)
        let came = session.shared.receivers.last!.counts.soundPackets
        session.wait { $0.shared.receivers.last!.counts.soundPackets > came + 30 }
        XCTAssertEqual([buffer.waiting, log.given.count], [waiting, decoded])
        session.backend.sound = buffer
        assertTheTone(listen(session, buffer))
        XCTAssertEqual(log.made, 2)
        XCTAssertEqual(hadSound(session), [false, true], "the switch is the owner's and changes nothing here")
        session.finish()
    }

    /// 27: another display has another offer, and so other keys, and the same
    /// sound goes on.
    func testTheSoundGoesOnWithAnotherDisplay() {
        let log = WatchedSoundDecoder.Log()
        let session = self.session(make: log.maker, displays: 2)
        let buffer = RemoteSoundBuffer()
        session.backend.sound = buffer
        session.connectWithVideo()
        _ = listen(session, buffer, blocks: 30)
        XCTAssertTrue(session.backend.chooseDisplay(8))
        session.wait { $0.codes.filter { $0 == "media.picture" }.count == 2 }
        session.wait { _ in
            var heard = Heard()
            while buffer.waiting > buffer.target { heard.read(buffer, SoundMaker.frames) }
            return log.resets == 2
        }
        assertTheTone(listen(session, buffer))
        XCTAssertEqual(log.made, 1)
        XCTAssertEqual(session.macs.count, 1)
        session.finish()
    }

    // MARK: The end of the video, and another connection

    /// The sound goes with the video. The connection that the backend makes
    /// then finds the buffer where it was, and with video there is sound.
    func testTheSoundGoesAndComesWithTheVideo() {
        var limits = ARDLimits.patient
        limits.mediaSilenceWait = 3_000_000_000
        limits.lifeSignWait = 100_000_000
        limits.videoReturnPause = 1_000_000
        limits.videoThatWorked = 100_000_000
        let log = WatchedSoundDecoder.Log()
        let session = self.session(limits: limits, make: log.maker)
        let buffer = RemoteSoundBuffer()
        session.backend.sound = buffer
        session.connectWithVideo()
        assertTheTone(listen(session, buffer))
        session.wait { $0.shared.receivers.last!.counts.running >= limits.videoThatWorked }
        session.play.fake.change { $0.isSilent = { _ in true } }
        session.wait { $0.failure == .stopped }
        XCTAssertFalse(session.backend.capabilities.contains(.sound))
        session.wait { $0.macs.count == 2 && $0.isVideoOn }
        assertTheTone(listen(session, buffer))
        XCTAssertEqual(session.watcher.modes.map(\.name),
                       ["Standard", "High Performance", "Standard", "High Performance"])
        XCTAssertEqual(hadSound(session), [false, true, false, true])
        XCTAssertEqual(log.made, 2)
        session.finish()
        session.watcher.wait { log.alive == 0 }
        XCTAssertEqual(log.alive, 0)
    }

    // MARK: Given up

    /// Row 110, and a system without the decoder: the owner is told in words,
    /// the sound is gone, and the video goes on.
    func testSoundThatCannotBeDecodedIsToldAndTheVideoGoesOn() {
        for isMissing in [false, true] {
            let log = WatchedSoundDecoder.Log { _ in -50 }
            if isMissing { log.refuse(-11) }
            let session = self.session(make: log.maker)
            session.backend.sound = RemoteSoundBuffer()
            session.connectWithVideo()
            session.wait { $0.watcher.modes.last?.notice != nil }
            XCTAssertEqual(session.watcher.modes.last,
                           RemoteSessionMode(name: "High Performance", isEncrypted: true,
                                             notice: "The Mac's sound cannot be played"))
            XCTAssertEqual(hadSound(session), [false, true, false])
            XCTAssertFalse(session.backend.capabilities.contains(.sound))
            XCTAssertEqual(session.watcher.stats.notes.filter { $0.code == "media.sound" }.count, 1)
            session.watch(20)
            // Setting it once more does not begin it again.
            session.backend.sound = RemoteSoundBuffer()
            session.watch()
            XCTAssertEqual([log.made, log.alive], [isMissing ? 0 : 1, 0])
            XCTAssertEqual(session.watcher.modes.count, 3)
            XCTAssertEqual(session.macs.count, 1)
            session.finish()
        }
    }

    /// Standard mode has no sound, and a buffer changes nothing: neither without
    /// High Performance nor while video is offered and has not come.
    func testStandardModeHasNoSound() {
        for isOn in [false, true] {
            var habits = MediaPlay.Habits()
            habits.sendsVideo = false
            let session = VideoSession(habits, isOn: isOn)
            session.backend.sound = RemoteSoundBuffer()
            session.connect { $0.screen.isShowingSurface && (!isOn || $0.play.offers == 1) }
            // The Mac's displays are known, so the session has told what it can.
            session.mac.sendLayoutAgain()
            session.wait { $0.backend.capabilities.contains(.displayChoice) }
            session.watcher.wait(seconds: 0.3) { session.backend.capabilities.contains(.sound) }
            XCTAssertFalse(session.backend.capabilities.contains(.sound))
            XCTAssertEqual(hadSound(session), [false])
            session.finish()
        }
    }
}
