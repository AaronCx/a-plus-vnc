import Foundation
import RemoteCore
import XCTest
@testable import PlusARD

/// The whole way of the sound with Apple's decoder, from packets that its own
/// encoder made to what an app reads (docs/protocol/ard.md 28). All of it is
/// in memory: no audio device is opened, and nothing is heard.
final class SoundTrackTests: XCTestCase {
    private static let ms = SoundMaker.ms
    private static let step = SoundMaker.step
    private static let frames = SoundMaker.frames
    /// More than a tone and the fades of the buffer have, and far less than
    /// a hole in it, which has 0.8 (28.2).
    private static let noClick: Float = 0.05

    /// The tone and nothing else is in these samples.
    private func assertTheTone(_ samples: ArraySlice<Float>, _ text: String = "", file: StaticString = #filePath,
                               line: UInt = #line) {
        XCTAssertGreaterThan(samples.count, 24_000, text, file: file, line: line)
        XCTAssertEqual(Heard.frequency(samples), 440, accuracy: 2, text, file: file, line: line)
        XCTAssertEqual(Heard.loudness(samples), 0.3, accuracy: 0.003, text, file: file, line: line)
        XCTAssertLessThan(Heard.click(samples), 0.005, text, file: file, line: line)
    }

    // MARK: The decoder

    func testThePacketsAreWhatTheNotesSay() {
        XCTAssertEqual(SoundMaker.loop.count, 100)
        for packet in SoundMaker.loop { XCTAssertTrue((50...600).contains(packet.count), "\(packet.count)") }
        let silent = SoundMaker.packets([Float](repeating: 0, count: 40 * Self.frames))
        XCTAssertEqual(silent.last, ARDNumbers.MediaType.silence)
        XCTAssertGreaterThan(silent.count, 10)
    }

    func testTheDecoderGivesBackTheTone() throws {
        let decoder = try SoundConverter.make().get()
        var heard = Heard()
        var block = [Float](repeating: 0, count: 2 * Self.frames)
        for number in 0..<300 {
            let packet = SoundMaker.loop[number % 100]
            let status = packet.withUnsafeBytes { packet in
                block.withUnsafeMutableBufferPointer { decoder.decode(packet, into: $0) }
            }
            XCTAssertEqual(status, noErr)
            heard.add(block)
        }
        XCTAssertEqual(heard.left, heard.right)
        assertTheTone(heard.left[(10 * Self.frames)...])
    }

    /// What it cannot read does it no harm, and it says so.
    func testTheDecoderOutlivesWhatItCannotRead() throws {
        let decoder = try SoundConverter.make().get()
        var block = [Float](repeating: 0, count: 2 * Self.frames)
        func decode(_ packet: [UInt8]) -> OSStatus {
            packet.withUnsafeBytes { packet in block.withUnsafeMutableBufferPointer { decoder.decode(packet, into: $0) } }
        }
        for packet in SoundMaker.loop { XCTAssertEqual(decode(packet), noErr) }
        XCTAssertNotEqual(decode([UInt8](repeating: 0xff, count: 40)), noErr)
        XCTAssertNotEqual(decode(Array(SoundMaker.loop[0].prefix(SoundMaker.loop[0].count / 2))), noErr)
        XCTAssertNotEqual(decode([0]), noErr)
        XCTAssertNotEqual(decode([UInt8](repeating: 1, count: ARDLimits.standard.soundPacketBytes + 1)), noErr)
        XCTAssertEqual(decode([]), noErr, "it makes up a lost one")
        var heard = Heard()
        for number in 0..<200 {
            XCTAssertEqual(decode(SoundMaker.loop[number % 100]), noErr)
            heard.add(block)
        }
        assertTheTone(heard.left[(10 * Self.frames)...])
    }

    // MARK: The whole way

    func testATonePlayedByTheMacIsHeardAsItIs() {
        let line = SoundLine()
        line.play(0..<500)
        XCTAssertEqual(line.heard.left, line.heard.right)
        assertTheTone(line.heard.left[(20 * Self.frames)...])
        XCTAssertEqual(line.counts, SoundCounts(decoded: 500))
        XCTAssertEqual(line.outlet.buffer?.dryCount, 0)
        XCTAssertEqual(line.outlet.buffer?.target, 1_920)
        XCTAssertEqual(line.failures, [])
    }

    /// 28.2: a hole that is mended in front of the decoder is no click, and one
    /// behind it is a loud one, which shows that this test hears clicks.
    func testLostPacketsDoNotClick() throws {
        for lost in [1, 2, 3, 20, 40] {
            let line = SoundLine()
            // So that the hole is known before the buffer is empty.
            for number in 0..<6 { line.come(SoundMaker.loop[number], number, at: UInt64(number) * Self.step) }
            line.play(6..<400, loses: Set(200..<(200 + lost)))
            let sound = line.heard.left
            XCTAssertLessThan(Heard.click(sound[...]), Self.noClick, "\(lost)")
            assertTheTone(sound[(250 * Self.frames)...], "\(lost)")
            assertTheTone(sound[(20 * Self.frames)..<(190 * Self.frames)], "\(lost)")
            XCTAssertEqual(line.counts.decoded, 400 - lost)
            if lost <= 2 { XCTAssertEqual(line.counts.filled, lost) }
        }
        let decoder = try SoundConverter.make().get()
        var (heard, block) = (Heard(), [Float](repeating: 0, count: 2 * Self.frames))
        for number in 0..<100 {
            _ = SoundMaker.loop[number].withUnsafeBytes { packet in
                block.withUnsafeMutableBufferPointer { decoder.decode(packet, into: $0) }
            }
            heard.add(number == 50 ? [Float](repeating: 0, count: block.count) : block)
        }
        XCTAssertGreaterThan(Heard.click(heard.left[(20 * Self.frames)...]), 10 * Self.noClick)
    }

    func testPacketsThatOvertookEachOtherSoundTheSame() {
        let (good, mixed) = (SoundLine(), SoundLine())
        for line in [good, mixed] {
            for number in 0..<5 { line.come(SoundMaker.loop[number], number, at: UInt64(number) * Self.step) }
        }
        for place in 5..<400 {
            let time = UInt64(place) * Self.step
            good.come(SoundMaker.loop[place % 100], place, at: time)
            // In groups of three, the first one last.
            let number = place < 398 ? (place - 5) / 3 * 3 + 5 + ((place - 5) % 3 + 1) % 3 : place
            mixed.come(SoundMaker.loop[number % 100], number, at: time)
            for line in [good, mixed] { line.heard.read(line.outlet.buffer!, Self.frames) }
        }
        XCTAssertEqual(mixed.counts, SoundCounts(decoded: 400))
        XCTAssertEqual(good.heard.left, mixed.heard.left)
        assertTheTone(mixed.heard.left[(20 * Self.frames)...])
    }

    /// Nothing comes for 150 milliseconds, and then everything.
    func testABurstBehindAGap() {
        let line = SoundLine()
        line.play(0..<200)
        for _ in 0..<15 { line.heard.read(line.outlet.buffer!, Self.frames) }
        for number in 200..<215 { line.come(SoundMaker.loop[number % 100], number, at: 2_150 * Self.ms) }
        line.play(215..<900)
        XCTAssertEqual(line.outlet.buffer?.dryCount, 1)
        XCTAssertLessThan(Heard.click(line.heard.left[...]), Self.noClick)
        assertTheTone(line.heard.left[(700 * Self.frames)...])
        // What the gap has left behind is worked off, and with it the delay.
        XCTAssertLessThanOrEqual(line.outlet.buffer!.waiting, 2_880 + 960)
        XCTAssertGreaterThan(line.counts.leftOut, 0)
    }

    /// The network holds everything back for as long as row 108 allows, and
    /// then all of it is decoded before the app reads again. That is no absence
    /// of the app: it goes on with the newest of it at once (row 72).
    func testTheNewestOfALongBurstIsHeardAtOnce() throws {
        let count = ARDLimits.standard.soundPacketsWaiting
        let line = SoundLine()
        let buffer = try XCTUnwrap(line.outlet.buffer)
        line.play(0..<200)
        for _ in 0..<count { line.heard.read(buffer, Self.frames) }
        for number in 200..<(200 + count) {
            line.come(SoundMaker.loop[number % 100], number, at: UInt64(200 + count) * Self.step)
        }
        XCTAssertEqual(buffer.waiting, count * Self.frames)
        line.heard = Heard()
        XCTAssertTrue(line.heard.read(buffer, Self.frames))
        XCTAssertGreaterThan(Heard.loudest(line.heard.left[...]), 0.25)
        XCTAssertEqual(buffer.waiting, buffer.target - Self.frames)
        line.play((200 + count)..<(400 + count))
        XCTAssertEqual(buffer.dryCount, 1, "in the gap, and not again")
        assertTheTone(line.heard.left[Self.frames...])
    }

    /// Row 111 is decided by the rules, and the buffer has to hear of it.
    func testTheBufferGathersMoreAfterItRanDry() throws {
        let line = SoundLine()
        let buffer = try XCTUnwrap(line.outlet.buffer)
        line.play(0..<100)
        XCTAssertEqual(buffer.target, 1_920)
        while buffer.dryCount == 0 { line.heard.read(buffer, Self.frames) }
        line.play(100..<101)
        XCTAssertEqual(buffer.target, 2_880)
        // Another buffer begins as the first one did.
        let second = RemoteSoundBuffer()
        second.target = 7_200
        line.outlet.buffer = second
        line.play(101..<102)
        XCTAssertEqual(second.target, 1_920)
    }

    /// Ten minutes of a Mac whose clock is not this device's, with the real
    /// decoder and the real buffer.
    func testTenMinutesOfTwoClocks() {
        for error in [-100.0, 100] {
            let line = SoundLine()
            let buffer = line.outlet.buffer!
            var next = 0.0
            var most = 0
            var least = Int.max
            var click: Float = 0
            for number in 0..<60_000 {
                let time = UInt64(number) * Self.step
                while next < Double(time) {
                    var heard = Heard()
                    heard.read(buffer, 512)
                    click = max(click, Heard.click(heard.left[...]))
                    next += 512.0 / 48_000 * 1e9 * (1 - error / 1e6)
                }
                if number > 10 { (most, least) = (max(most, buffer.waiting), min(least, buffer.waiting)) }
                line.come(SoundMaker.loop[number % 100], number, at: time)
            }
            XCTAssertEqual(buffer.dryCount, 0, "\(error)")
            XCTAssertLessThan(most, 1_920 + 960 + 1_024, "\(error)")
            XCTAssertGreaterThan(least, 0, "\(error)")
            XCTAssertLessThan(click, Self.noClick, "\(error)")
            XCTAssertLessThan(line.counts.filled + line.counts.leftOut, 10, "\(error): \(line.counts)")
        }
    }

    /// 27: the numbers and the source of a new round have nothing to do with
    /// the old ones.
    func testANewRoundIsHeardAfterTheOldOne() {
        let log = WatchedSoundDecoder.Log()
        let line = SoundLine(make: log.maker)
        line.play(0..<200)
        line.play(40_000..<40_300, round: 2, source: 9)
        XCTAssertEqual(line.counts, SoundCounts(decoded: 500))
        XCTAssertEqual(log.made, 1)
        XCTAssertEqual(log.resets, 2, "at the beginning, and with the round")
        XCTAssertLessThan(Heard.click(line.heard.left[...]), Self.noClick)
        assertTheTone(line.heard.left[(220 * Self.frames)...])
    }

    // MARK: What cannot be decoded

    /// Without the new beginning behind each of them all three would click like
    /// a hole.
    func testBehindDamagedPacketsTheToneGoesOn() {
        let line = SoundLine()
        line.play(0..<200)
        for (number, content) in [[UInt8](repeating: 0xff, count: 40), [0], Array(SoundMaker.loop[2].prefix(60))].enumerated() {
            line.come(content, 200 + number, at: UInt64(200 + number) * Self.step)
            line.heard.read(line.outlet.buffer!, Self.frames)
        }
        line.play(203..<400)
        XCTAssertEqual(line.counts, SoundCounts(decoded: 397, refused: 3))
        XCTAssertEqual(line.failures, [])
        XCTAssertLessThan(Heard.click(line.heard.left[...]), Self.noClick)
        assertTheTone(line.heard.left[(220 * Self.frames)...])
    }

    /// Found among a million packets of random bytes: the decoder reads this
    /// one without an error and gives samples a million times as loud as sound
    /// can be. They would go through the app's mixer as they are.
    func testAPacketOfNonsenseIsNotLouderThanSoundCanBe() throws {
        let hex = "7ee2a7420c823013fd73fe12f78b4d755fa2311c84d1c8bcfa805e1c8906a4ec2f16266d5e248db111b16d642c563a1d8764fd"
            + "cdc6987260aa7e1c18cfa38318a0e0aa10704e12e54e3ba54e3ba54e8ff3a7f3a7f3a7f3a7f3a7f3a7f3a636363636363636363"
            + "635807c00"
        let nonsense = stride(from: 0, to: hex.count, by: 2).map { place -> UInt8 in
            let first = hex.index(hex.startIndex, offsetBy: place)
            return UInt8(hex[first...hex.index(after: first)], radix: 16)!
        }
        XCTAssertEqual(nonsense.count, 107)
        // The decoder still does it, or this test shows nothing.
        let decoder = try SoundConverter.make().get()
        var block = [Float](repeating: 0, count: 2 * Self.frames)
        let status = nonsense.withUnsafeBytes { packet in
            block.withUnsafeMutableBufferPointer { decoder.decode(packet, into: $0) }
        }
        XCTAssertEqual(status, noErr)
        XCTAssertGreaterThan(Heard.loudest(block[...]), 1_000_000)

        let line = SoundLine()
        line.come(nonsense, 0, at: 0)
        line.play(1..<200)
        XCTAssertEqual(line.counts, SoundCounts(decoded: 200))
        XCTAssertLessThanOrEqual(max(Heard.loudest(line.heard.left[...]), Heard.loudest(line.heard.right[...])), 1)
        assertTheTone(line.heard.left[(20 * Self.frames)...])
    }

    /// The same for whatever a decoder can give, and what is sound stays as it
    /// is.
    func testWhateverTheDecoderGivesStaysWithinFullScale() {
        final class Wild: SoundDecoder {
            static let samples: [Float] = [1, -1, 0.5, -0.25, 1.5, -2, 1e30, -1e30, .infinity, -.infinity, .nan, 0]
            func decode(_ packet: UnsafeRawBufferPointer, into samples: UnsafeMutableBufferPointer<Float>) -> OSStatus {
                for index in samples.indices { samples[index] = Self.samples[index % Self.samples.count] }
                return noErr
            }
            func reset() {}
        }
        let line = SoundLine(make: { .success(Wild()) })
        line.play(0..<20)
        let heard = zip(line.heard.left, line.heard.right).dropFirst(10 * Self.frames).prefix(6)
        XCTAssertEqual(heard.map(\.0).prefix(5), [1, 0.5, 1, 1, 1])
        XCTAssertEqual(heard.map(\.1).prefix(5), [-1, -0.25, -1, -1, -1])
        XCTAssertTrue((line.heard.left + line.heard.right).allSatisfy { (-1...1).contains($0) }, "a NaN is in no range")
    }

    /// What row 110 is there for: the Mac's sound is of a kind that this decoder
    /// cannot read (E44), and only short sounds are played, with a Mac's silence
    /// between them, which can always be read. A hundred packets refused are
    /// enough, in however many of them. With 480 samples in each the same sounds
    /// are heard.
    func testShortSoundsOfAnotherKindAreGivenUpToo() {
        let beep = SoundMaker.tone(440, frames: 24_000)
        let sound = (0..<20).flatMap { _ in beep + [Float](repeating: 0, count: 2 * 24_000) }
        for samples in [480, 512] {
            let packets = SoundMaker.packets(sound, samplesInEach: samples)
            XCTAssertTrue(packets.contains(ARDNumbers.MediaType.silence))
            let line = SoundLine()
            line.play(0..<packets.count, of: packets)
            if samples == 480 {
                XCTAssertEqual(line.counts.refused, 0)
                XCTAssertEqual(line.failures, [])
                XCTAssertGreaterThan(Heard.loudest(line.heard.left[...]), 0.25)
            } else {
                XCTAssertEqual(line.counts.refused, 100, "\(line.counts)")
                XCTAssertEqual(line.failures.count, 1)
            }
        }
    }

    /// Row 110. Nothing is decoded any more, the decoder goes, and it is said
    /// once.
    func testTheSoundIsGivenUpAfterASecondOfNothing() {
        let log = WatchedSoundDecoder.Log { $0.count > 4 ? -50 : nil }
        let line = SoundLine(make: log.maker)
        line.play(0..<100)
        XCTAssertEqual(line.failures, [.unreadable(-50)])
        XCTAssertEqual(line.counts.refused, 100)
        XCTAssertEqual(log.alive, 0)
        let given = log.given.count
        line.play(100..<300)
        XCTAssertEqual(log.given.count, given)
        XCTAssertEqual(line.failures.count, 1)
        XCTAssertEqual(log.made, 1)
        // Not even with another buffer.
        line.outlet.buffer = RemoteSoundBuffer()
        line.play(300..<310)
        XCTAssertEqual(log.made, 1)
    }

    func testWithoutADecoderTheSoundIsGivenUpAtOnce() {
        let log = WatchedSoundDecoder.Log()
        log.refuse(-11)
        let line = SoundLine(make: log.maker)
        line.play(0..<10)
        XCTAssertEqual(line.failures, [.noDecoder(-11)])
        XCTAssertEqual(line.counts, SoundCounts())
    }

    // MARK: On and off

    /// Off: no packet is kept or looked at, and there is no decoder.
    func testOffMakesNoDecoderAndKeepsNothing() {
        let log = WatchedSoundDecoder.Log()
        let line = SoundLine(nil, make: log.maker)
        line.play(0..<300)
        XCTAssertEqual(log.made, 0)
        XCTAssertEqual(line.counts, SoundCounts())
        // On, and nothing of before is heard.
        line.outlet.buffer = RemoteSoundBuffer()
        line.settle()
        XCTAssertEqual(log.made, 0, "not before there is something to decode")
        line.play(300..<400)
        XCTAssertEqual(log.made, 1)
        XCTAssertEqual(line.counts.decoded, 100)
    }

    /// The moment it is taken away the decoder goes, without another packet,
    /// and nobody writes to that buffer any more. And on again.
    func testOffAndOnAgainInTheMiddle() throws {
        let log = WatchedSoundDecoder.Log()
        let line = SoundLine(make: log.maker)
        let first = try XCTUnwrap(line.outlet.buffer)
        line.play(0..<100)
        XCTAssertEqual(log.alive, 1)
        line.outlet.buffer = nil
        line.settle()
        XCTAssertEqual(log.alive, 0)
        let waiting = first.waiting
        line.play(100..<200)
        XCTAssertEqual(first.waiting, waiting)
        XCTAssertEqual(line.counts.decoded, 100)
        // The same buffer: what waits in it is a second old by now.
        line.heard = Heard()
        line.outlet.buffer = first
        line.play(200..<400)
        XCTAssertEqual(log.made, 2)
        XCTAssertEqual(line.counts, SoundCounts(decoded: 300))
        XCTAssertLessThan(Heard.click(line.heard.left[...]), Self.noClick)
        assertTheTone(line.heard.left[(20 * Self.frames)...])
    }

    /// Another buffer in the place of one: the old one gets nothing more, and
    /// the new one begins with a beginning.
    func testAnotherBufferInItsPlace() throws {
        let line = SoundLine()
        let first = try XCTUnwrap(line.outlet.buffer)
        line.play(0..<100)
        let waiting = first.waiting
        let second = RemoteSoundBuffer()
        line.outlet.buffer = second
        line.heard = Heard()
        line.play(100..<300)
        XCTAssertEqual(first.waiting, waiting)
        XCTAssertGreaterThan(second.waiting, 0)
        assertTheTone(line.heard.left[(20 * Self.frames)...])
        // Setting the same one again changes nothing.
        line.outlet.buffer = second
        line.play(300..<400)
        assertTheTone(line.heard.left[(20 * Self.frames)...])
        XCTAssertEqual(line.counts, SoundCounts(decoded: 400))
    }

    /// `RemoteSoundBuffer` has one writer. Of two connections of one backend it
    /// is the one that came last, and the owner's change ends both.
    func testAClaimEndsWithTheNextOne() throws {
        let outlet = SoundOutlet()
        func waiting(_ claim: Int) -> Int? { outlet.use(claim) { $0.waiting } }
        XCTAssertNil(outlet.claim())
        outlet.buffer = RemoteSoundBuffer()
        let first = try XCTUnwrap(outlet.claim())
        XCTAssertNotNil(waiting(first))
        let second = try XCTUnwrap(outlet.claim())
        XCTAssertNil(waiting(first))
        XCTAssertNotNil(waiting(second))
        outlet.buffer = RemoteSoundBuffer()
        XCTAssertNil(waiting(second))
        let third = try XCTUnwrap(outlet.claim())
        outlet.buffer = nil
        XCTAssertNil(waiting(third))
        XCTAssertFalse(outlet.isOn)
    }

    /// The owner's thread sets and unsets while packets come on another.
    func testOnAndOffWhilePacketsCome() {
        let log = WatchedSoundDecoder.Log()
        let line = SoundLine(make: log.maker)
        let (outlet, track) = (line.outlet, line.track)
        let buffers = [RemoteSoundBuffer(), RemoteSoundBuffer()]
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) {
            for number in 0..<4_000 {
                track.take(SoundMaker.packet(SoundMaker.loop[number % 100], sequence: number), round: 1,
                           arrival: SoundRun.begin)
            }
        }
        DispatchQueue.global().async(group: group) {
            for turn in 0..<2_000 { outlet.buffer = turn % 3 == 2 ? nil : buffers[turn % 3] }
            outlet.buffer = nil
        }
        group.wait()
        line.settle()
        XCTAssertEqual(log.alive, 0)
        XCTAssertEqual(line.failures, [])
    }

    /// Row 108: the queue is held up, and what it finds then are the newest.
    func testNoMoreThanSoManyPacketsWait() {
        let line = SoundLine()
        line.track.queue.suspend()
        for number in 0..<500 {
            line.track.take(SoundMaker.packet(SoundMaker.loop[number % 100], sequence: number), round: 1,
                            arrival: SoundRun.begin)
        }
        line.track.queue.resume()
        line.settle()
        XCTAssertEqual(line.counts.decoded, 64)
        XCTAssertEqual(line.counts.leftOut, 436)
    }

    /// The end is the end, and the decoder goes with it.
    func testTheEndLetsGoOfTheDecoder() {
        let log = WatchedSoundDecoder.Log()
        let line = SoundLine(make: log.maker)
        line.play(0..<50)
        line.track.end()
        line.settle()
        XCTAssertEqual(log.alive, 0)
        line.play(50..<100)
        XCTAssertEqual(log.made, 1)
        XCTAssertEqual(line.counts.decoded, 50)
    }
}
