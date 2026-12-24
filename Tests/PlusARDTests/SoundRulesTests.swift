import Foundation
import XCTest
@testable import PlusARD

/// What is decided about the sound (docs/protocol/ard.md 28.5), without a
/// decoder, a buffer or a clock: minutes of it in a moment.
final class SoundRulesTests: XCTestCase {
    private typealias Done = SoundRun.Done
    private static let ms = SoundMaker.ms
    private static let step = SoundMaker.step
    private static let minute = 60_000 * ms

    /// A run that has played `count` packets, from number 0, and its steps
    /// forgotten.
    private func playing(_ count: Int = 100, limits: ARDLimits = .standard) -> SoundRun {
        var run = SoundRun(limits: limits)
        run.play(0..<count, from: 0)
        XCTAssertEqual(run.buffer.dryCount, 0)
        XCTAssertTrue(run.buffer.isPlaying)
        run.done = []
        return run
    }

    private func decoded(_ numbers: Range<Int>) -> [Done] { numbers.map { .decode($0) } }

    // MARK: In order

    func testEveryPacketIsDecodedOnceAndInOrder() {
        var run = SoundRun()
        run.play(65_000..<66_000, from: 0)
        XCTAssertEqual(run.done, [.gather(1_920), .startAnew] + (65_000..<66_000).map { .decode($0 % 65_536) },
                       "the buffer may hold somebody else's sound, and that goes first")
        XCTAssertEqual(run.rules.counts, SoundCounts(decoded: 1_000))
        XCTAssertEqual(run.buffer.dryCount, 0)
        XCTAssertEqual(run.mostKept, 0)
    }

    /// With enough in the buffer a packet that was overtaken gets its place.
    func testALatePacketIsWaitedFor() {
        var run = playing()
        for _ in 0..<4 { run.buffer.write() }
        run.come(101, at: 1_000 * Self.ms)
        run.come(102, at: 1_010 * Self.ms)
        XCTAssertEqual(run.done, [])
        run.come(100, at: 1_019 * Self.ms)
        XCTAssertEqual(run.done, decoded(100..<103))
        XCTAssertEqual(run.rules.counts.filled, 0)
    }

    /// Row 107: 20 milliseconds, and then it is lost. When it comes after all
    /// nobody wants it.
    func testAfterTwentyMillisecondsItIsLost() {
        var run = playing()
        for _ in 0..<4 { run.buffer.write() }
        run.come(101, at: 1_000 * Self.ms)
        run.come(102, at: 1_019 * Self.ms)
        XCTAssertEqual(run.done, [])
        run.come(103, at: 1_020 * Self.ms)
        XCTAssertEqual(run.done, [.conceal] + decoded(101..<104))
        run.come(100, at: 1_021 * Self.ms)
        XCTAssertEqual(run.done.count, 4)
        XCTAssertEqual(run.rules.counts.leftOut, 1)
    }

    /// ... and no longer than the buffer lasts: with less than 20 milliseconds
    /// in it, it would run dry while a packet is waited for.
    func testNothingIsWaitedForWhenTheBufferIsNearlyEmpty() {
        for (waiting, isWaitedFor) in [(960, true), (959, false)] {
            var run = playing()
            run.buffer.clear()
            run.buffer.write()
            run.buffer.write()
            XCTAssertEqual(run.level.waiting, 960)
            if waiting < 960 {
                run.buffer.target = 480
                _ = run.buffer.read(1)
            }
            run.come(101, at: 1_000 * Self.ms)
            XCTAssertEqual(run.done, isWaitedFor ? [] : [.conceal, .decode(101)])
        }
    }

    // MARK: Lost

    /// Row 109, for so many lost in a row: the first two are made up by the
    /// decoder, the others are silence. Beyond 200 milliseconds everything
    /// begins anew.
    func testLostPacketsAreFilled() {
        for count in [1, 2, 3, 20, 21, 2_000] {
            var run = playing()
            for _ in 0..<4 { run.buffer.write() }
            // The packet behind the hole, and one that ends the wait.
            run.come(100 + count, at: 1_000 * Self.ms)
            run.come(101 + count, at: 1_020 * Self.ms)
            let filled = [Done](repeating: .conceal, count: min(count, 2))
                + [Done](repeating: .silence, count: max(count - 2, 0))
            XCTAssertEqual(run.done, (count <= 20 ? filled : [.startAnew]) + decoded((100 + count)..<(102 + count)),
                           "\(count)")
            XCTAssertEqual(run.rules.counts.filled, count <= 20 ? count : 0)
        }
    }

    /// Two holes with one packet between them are two holes.
    func testAPacketThatIsReadEndsTheRow() {
        var run = playing()
        for _ in 0..<4 { run.buffer.write() }
        for number in [102, 105, 108] { run.come(number, at: UInt64(number) * Self.step) }
        run.come(109, at: 1_110 * Self.ms)
        XCTAssertEqual(run.done, [.conceal, .conceal, .decode(102), .conceal, .conceal, .decode(105), .conceal, .conceal,
                                  .decode(108), .decode(109)])
    }

    /// For what is lost while the buffer is dry silence has been heard
    /// already. To fill it now would make everything behind it late.
    func testNothingIsFilledWhenTheBufferIsDry() {
        var run = playing()
        while run.buffer.waiting > 0 { _ = run.buffer.read(512) }
        _ = run.buffer.read(512)
        run.come(112, at: 1_120 * Self.ms)
        XCTAssertEqual(run.done, [.gather(2_880), .decode(112)])
        XCTAssertEqual(run.rules.counts.filled, 0)
    }

    /// A decoder that makes nothing of an empty packet gets silence in its
    /// place, and is not asked a second time.
    func testADecoderThatMakesNothingUpIsGivenSilence() {
        var run = playing()
        run.conceals = false
        for _ in 0..<4 { run.buffer.write() }
        run.come(101, at: 1_010 * Self.ms)
        run.come(102, at: 1_030 * Self.ms)
        XCTAssertEqual(run.done, [.conceal, .silence, .decode(101), .decode(102)])
        run.done = []
        for _ in 0..<4 { run.buffer.write() }
        run.come(105, at: 1_050 * Self.ms)
        run.come(106, at: 1_070 * Self.ms)
        XCTAssertEqual(run.done, [.silence, .silence, .decode(105), .decode(106)])
        XCTAssertEqual(run.rules.counts.filled, 3)
    }

    // MARK: Refused

    /// A packet that the decoder does not read has made it forget what it had
    /// (28.2). What follows is a beginning, and nothing is made up for what is
    /// lost before it.
    func testBehindARefusedPacketEverythingBeginsAnew() {
        var run = playing()
        run.refuses = { (100..<103).contains($0) }
        run.play(100..<103, from: 1_000 * Self.ms)
        XCTAssertEqual(run.done, [.decode(100), .startAnew, .decode(101), .startAnew, .decode(102)])
        run.done = []
        run.come(104, at: 1_040 * Self.ms)
        run.come(105, at: 1_050 * Self.ms)
        XCTAssertEqual(run.done, [.startAnew, .decode(104), .decode(105)])
        XCTAssertEqual(run.rules.counts, SoundCounts(decoded: 102, refused: 3))
        // The same with sound still waiting in the buffer, which goes too.
        run = playing()
        run.refuses = { $0 == 100 }
        for number in [100, 102, 103, 104] { run.come(number, at: UInt64(number) * Self.step) }
        XCTAssertEqual(run.done, [.decode(100), .startAnew, .decode(102), .decode(103), .decode(104)])
        XCTAssertEqual(run.rules.counts.filled, 0)
    }

    /// Row 110: a second of it, and the sound is given up.
    func testAHundredRefusedAreTheEnd() {
        var run = playing()
        run.refuses = { $0 >= 100 }
        run.play(100..<199, from: 1_000 * Self.ms)
        XCTAssertFalse(run.done.contains(.giveUp))
        run.play(199..<200, from: 1_990 * Self.ms)
        XCTAssertEqual(run.done.last, .giveUp)
        XCTAssertTrue(run.rules.isOver)
        let count = run.done.count
        run.refuses = { _ in false }
        run.play(200..<300, from: 2_000 * Self.ms)
        XCTAssertEqual(run.done.count, count, "that was the last step")
        XCTAssertEqual(run.rules.packetsKept, 0)
    }

    /// ... with other packets between them too, unless that is a second of sound
    /// without one that is refused. Each of them empties the buffer, so with one
    /// in four nothing is ever heard, and a Mac's silence is read whatever its
    /// sound is like.
    func testRefusedPacketsCountUntilASecondOfSoundIsRead() {
        typealias Rule = (Int) -> Bool
        let cases: [(what: String, refused: Rule, silent: Rule, refusedAtTheEnd: Int?)] = [
            ("one in two", { $0 % 2 == 0 }, { _ in false }, 100),
            ("one in four", { $0 % 4 == 0 }, { _ in false }, 100),
            ("90, and 10 of silence", { $0 % 100 < 90 }, { $0 % 100 >= 90 }, 100),
            ("10, and 3 seconds of silence", { $0 % 310 < 10 }, { $0 % 310 >= 10 }, 100),
            ("one in 100", { $0 % 100 == 0 }, { _ in false }, 100),
            ("one in 101", { $0 % 101 == 0 }, { _ in false }, nil),
            ("one in 201, half of them silent", { $0 % 201 == 0 }, { $0 % 201 % 2 == 1 }, nil),
            ("one in 200, half of them silent", { $0 % 200 == 0 }, { $0 % 200 % 2 == 1 }, 100),
        ]
        for (what, refused, silent, refusedAtTheEnd) in cases {
            var run = SoundRun()
            (run.refuses, run.isSilent) = (refused, silent)
            run.play(0..<40_000, from: 0)
            XCTAssertEqual(run.rules.isOver, refusedAtTheEnd != nil, what)
            if let refusedAtTheEnd { XCTAssertEqual(run.rules.counts.refused, refusedAtTheEnd, what) }
        }
    }

    /// The last of the hundred was late, and others have waited for it.
    func testNothingIsKeptOfASoundThatIsGivenUp() {
        var run = SoundRun()
        run.refuses = { $0 < 99 || $0 == 150 }
        run.play(0..<150, from: 0)
        for number in [151, 152, 150] { run.come(number, at: 1_500 * Self.ms) }
        XCTAssertEqual(run.done.suffix(2), [.decode(150), .giveUp])
        XCTAssertEqual(run.mostKept, 2)
        XCTAssertEqual(run.rules.packetsKept, 0)
    }

    // MARK: Old

    /// Row 72: what has waited in the socket for longer than 200 milliseconds,
    /// because the app did not run, is not heard any more. What follows begins
    /// anew.
    func testNothingOldIsHeard() {
        var run = playing()
        run.done = []
        // The app stood still for 3 seconds, and reads all of it at once.
        for number in 100..<400 {
            run.come(number, at: UInt64(number) * Self.step, late: UInt64(400 - number) * Self.step)
        }
        XCTAssertEqual(run.done, [.startAnew] + decoded(380..<400))
        XCTAssertEqual(run.rules.counts.leftOut, 280)
    }

    /// A gap in the network of three seconds, in which nothing at all came.
    func testTheSoundGoesOnBehindAGap() {
        var run = playing()
        while run.buffer.waiting > 0 { _ = run.buffer.read(512) }
        _ = run.buffer.read(512)
        run.play(400..<500, from: 4_000 * Self.ms)
        XCTAssertEqual(run.done, [.gather(2_880), .startAnew] + decoded(400..<500))
        XCTAssertTrue(run.buffer.isPlaying)
        XCTAssertLessThan(run.buffer.waiting, 2_880 + 480)
    }

    // MARK: Another sound

    /// The sound of the newest round is heard (27), from its first packet on.
    func testANewRoundBeginsAnewAndTheOldOneIsOver() {
        var run = playing()
        run.come(30_000, at: 1_000 * Self.ms, round: 2)
        run.come(100, at: 1_001 * Self.ms)
        run.come(30_001, at: 1_010 * Self.ms, round: 2)
        run.come(101, at: 1_011 * Self.ms)
        XCTAssertEqual(run.done, [.startAnew, .decode(30_000), .decode(30_001)])
        XCTAssertEqual(run.rules.counts.leftOut, 2)
        XCTAssertEqual(run.rules.counts.filled, 0, "its numbers have nothing to do with the old ones")
    }

    /// So is another source in the same round, and what it follows is over.
    func testANewSourceInARoundIsTheNewestToo() {
        var run = playing()
        run.come(500, at: 1_000 * Self.ms, source: 8)
        run.come(100, at: 1_001 * Self.ms)
        run.come(501, at: 1_010 * Self.ms, source: 8)
        run.come(101, at: 1_011 * Self.ms)
        XCTAssertEqual(run.done, [.startAnew, .decode(500), .decode(501)])
        // One that still waits for another is counted when its sound is over,
        // and in another round the old name is as good as any.
        run.buffer.write()
        run.buffer.write()
        run.come(503, at: 1_015 * Self.ms, source: 8)
        run.come(9, at: 1_020 * Self.ms, round: 2, source: 7)
        XCTAssertEqual(run.done.suffix(3), [.decode(501), .startAnew, .decode(9)])
        XCTAssertEqual(run.rules.counts.leftOut, 3)
    }

    // MARK: How much gathers

    /// Row 111: 20 milliseconds more each time the buffer runs dry, up to 120.
    func testMoreGathersEachTimeItRunsDry() {
        var run = SoundRun()
        var number = 0
        for _ in 0..<7 {
            run.play(number..<(number + 100), from: UInt64(number) * Self.step)
            number += 100
            while run.buffer.isPlaying { _ = run.buffer.read(512) }
        }
        XCTAssertEqual(run.done.filter { if case .gather = $0 { true } else { false } },
                       [1_920, 2_880, 3_840, 4_800, 5_760].map { .gather($0) }, "and no more than that")
    }

    /// 10 milliseconds less for each half minute without that, down to 40.
    func testLessGathersAgainAfterAWhile() {
        var run = playing()
        while run.buffer.isPlaying { _ = run.buffer.read(512) }
        run.keepsSteps = false
        var changes: [UInt64: Int] = [:]
        var reader = SoundRun.Reader(from: 1_000 * Self.ms)
        var target = run.rules.target
        for number in 100..<13_000 {
            let now = UInt64(number) * Self.step
            reader.read(&run.buffer, until: now)
            run.come(number, at: now)
            if run.rules.target != target { changes[UInt64(number) / 100] = run.rules.target }
            target = run.rules.target
        }
        XCTAssertEqual(changes, [1: 2_880, 31: 2_400, 61: 1_920])
        XCTAssertEqual(run.buffer.target, 1_920)
    }

    // MARK: Too much and too little

    /// A bad moment of the network ends with much at once. Row 112: that is
    /// not heard late from then on. One packet in five is left out until the
    /// buffer is as it was, and not one more.
    func testABacklogIsWorkedOff() {
        var run = playing()
        var reader = SoundRun.Reader(from: 1_000 * Self.ms)
        // Nothing comes for 180 milliseconds, and then all of it.
        reader.read(&run.buffer, until: 1_180 * Self.ms)
        for number in 100..<118 { run.come(number, at: 1_180 * Self.ms) }
        XCTAssertEqual(run.buffer.waiting, 18 * 480)
        var leftOut: [Int] = []
        run.done = []
        for number in 118..<700 {
            let now = UInt64(number) * Self.step
            reader.read(&run.buffer, until: now)
            let before = run.rules.counts.leftOut
            run.come(number, at: now)
            if run.rules.counts.leftOut > before { leftOut.append(number) }
        }
        XCTAssertEqual(run.buffer.dryCount, 1, "in the gap, and not again")
        XCTAssertFalse(leftOut.isEmpty)
        for (one, next) in zip(leftOut, leftOut.dropFirst()) where next - one < 5 { XCTFail("\(one) and \(next)") }
        // The second in which the gap was says nothing yet, the next one does.
        XCTAssertLessThan(leftOut.last ?? 0, 118 + 200 + 5 * 13, "\(leftOut)")
        XCTAssertLessThanOrEqual(run.buffer.waiting, run.rules.target + 960 + 480)
        XCTAssertGreaterThanOrEqual(run.buffer.waiting, run.rules.target - 480)
        XCTAssertEqual(run.rules.counts.filled, 0)
    }

    /// Two computers whose clocks differ by a little more than quartz does.
    /// In ten minutes that is six packets too many or too few.
    func testTwoClocksThatDifferNeverMakeItRunDryOrGrow() {
        for error in [-100.0, 100] {
            for block in [256, 512, 1_024] {
                var run = SoundRun()
                run.keepsSteps = false
                var reader = SoundRun.Reader(block: block, error: error)
                for number in 0..<60_000 {
                    // From when on it plays.
                    if number == 10 { (run.most, run.least) = (nil, nil) }
                    let now = UInt64(number) * Self.step
                    reader.read(&run.buffer, until: now)
                    run.come(number, at: now)
                }
                let what = "\(error) ppm, \(block) frames"
                XCTAssertEqual(run.buffer.dryCount, 0, what)
                XCTAssertLessThan(run.most ?? .max, 1_920 + 960 + 2 * 1_024, what)
                XCTAssertGreaterThan(run.least ?? 0, 0, what)
                let counts = run.rules.counts
                XCTAssertTrue((2...9).contains(error > 0 ? counts.filled : counts.leftOut), "\(what): \(counts)")
                // Of 40 milliseconds less than 30 are left behind a call, so
                // at the beginning one block is made up.
                XCTAssertEqual(error > 0 ? counts.leftOut : counts.filled, error > 0 ? 0 : 1, what)
            }
        }
    }

    /// Row 112: 30 milliseconds are enough, and with a frame less one block more
    /// is made up, once.
    func testTooLittleIsMadeMore() {
        for (taken, filled) in [(0, 0), (1, 1)] {
            var run = playing()
            _ = run.buffer.read(taken)
            XCTAssertEqual(run.buffer.waiting, 1_440 - taken)
            run.play(100..<500, from: 1_000 * Self.ms)
            XCTAssertEqual(run.rules.counts, SoundCounts(decoded: 500, filled: filled))
            XCTAssertEqual(run.buffer.waiting, 1_440 - taken + filled * 480)
        }
    }

    /// Row 112. The wait for a lost packet holds back what comes behind it, so
    /// the hole costs more than its own 10 milliseconds. With the other clock the
    /// faster one the buffer is as low as it is ever let become, and there has to
    /// be enough in it for that. An hour each, with one packet in 200 lost.
    func testALostPacketDoesNotMakeALowBufferRunDry() {
        for (block, error) in [(512, 300.0), (1_024, 100)] {
            var random = SplitMix64Local(seed: 112)
            var run = SoundRun()
            run.keepsSteps = false
            var reader = SoundRun.Reader(block: block, error: error)
            for number in 0..<360_000 {
                let now = UInt64(number) * Self.step + random.next() % 3_000_000
                guard random.next() % 200 != 0 else { continue }
                reader.read(&run.buffer, until: now)
                run.come(number, at: now)
            }
            XCTAssertLessThan(run.buffer.dryCount, 3, "\(error) ppm, \(block) frames")
        }
    }

    /// A locked iPhone reads more at once than gathers at first. After a few
    /// holes as much gathers as it takes.
    func testAReaderOfLongBlocksIsLearntInAFewHoles() {
        var holes: [Int] = []
        for phase in 0..<9 {
            var run = SoundRun()
            run.keepsSteps = false
            var reader = SoundRun.Reader(block: 4_096, from: UInt64(phase) * Self.step + 5 * Self.ms)
            for number in 0..<3_000 {
                let now = UInt64(number) * Self.step
                reader.read(&run.buffer, until: now)
                run.come(number, at: now)
            }
            holes.append(run.buffer.dryCount)
        }
        XCTAssertLessThanOrEqual(holes.max() ?? .max, 3, "\(holes)")
        XCTAssertGreaterThan(holes.max() ?? 0, 0, "\(holes)")
    }

    /// Ten minutes of a bad network: packets are lost alone and in rows, late
    /// by up to 60 milliseconds and overtaken, and now and then nothing comes
    /// for a while. Nothing grows, and what is heard is never late by more than
    /// the bounds allow.
    func testTenBadMinutes() {
        var random = SplitMix64Local(seed: 28)
        var packets: [(number: Int, time: UInt64)] = []
        var lostUntil = 0
        for number in 0..<60_000 {
            if random.next() % 200 == 0 { lostUntil = number + Int(random.next() % 8) }
            if random.next() % 6_000 == 0 { lostUntil = number + Int(random.next() % 300) }
            guard number > lostUntil else { continue }
            let late = random.next() % 20 == 0 ? random.next() % 60 : random.next() % 8
            packets.append((number, UInt64(number) * Self.step + late * Self.ms))
        }
        packets.sort { ($0.time, $0.number) < ($1.time, $1.number) }
        var run = SoundRun()
        run.keepsSteps = false
        var reader = SoundRun.Reader(error: 40)
        for (number, time) in packets {
            reader.read(&run.buffer, until: time)
            run.come(number, at: time)
        }
        let counts = run.rules.counts
        XCTAssertGreaterThan(counts.decoded, packets.count * 9 / 10, "\(counts)")
        XCTAssertEqual(counts.decoded + counts.leftOut, packets.count, "each of them is accounted for")
        XCTAssertLessThan(run.mostKept, 20)
        XCTAssertLessThan(run.most ?? .max, 5_760 + 960 + 20 * 480)
        XCTAssertLessThan(run.buffer.waiting, 5_760 + 960 + 1_024)
        XCTAssertLessThan(run.buffer.dryCount, 300)
        XCTAssertFalse(run.rules.isOver)
    }
}
