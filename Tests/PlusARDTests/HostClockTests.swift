import Foundation
import RemoteCore
import XCTest
@testable import PlusARD

/// The Mac's own time of its pictures (docs/protocol/ard.md 23.1).
final class HostClockTests: XCTestCase {
    private func seconds(_ stamps: [UInt32]) -> [Double] {
        var clock = HostClock()
        return stamps.map { clock.time(of: $0).seconds }
    }

    func testTwentyFourThousandAreASecond() {
        XCTAssertEqual(seconds([7, 407, 407, 1_207, 24_007]), [0, 1.0 / 60, 1.0 / 60, 0.05, 1])
    }

    /// The 32 bits are full after two days, or in the first minute.
    func testTheCountDoesNotWrap() {
        XCTAssertEqual(seconds([.max - 11_999, 12_000, 36_000]), [0, 1, 2])
        var clock = HostClock()
        var last = clock.time(of: 5)
        for step in 1...12 {
            let next = clock.time(of: 5 &+ UInt32(step) &* 0x7000_0000)
            XCTAssertEqual(next.stream, last.stream)
            XCTAssertEqual(next.seconds - last.seconds, Double(0x7000_0000) / 24_000, accuracy: 0.001)
            last = next
        }
    }

    /// Whatever a Mac says: within one count it never falls, and what cannot
    /// be is another count.
    func testAnythingAMacCanSay() {
        var random = SplitMix64Local(seed: 11)
        var clock = HostClock()
        var last = clock.time(of: 0)
        var counts: Set<Int> = [last.stream]
        for _ in 0..<20_000 {
            let next = clock.time(of: UInt32(truncatingIfNeeded: random.next()))
            XCTAssertTrue(next.seconds.isFinite && next.seconds >= 0)
            if next.stream == last.stream {
                XCTAssertGreaterThanOrEqual(next.seconds, last.seconds)
            } else {
                XCTAssertTrue(counts.insert(next.stream).inserted, "a count came back")
                XCTAssertEqual(next.seconds, 0)
            }
            last = next
        }
        XCTAssertGreaterThan(counts.count, 5_000)
    }

    /// The picture out of the decoder has the time of its strips.
    func testThePictureHasIt() {
        let run = StripRun()
        run.answerAtOnce()
        let time = RemoteVideoPicture.HostTime(stream: 8, seconds: 1.5)
        for place in 0..<4 {
            run.decoder.decode(StripDecoder.Strip(
                units: (place == 0 ? CarriedStrips.small.sets : []) + [[place == 0 ? 0x28 : 0x02, 1, 0]], place: place,
                timeStamp: 3, arrival: 9, hostTime: time
            ))
        }
        XCTAssertEqual(run.pictures.map(\.hostTime), [time])
    }

    /// In a session: the times of the pictures that are decoded are the Mac's,
    /// and another offer's video has a count of its own.
    func testAnotherOfferIsAnotherCount() {
        let run = MediaRun()
        run.at(0) { $0.offer() }
        run.at(2_000 * MediaRun.ms) { run in
            run.mac.restart(film: .long, seed: 5, at: run.now + 30 * MediaRun.ms)
            run.offer()
        }
        run.run(until: 4_000 * MediaRun.ms)
        XCTAssertEqual(run.allProblems, [])
        let strips = run.decoded
        XCTAssertEqual(Set(strips.map(\.hostTime?.stream)).count, 2)
        for (one, next) in zip(strips, strips.dropFirst()) {
            guard let from = one.hostTime, let to = next.hostTime else { return XCTFail("no time") }
            if from.stream == to.stream {
                XCTAssertEqual(to.seconds - from.seconds, one.timeStamp == next.timeStamp ? 0 : 1.0 / 60, accuracy: 1e-9)
            } else {
                XCTAssertEqual(to.seconds, 0)
            }
        }
    }
}
