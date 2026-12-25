import Foundation
import Synchronization
import XCTest
import RemoteCore

/// The buffer between a backend's sound and the thread that plays it, met
/// from both sides with nothing but RemoteCore. Nothing here plays a sound:
/// the tests are the reader.
final class RemoteSoundBufferTests: XCTestCase {
    /// What the buffer's documentation says in milliseconds, in frames.
    private static let seam = 96
    private static let limit = 9_600
    private static let firstTarget = 1_920
    private static let room = 32_768
    /// A packet of a Mac's sound.
    private static let packet = 480

    // MARK: Helpers

    /// Reads as an audio thread does and keeps what it was given. The memory
    /// it hands over is full of nonsense, so a sample that `read` leaves out
    /// shows.
    private struct Listener {
        var left: [Float] = []
        var right: [Float] = []

        @discardableResult
        mutating func read(_ buffer: RemoteSoundBuffer, _ frames: Int) -> Bool {
            var newLeft = [Float](repeating: .nan, count: frames)
            var newRight = [Float](repeating: .nan, count: frames)
            let isHeard = newLeft.withUnsafeMutableBufferPointer { left in
                newRight.withUnsafeMutableBufferPointer { right in
                    buffer.read(left: left.baseAddress!, right: right.baseAddress!, frames: frames)
                }
            }
            left += newLeft
            right += newRight
            return isHeard
        }
    }

    /// Frames whose left sample is their number and whose right one is its
    /// negative. The first frame of a test is number 1: 0 is silence.
    private func numbered(_ numbers: Range<Int>) -> [Float] {
        numbers.flatMap { [Float($0), -Float($0)] }
    }

    private func write(_ samples: [Float], to buffer: RemoteSoundBuffer) {
        samples.withUnsafeBufferPointer { buffer.write($0) }
    }

    /// The samples from `first` on are the frames `numbers`, untouched.
    private func assertFrames(
        _ listener: Listener, from first: Int, are numbers: Range<Int>, _ what: String = "", line: UInt = #line
    ) {
        XCTAssertGreaterThanOrEqual(listener.left.count, first + numbers.count, what, line: line)
        guard listener.left.count >= first + numbers.count else { return }
        XCTAssertEqual(Array(listener.left[first..<first + numbers.count]), numbers.map { Float($0) }, what, line: line)
        XCTAssertEqual(Array(listener.right[first..<first + numbers.count]), numbers.map { -Float($0) }, what, line: line)
    }

    private func assertSilence(_ listener: Listener, from first: Int, _ what: String = "", line: UInt = #line) {
        XCTAssertTrue(listener.left[first...].allSatisfy { $0 == 0 }, what, line: line)
        XCTAssertTrue(listener.right[first...].allSatisfy { $0 == 0 }, what, line: line)
    }

    // MARK: Order and filling

    func testNothingIsHeardBeforeTheTargetIsFilled() {
        let buffer = RemoteSoundBuffer()
        XCTAssertEqual(RemoteSoundBuffer.sampleRate, 48_000)
        XCTAssertEqual(RemoteSoundBuffer.channelCount, 2)
        XCTAssertEqual(buffer.target, Self.firstTarget)
        var listener = Listener()
        XCTAssertFalse(listener.read(buffer, 512), "nothing was written")
        write(numbered(1..<Self.firstTarget), to: buffer)
        XCTAssertFalse(listener.read(buffer, 512), "one frame is missing")
        assertSilence(listener, from: 0)
        XCTAssertEqual(buffer.waiting, Self.firstTarget - 1, "none is taken while they gather")

        write(numbered(Self.firstTarget..<Self.firstTarget + 1), to: buffer)
        XCTAssertTrue(listener.read(buffer, 512))
        XCTAssertEqual(buffer.waiting, Self.firstTarget - 512)
        // The first 95 frames are faded in, each of them above the one
        // before and below what was written. The others are as written.
        for frame in 0..<Self.seam - 1 {
            XCTAssertGreaterThan(listener.left[1_024 + frame], frame == 0 ? 0 : listener.left[1_023 + frame])
            XCTAssertLessThan(listener.left[1_024 + frame], Float(frame + 1))
            XCTAssertEqual(listener.right[1_024 + frame], -listener.left[1_024 + frame])
        }
        assertFrames(listener, from: 1_024 + Self.seam - 1, are: Self.seam..<513)
        XCTAssertEqual(buffer.dryCount, 0, "the silence before the first sound does not count")
    }

    /// Two seconds of sound, which go round the memory three times, written
    /// and read in pieces that fit neither each other nor the memory.
    func testEveryFrameComesOnceAndInOrder() {
        let buffer = RemoteSoundBuffer()
        var listener = Listener()
        var next = 1
        var sizes = [480, 1, 479, 960, 333].makeIterator()
        var reads = [512, 1, 95, 441, 1_024, 7].makeIterator()
        while next <= 96_000, listener.left.count < 96_000 {
            while buffer.waiting < Self.firstTarget {
                guard let size = sizes.next() else {
                    sizes = [480, 1, 479, 960, 333].makeIterator()
                    continue
                }
                write(numbered(next..<next + size), to: buffer)
                next += size
            }
            guard let frames = reads.next() else {
                reads = [512, 1, 95, 441, 1_024, 7].makeIterator()
                continue
            }
            XCTAssertTrue(listener.read(buffer, frames))
        }
        assertFrames(listener, from: Self.seam - 1, are: Self.seam..<listener.left.count + 1)
        XCTAssertEqual(buffer.waiting, next - 1 - listener.left.count)
        XCTAssertEqual(buffer.dryCount, 0)
    }

    /// Nothing to write, nothing to read, and half a frame: none of them
    /// moves anything.
    func testEmptyCallsAndHalfAFrame() {
        let buffer = RemoteSoundBuffer()
        buffer.write(UnsafeBufferPointer(start: nil, count: 0))
        XCTAssertEqual(buffer.waiting, 0)
        write(numbered(1..<Self.firstTarget) + [Float(Self.firstTarget)], to: buffer)
        XCTAssertEqual(buffer.waiting, Self.firstTarget - 1, "a left sample without its right one is no frame")
        write(numbered(Self.firstTarget..<Self.firstTarget + 1), to: buffer)
        var listener = Listener()
        XCTAssertFalse(listener.read(buffer, 0))
        XCTAssertEqual(buffer.waiting, Self.firstTarget)
        listener.read(buffer, 1_000)
        assertFrames(listener, from: Self.seam - 1, are: Self.seam..<1_001)
    }

    // MARK: Running dry

    func testTheSoundFadesWhenItRunsDryAndGoesOnWhereItStopped() {
        // The last frame at the end of a call, in its middle, and with less
        // than a fade behind it.
        for (written, frames) in [(2_048, 512), (2_000, 512), (2_040, 512), (1_921, 32)] {
            let what = "\(written) frames, \(frames) a call"
            let buffer = RemoteSoundBuffer()
            var listener = Listener()
            write(numbered(1..<written + 1), to: buffer)
            while listener.left.count < written + Self.seam {
                XCTAssertTrue(listener.read(buffer, frames), what)
            }
            assertFrames(listener, from: Self.seam - 1, are: Self.seam..<written + 1, what)
            // The last frame is held and fades: 95 frames of it, each lower
            // than the one before, and then nothing.
            for frame in 0..<Self.seam - 1 {
                XCTAssertLessThan(listener.left[written + frame], listener.left[written + frame - 1], what)
                XCTAssertGreaterThan(listener.left[written + frame], 0, what)
                XCTAssertEqual(listener.right[written + frame], -listener.left[written + frame], what)
            }
            XCTAssertFalse(listener.read(buffer, frames), what)
            assertSilence(listener, from: written + Self.seam - 1, what)
            XCTAssertEqual(buffer.dryCount, 1, "once, however long it lasts: " + what)
            XCTAssertEqual(buffer.waiting, 0, what)

            // It gathers `target` again, and no frame is lost by it.
            let more = written + 1..<written + Self.firstTarget
            write(numbered(more), to: buffer)
            let silent = listener.left.count
            XCTAssertFalse(listener.read(buffer, frames), what)
            assertSilence(listener, from: silent, what)
            write(numbered(more.upperBound..<more.upperBound + Self.packet), to: buffer)
            let again = listener.left.count
            for _ in 0..<Self.packet / frames + 1 { XCTAssertTrue(listener.read(buffer, frames), what) }
            assertFrames(listener, from: again + Self.seam - 1, are: written + Self.seam..<written + Self.packet, what)
            XCTAssertEqual(buffer.dryCount, 1, what)
        }
    }

    /// What clicks is a step from one sample to the next. A tone is taken
    /// through every kind of seam, at many of its phases and with calls
    /// shorter and longer than a seam. The largest step is the tone's own
    /// and what the fade adds, 0.044; a hard cut would be up to 1.
    func testNoSeamHasAStep() {
        let loudness: Float = 0.5
        let turn = 2 * Float.pi * 440 / Float(RemoteSoundBuffer.sampleRate)
        // A fade changes by 1.5 / 96 in a frame at the most, between two
        // values that are twice the loudness apart at the most.
        let allowed = loudness * turn + 2 * loudness * 1.5 / Float(Self.seam) + 0.0001
        var largest: Float = 0
        for frames in [32, 128, 512, 1_024] {
            for phase in 0..<24 {
                let buffer = RemoteSoundBuffer()
                var listener = Listener()
                // A new piece begins anywhere in the tone.
                var angle = Float(phase) * 0.7
                func tone(_ count: Int) -> [Float] {
                    (0..<count).flatMap { _ -> [Float] in
                        angle = (angle + turn).truncatingRemainder(dividingBy: 2 * .pi)
                        return [loudness * sin(angle), loudness * cos(angle)]
                    }
                }
                // It begins, and runs dry somewhere in a call. The next piece
                // is there at once, so that with short calls the sound comes
                // back into a fade that is not over.
                write(tone(1_920 + phase * 37), to: buffer)
                while buffer.dryCount == 0, listener.left.count < 5_000 { listener.read(buffer, frames) }
                angle += 2
                write(tone(4_000), to: buffer)
                listener.read(buffer, frames)
                listener.read(buffer, frames)
                XCTAssertGreaterThan(buffer.waiting, 0)
                // More than may wait: the oldest go.
                write(tone(8_000), to: buffer)
                XCTAssertGreaterThan(buffer.waiting, Self.limit)
                listener.read(buffer, frames)
                XCTAssertEqual(buffer.waiting, Self.firstTarget - frames)
                // Cleared, with new sound behind it at once and, the second
                // time, later.
                buffer.clear()
                angle += 2
                write(tone(2_400), to: buffer)
                listener.read(buffer, frames)
                XCTAssertEqual(buffer.waiting, 2_400 - frames)
                buffer.clear()
                listener.read(buffer, frames)
                angle += 2
                write(tone(2_400), to: buffer)
                listener.read(buffer, frames)
                // Nobody reads until there is no room. What waited is gone,
                // and other sound is heard behind what was heard last.
                while buffer.waiting <= Self.room - Self.packet { write(tone(Self.packet), to: buffer) }
                write(tone(Self.packet), to: buffer)
                XCTAssertEqual(buffer.waiting, 0)
                listener.read(buffer, frames)
                angle += Float(phase)
                write(tone(4_400), to: buffer)
                for _ in 0..<3_000 / frames { listener.read(buffer, frames) }
                XCTAssertEqual(buffer.dryCount, 1)

                XCTAssertTrue(listener.left.allSatisfy(\.isFinite), "\(frames) \(phase)")
                for samples in [listener.left, listener.right] {
                    for (one, next) in zip(samples, samples.dropFirst()) { largest = max(largest, abs(next - one)) }
                }
                XCTAssertGreaterThan(listener.left.max() ?? 0, 0.49, "the tone is there")
            }
        }
        XCTAssertLessThan(largest, allowed)
    }

    // MARK: Too much

    func testMoreThanTheLimitLetsTheOldestGo() {
        let buffer = RemoteSoundBuffer()
        var listener = Listener()
        write(numbered(1..<Self.limit + 1), to: buffer)
        listener.read(buffer, 100)
        assertFrames(listener, from: Self.seam - 1, are: Self.seam..<101, "200 ms are allowed")
        write(numbered(Self.limit + 1..<Self.limit + 102), to: buffer)
        XCTAssertEqual(buffer.waiting, Self.limit + 1)
        listener.read(buffer, 300)
        XCTAssertEqual(buffer.waiting, Self.firstTarget - 300)
        let start = Self.limit + 102 - Self.firstTarget
        assertFrames(listener, from: 100 + Self.seam - 1, are: start + Self.seam - 1..<start + 300, "the newest go on")
        XCTAssertEqual(buffer.dryCount, 0, "that is not running dry")
    }

    /// A network that held everything back for most of a second brings it in
    /// one go, before the reader's next call. The reader was there all the time
    /// and heard silence, so it goes on with the newest frames at once.
    func testTheNewestOfABurstAreHeard() {
        let buffer = RemoteSoundBuffer()
        var listener = Listener()
        write(numbered(1..<Self.firstTarget + 1), to: buffer)
        while buffer.dryCount == 0 { listener.read(buffer, 512) }
        listener.read(buffer, 512)
        var next = Self.firstTarget + 1
        for _ in 0..<64 {
            write(numbered(next..<next + Self.packet), to: buffer)
            next += Self.packet
        }
        XCTAssertEqual(buffer.waiting, 64 * Self.packet)
        let again = listener.left.count
        XCTAssertTrue(listener.read(buffer, 512))
        let start = next - Self.firstTarget
        assertFrames(listener, from: again + Self.seam - 1, are: start + Self.seam - 1..<start + 512)
        XCTAssertEqual(buffer.waiting, Self.firstTarget - 512)
    }

    /// A second goes by without the reader. The buffer has room for two thirds
    /// of it, so what it kept would be from the beginning of the absence.
    /// Nothing of it is heard: neither what waited nor what came too late.
    func testNothingFromALongAbsenceIsHeard() {
        let buffer = RemoteSoundBuffer()
        var listener = Listener()
        write(numbered(1..<Self.firstTarget + 1), to: buffer)
        listener.read(buffer, 512)
        assertFrames(listener, from: Self.seam - 1, are: Self.seam..<513)

        var next = Self.firstTarget + 1
        func writePacket() {
            write(numbered(next..<next + Self.packet), to: buffer)
            next += Self.packet
        }
        while buffer.waiting <= Self.room - Self.packet { writePacket() }
        XCTAssertGreaterThan(buffer.waiting, Self.limit)
        for _ in 0..<70 {
            writePacket()
            XCTAssertEqual(buffer.waiting, 0, "it is cleared, and there is no room before the reader comes")
        }

        XCTAssertTrue(listener.read(buffer, 512), "what was heard last fades out")
        XCTAssertLessThan(listener.left[512], 512, "without another frame")
        assertSilence(listener, from: 512 + Self.seam - 1)
        let start = next
        while buffer.waiting < Self.firstTarget {
            XCTAssertFalse(listener.read(buffer, 32), "it gathers `target` again")
            writePacket()
        }
        let again = listener.left.count
        XCTAssertTrue(listener.read(buffer, 512))
        assertFrames(listener, from: again + Self.seam - 1, are: start + Self.seam - 1..<start + 512)
        XCTAssertEqual(buffer.dryCount, 0, "that is not running dry")
    }

    // MARK: Clearing

    func testClearLetsEverythingGoThatWaits() {
        let buffer = RemoteSoundBuffer()
        var listener = Listener()
        write(numbered(1..<3_001), to: buffer)
        listener.read(buffer, 1_000)
        buffer.clear()
        XCTAssertEqual(buffer.waiting, 0)
        XCTAssertTrue(listener.read(buffer, 200), "what was heard last fades out")
        assertFrames(listener, from: Self.seam - 1, are: Self.seam..<1_001)
        XCTAssertGreaterThan(listener.left[1_000], 999, "without a step")
        XCTAssertLessThan(listener.left[1_000], 1_000, "and without another frame")
        assertSilence(listener, from: 1_000 + Self.seam - 1)
        XCTAssertFalse(listener.read(buffer, 200))
        XCTAssertEqual(buffer.dryCount, 0, "that was asked for")

        write(numbered(3_001..<3_001 + Self.firstTarget - 1), to: buffer)
        XCTAssertFalse(listener.read(buffer, 200), "it gathers `target` again")
        write(numbered(3_000 + Self.firstTarget..<3_001 + Self.firstTarget), to: buffer)
        let again = listener.left.count
        XCTAssertTrue(listener.read(buffer, 200))
        assertFrames(listener, from: again + Self.seam - 1, are: 3_000 + Self.seam..<3_201)
    }

    /// The reader had read everything when the buffer was cleared, so no
    /// number tells it that something was let go. What comes is another
    /// sound all the same.
    func testClearWhenEverythingWasRead() {
        let buffer = RemoteSoundBuffer()
        var listener = Listener()
        write(numbered(1..<2_001), to: buffer)
        listener.read(buffer, 2_000)
        XCTAssertEqual(buffer.waiting, 0)
        buffer.clear()
        write(numbered(500_000..<500_100), to: buffer)
        listener.read(buffer, 200)
        assertSilence(listener, from: 2_000 + Self.seam - 1, "100 frames are not enough to begin with")
        XCTAssertEqual(buffer.waiting, 100)
        XCTAssertEqual(buffer.dryCount, 0)
        write(numbered(500_100..<502_000), to: buffer)
        listener.read(buffer, 200)
        assertFrames(listener, from: 2_200 + Self.seam - 1, are: 499_999 + Self.seam..<500_200)
    }

    /// Without a reader nothing is moved, and one that comes later finds
    /// nothing from before.
    func testClearWithoutAReader() {
        let buffer = RemoteSoundBuffer()
        for packet in 0..<100 {
            write(numbered(packet * Self.packet + 1..<(packet + 1) * Self.packet + 1), to: buffer)
        }
        buffer.clear()
        XCTAssertEqual(buffer.waiting, 0)
        write(numbered(500_000..<500_000 + Self.packet), to: buffer)
        XCTAssertEqual(buffer.waiting, 0, "the old frames keep their places until a reader comes")
        var listener = Listener()
        XCTAssertFalse(listener.read(buffer, 512))
        assertSilence(listener, from: 0)
        write(numbered(600_000..<600_000 + Self.firstTarget), to: buffer)
        XCTAssertEqual(buffer.waiting, Self.firstTarget)
        XCTAssertTrue(listener.read(buffer, 512))
        // Nothing of the old sound is in the fade either: it is the one of a
        // buffer that never had another.
        let fresh = RemoteSoundBuffer()
        var other = Listener()
        write(numbered(600_000..<600_000 + Self.firstTarget), to: fresh)
        other.read(fresh, 512)
        XCTAssertEqual(Array(listener.left[512...]), other.left)
        XCTAssertEqual(Array(listener.right[512...]), other.right)
        assertFrames(other, from: Self.seam - 1, are: 599_999 + Self.seam..<600_512)
    }

    /// Cleared while nobody reads, a buffer gets full with less than 200 ms
    /// of new sound in it, because the old frames keep their places. That is
    /// as old as the rest when the reader comes.
    func testAFullBufferClearsWhatWaitsEvenBelowTheLimit() {
        let buffer = RemoteSoundBuffer()
        write(numbered(1..<26_385), to: buffer)
        buffer.clear()
        var next = 30_001
        for _ in 0..<13 {
            write(numbered(next..<next + Self.packet), to: buffer)
            next += Self.packet
        }
        XCTAssertEqual(buffer.waiting, 6_240)
        write(numbered(next..<next + Self.packet), to: buffer)
        XCTAssertEqual(buffer.waiting, 0, "there is no room for this one")

        var listener = Listener()
        XCTAssertFalse(listener.read(buffer, 512))
        assertSilence(listener, from: 0)
        // Once is enough: with room again it plays on, however much comes.
        write(numbered(next..<next + 4_800), to: buffer)
        listener.read(buffer, 512)
        write(numbered(next + 4_800..<next + 9_600), to: buffer)
        listener.read(buffer, 512)
        assertFrames(listener, from: 512 + Self.seam - 1, are: next + Self.seam - 1..<next + 1_024)
        XCTAssertEqual(buffer.waiting, 9_600 - 1_024)
        XCTAssertEqual(buffer.dryCount, 0)
    }

    // MARK: The target

    func testTheTargetIsKeptWithinItsBounds() {
        let buffer = RemoteSoundBuffer()
        let targets: [(asked: Int, given: Int)] = [
            (.min, 480), (0, 480), (479, 480), (480, 480), (2_880, 2_880), (7_200, 7_200), (7_201, 7_200), (.max, 7_200),
        ]
        for (asked, given) in targets {
            buffer.target = asked
            XCTAssertEqual(buffer.target, given)
        }
        // The highest one still works: it fills, and so it does behind a
        // jump.
        var listener = Listener()
        write(numbered(1..<7_200), to: buffer)
        XCTAssertFalse(listener.read(buffer, 512))
        write(numbered(7_200..<9_602), to: buffer)
        XCTAssertTrue(listener.read(buffer, 512))
        XCTAssertEqual(buffer.waiting, 7_200 - 512)
        assertFrames(listener, from: 512 + Self.seam - 1, are: 2_401 + Self.seam..<2_914)
    }

    /// A target set while the sound plays holds from the next time it
    /// gathers.
    func testANewTargetCountsWhenItGathersNext() {
        let buffer = RemoteSoundBuffer()
        var listener = Listener()
        write(numbered(1..<Self.firstTarget + 1), to: buffer)
        XCTAssertTrue(listener.read(buffer, 512))
        buffer.target = 2_880
        XCTAssertTrue(listener.read(buffer, 512), "it plays on")
        listener.read(buffer, 1_024)
        XCTAssertEqual(buffer.dryCount, 1)
        write(numbered(1..<2_880), to: buffer)
        XCTAssertFalse(listener.read(buffer, 512))
        write(numbered(2_880..<2_881), to: buffer)
        XCTAssertTrue(listener.read(buffer, 512))
    }

    // MARK: Two threads

    /// Every frame of the two-thread tests carries its number, below 2^24,
    /// stirred so that neighbours have nothing in common and split into two
    /// whole numbers below 4,096, one a channel. A `Float` has 12 bits left
    /// for what is behind the point, so a frame that a seam has mixed is
    /// whole in both channels once in 16 million times, and a frame with its
    /// halves from two frames gives a number out of line.
    private enum Code {
        /// Odd, so that it can be undone; `inverse` does.
        private static let factor: UInt32 = 0x9e37b1
        private static let inverse: UInt32 = {
            var found: UInt32 = 1
            for _ in 0..<5 { found = found &* (2 &- factor &* found) }
            return found
        }()
        private static let mask: UInt32 = 0xff_ffff

        static func samples(_ number: Int) -> (left: Float, right: Float) {
            var bits = (UInt32(number) &* factor) & mask
            bits ^= bits >> 12
            bits = (bits &* factor) & mask
            return (Float(bits >> 12), Float(bits & 0xfff))
        }

        /// Nil for a frame that a seam has mixed.
        static func number(_ left: Float, _ right: Float) -> Int? {
            guard let high = UInt32(exactly: left), let low = UInt32(exactly: right), high < 4_096, low < 4_096 else {
                return nil
            }
            var bits = ((high << 12 | low) &* inverse) & mask
            bits ^= bits >> 12
            return Int((bits &* inverse) & mask)
        }
    }

    func testTheCodeOfTheFramesCanBeReadBack() {
        for number in Array(0..<20_000) + Array(0xff_f000...0xff_ffff) {
            let samples = Code.samples(number)
            guard Code.number(samples.left, samples.right) == number else { return XCTFail("\(number)") }
        }
        XCTAssertNil(Code.number(0.5, 1))
    }

    /// Looks at everything the reader is given, frame by frame.
    private struct Judge {
        private(set) var faults: [String] = []
        /// Frames as they were written.
        private(set) var whole = 0
        /// How often the sound began or went on behind a seam.
        private(set) var seams = 0
        /// Frames that were passed over at a seam.
        private(set) var skipped = 0
        /// The last whole frame.
        private(set) var last = 0
        private var isInSeam = true
        /// A whole frame inside a seam: its end, if the next one follows it.
        private var candidate: Int?

        /// `oldest` is a number below which nothing may be heard any more.
        mutating func hear(_ left: Float, _ right: Float, oldest: Int) {
            let number = Code.number(left, right)
            if !isInSeam {
                if number == last + 1 {
                    last += 1
                    whole += 1
                    if last < oldest { fault("\(last) was cleared, everything before \(oldest) was") }
                    return
                }
                if let number { fault("\(number) behind \(last), with nothing between them") }
                isInSeam = true
                candidate = nil
                return
            }
            if let number, let candidate, number == candidate + 1 {
                // 95 frames of the new piece were mixed into the seam before
                // the first whole one.
                let passed = candidate - last - RemoteSoundBufferTests.seam
                if passed < 0 { fault("\(candidate) behind \(last), after a seam") }
                if candidate < oldest { fault("\(candidate) was cleared, everything before \(oldest) was") }
                skipped += passed
                seams += 1
                last = number
                whole += 2
                isInSeam = false
            }
            candidate = number
        }

        private mutating func fault(_ what: String) {
            if faults.count < 5 { faults.append(what) }
        }
    }

    /// What the two threads of a test share beside the buffer.
    private final class Hall: Sendable {
        let isOver = Atomic<Bool>(false)
        /// Set once `clear()` has returned: the first number behind it.
        let oldest = Atomic<Int>(0)
        let blocks = Atomic<Int>(0)
        let clears = Atomic<Int>(0)
        /// How often the reader came back from an absence.
        let returns = Atomic<Int>(0)
        /// The reader stays away on purpose.
        let isAway = Atomic<Bool>(false)
        /// The block that was written last when the reader began its last call.
        /// The writer goes on for 100 more at most. A full buffer lets go of
        /// what waits and says so, and while the system lets the reader wait
        /// the writer would run through all its numbers.
        let seen = Atomic<Int>(0)
        let judge = Mutex(Judge())
        let deadline = Date(timeIntervalSinceNow: 60)

        /// Lets the other thread go on until `isTrue`, for so many seconds at
        /// most.
        func wait(atMost seconds: TimeInterval = 60, until isTrue: () -> Bool) {
            let end = min(deadline, Date(timeIntervalSinceNow: seconds))
            while !isTrue(), !isOver.load(ordering: .relaxed), Date() < end { sched_yield() }
        }
    }

    /// One thread writes and one reads until the reader has heard the frame
    /// `last` or a minute is over, and the judge's word on all of it.
    private func play(
        to last: Int, buffer: RemoteSoundBuffer, hall: Hall,
        writing: @escaping @Sendable (_ block: Int, _ size: Int) -> Int,
        reading: @escaping @Sendable (_ sounding: Int) -> Void
    ) -> Judge {
        let done = expectation(description: "both threads are done")
        done.expectedFulfillmentCount = 2
        Thread.detachNewThread {
            var number = 1
            var block = 0
            var samples = [Float](repeating: 0, count: 2 * 1_500)
            while !hall.isOver.load(ordering: .relaxed) {
                block += 1
                let size = 1 + block &* 7_919 % 1_500
                hall.wait { block <= hall.seen.load(ordering: .relaxed) + 100 }
                // The caller waits here if it wants to, and says how many
                // numbers to pass over.
                number += writing(block, size)
                guard number + size < 0xff_ffff else { break }
                for frame in 0..<size {
                    (samples[2 * frame], samples[2 * frame + 1]) = Code.samples(number + frame)
                }
                samples.withUnsafeBufferPointer { buffer.write(UnsafeBufferPointer(rebasing: $0[..<(2 * size)])) }
                number += size
                hall.blocks.store(block, ordering: .relaxed)
            }
            done.fulfill()
        }
        Thread.detachNewThread {
            var judge = Judge()
            var call = 0
            // The calls that gave sound. A writer that the system lets wait
            // leaves any number of others.
            var sounding = 0
            var left = [Float](repeating: 0, count: 1_024)
            var right = left
            while judge.last < last, judge.faults.isEmpty, Date() < hall.deadline {
                call += 1
                let frames = 1 + call &* 4_801 % 1_024
                // Before the call: what is cleared while it runs may still
                // be heard in it.
                let oldest = hall.oldest.load(ordering: .acquiring)
                hall.seen.store(hall.blocks.load(ordering: .relaxed), ordering: .relaxed)
                let isSound = left.withUnsafeMutableBufferPointer { left in
                    right.withUnsafeMutableBufferPointer { right in
                        buffer.read(left: left.baseAddress!, right: right.baseAddress!, frames: frames)
                    }
                }
                for frame in 0..<frames { judge.hear(left[frame], right[frame], oldest: oldest) }
                guard isSound else { continue }
                sounding += 1
                reading(sounding)
            }
            hall.judge.withLock { $0 = judge }
            hall.isOver.store(true, ordering: .relaxed)
            done.fulfill()
        }
        wait(for: [done], timeout: 90)
        return hall.judge.withLock { $0 }
    }

    /// The writer looks how much waits, so nothing has to be let go: every
    /// frame is heard once, in its place, or is one of the 95 of a seam.
    func testTwoThreadsLoseNoFrame() {
        let buffer = RemoteSoundBuffer()
        buffer.target = 480
        let hall = Hall()
        let last = 3_000_000
        let judge = play(to: last, buffer: buffer, hall: hall) { block, size in
            // Now and then nothing comes until it is dry. With less than
            // `target` it may be gathering, and would never be.
            let before = buffer.dryCount
            if block % 100 == 0, buffer.waiting >= buffer.target {
                hall.wait(atMost: 0.1) { buffer.dryCount > before }
            }
            hall.wait { buffer.waiting + size <= Self.limit }
            return 0
        } reading: { _ in }
        XCTAssertEqual(judge.faults, [])
        XCTAssertGreaterThanOrEqual(judge.last, last, "the time was over")
        XCTAssertEqual(judge.skipped, 0)
        XCTAssertGreaterThan(judge.seams, 10)
        XCTAssertEqual(judge.whole + judge.seams * (Self.seam - 1), judge.last, "each frame is heard or in a seam")
        // The first seam is the beginning, and the last time it ran dry may
        // have nothing behind it.
        XCTAssertTrue((0...1).contains(buffer.dryCount - (judge.seams - 1)), "each seam is a time it ran dry")
    }

    /// The reader stays away again and again, and the writer writes whether
    /// there is room or not and clears the buffer now and then. Frames are
    /// passed over, but none is torn, heard twice, out of order or heard
    /// after it was cleared, and no two that do not belong together are
    /// heard without a seam.
    func testTwoThreadsThatDoNotWaitForEachOther() {
        let buffer = RemoteSoundBuffer()
        buffer.target = 480
        let hall = Hall()
        let number = Atomic<Int>(1)
        let last = 12_000_000
        let judge = play(to: last, buffer: buffer, hall: hall) { block, size in
            var passed = 0
            if block % 97 == 0 {
                // Another stream: its numbers do not follow.
                passed = 1_000
                buffer.clear()
                hall.oldest.store(number.load(ordering: .relaxed) + passed, ordering: .releasing)
                hall.clears.add(1, ordering: .relaxed)
            } else if block % 200 > 50 {
                hall.wait { hall.isAway.load(ordering: .relaxed) || buffer.waiting + size <= Self.limit }
            }
            number.add(passed + size, ordering: .relaxed)
            return passed
        } reading: { call in
            guard call % 40 == 0 else { return }
            // 80 blocks are twice what there is room for. The writer is still
            // at it when the reader comes back.
            let then = hall.blocks.load(ordering: .relaxed)
            hall.isAway.store(true, ordering: .relaxed)
            hall.wait { hall.blocks.load(ordering: .relaxed) > then + 80 }
            hall.isAway.store(false, ordering: .relaxed)
            hall.returns.add(1, ordering: .relaxed)
        }
        XCTAssertEqual(judge.faults, [])
        XCTAssertGreaterThanOrEqual(judge.last, last, "the time was over")
        XCTAssertGreaterThan(hall.returns.load(ordering: .relaxed), 10, "the reader was never away")
        XCTAssertGreaterThan(hall.clears.load(ordering: .relaxed), 10)
        XCTAssertGreaterThan(judge.skipped, 0)
        XCTAssertGreaterThan(judge.whole, last / 20, "hardly anything was heard as written")
    }

    /// Two threads that read and write and do nothing else, for the thread
    /// sanitizer. It forgets what a thread did some thousand steps ago, and
    /// in the tests above the reader takes many between reading a place and
    /// the writer's coming back to it. Here it reads little and then stands
    /// still while the writer goes on. That the reader hands its places back
    /// in the right order is seen here alone:
    /// swift test --sanitize=thread
    func testTwoThreadsForTheSanitizer() {
        let buffer = RemoteSoundBuffer()
        let isOver = Atomic<Bool>(false)
        let blocks = Atomic<Int>(0)
        let heard = Atomic<Int>(0)
        let done = expectation(description: "both threads are done")
        done.expectedFulfillmentCount = 2
        Thread.detachNewThread {
            let block = [Float](repeating: 0.5, count: 2 * 960)
            let deadline = Date(timeIntervalSinceNow: 60)
            var number = 0
            // On a busy machine the reader may get little done in the time of
            // so many blocks.
            while number < 40_000 || heard.load(ordering: .relaxed) <= 100 && Date() < deadline {
                number += 1
                block.withUnsafeBufferPointer { buffer.write($0) }
                // Relaxed, or it would be this that puts the two in order.
                blocks.store(number, ordering: .relaxed)
            }
            isOver.store(true, ordering: .relaxed)
            done.fulfill()
        }
        Thread.detachNewThread {
            let frames = Self.firstTarget
            var left = [Float](repeating: 0, count: frames)
            var right = left
            left.withUnsafeMutableBufferPointer { left in
                right.withUnsafeMutableBufferPointer { right in
                    while !isOver.load(ordering: .relaxed) {
                        if buffer.read(left: left.baseAddress!, right: right.baseAddress!, frames: frames) {
                            heard.add(1, ordering: .relaxed)
                        }
                        // More than may wait, so it goes on with the newest,
                        // and less than there is room for.
                        let then = blocks.load(ordering: .relaxed)
                        while blocks.load(ordering: .relaxed) < then + 20, !isOver.load(ordering: .relaxed) {}
                    }
                }
            }
            XCTAssertGreaterThan(heard.load(ordering: .relaxed), 100)
            XCTAssertTrue((left + right).allSatisfy { (0...0.5).contains($0) })
            done.fulfill()
        }
        wait(for: [done], timeout: 90)
    }

    // MARK: The audio thread

    #if os(macOS)
    /// A reader of the buffer's kind: this must build.
    private let allowed = """
        import Synchronization
        public final class Probe: @unchecked Sendable {
            private let written = Atomic<Int>(0)
            private let memory = UnsafeMutablePointer<Float>.allocate(capacity: 64)
            public init() {}
            @_noLocks
            public func read(into destination: UnsafeMutablePointer<Float>, frames: Int) {
                let there = min(frames, written.load(ordering: .acquiring))
                var frame = 0
                while frame < there {
                    destination[frame] = memory[frame & 63]
                    frame += 1
                }
                written.store(0, ordering: .releasing)
            }
        }
        """

    /// Bodies that must not build under the annotation, and what is wrong
    /// with each: an array, a lock, and a value that is made behind a lock
    /// when it is first needed.
    private let refused = [
        ("array", """
            @_noLocks
            public func read(into destination: UnsafeMutablePointer<Float>, frames: Int) {
                let silence = [Float](repeating: 0, count: frames)
                destination[0] = silence[frames - 1]
            }
            """),
        ("lock", """
            import Synchronization
            public final class Probe: Sendable {
                private let last = Mutex<Float>(0)
                public init() {}
                @_noLocks
                public func read(into destination: UnsafeMutablePointer<Float>) { destination[0] = last.withLock { $0 } }
            }
            """),
        ("lazy", """
            import Foundation
            let start = ProcessInfo.processInfo.systemUptime
            @_noLocks
            public func read(into destination: UnsafeMutablePointer<Double>) { destination[0] = start }
            """),
    ]

    /// Compiles one file to an object file, as a debug build does: the
    /// refusal comes after type-checking.
    private func compile(_ source: String, named name: String, in folder: URL) throws -> (status: Int32, output: String) {
        let file = folder.appendingPathComponent(name + ".swift")
        try source.write(to: file, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["swiftc", "-Onone", "-parse-as-library", "-module-name", "Probe", "-emit-object",
                             "-o", folder.appendingPathComponent(name + ".o").path, file.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let printed = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: printed, as: UTF8.self))
    }
    #endif

    /// `read` carries an annotation under which a body that can take a lock,
    /// allocate or call something unknown does not build, so the package
    /// that has built is the proof. This shows that the compiler in use
    /// enforces it, as `NoAllocationTests` does for the decoders.
    func testTheCompilerRefusesAReaderThatCouldWait() throws {
        #if os(macOS)
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/xcrun") else {
            throw XCTSkip("no compiler can be run here")
        }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("remotecore-annotation-" + ProcessInfo.processInfo.globallyUniqueString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // If this fails, the refusals below would prove nothing.
        let good = try compile(allowed, named: "allowed", in: folder)
        XCTAssertEqual(good.status, 0, "the compiler refused a plain reader:\n\(good.output)")
        guard good.status == 0 else { return }
        for (name, source) in refused {
            let bad = try compile(source, named: name, in: folder)
            XCTAssertNotEqual(bad.status, 0, "the compiler accepted an annotated reader with: \(name)")
            XCTAssertTrue(["lock", "alloc", "performance"].contains { bad.output.contains($0) },
                          "\(name) was refused for another reason:\n\(bad.output)")
        }
        #else
        throw XCTSkip("no compiler can be run on this system; the macOS run of this test is the one that counts")
        #endif
    }
}
