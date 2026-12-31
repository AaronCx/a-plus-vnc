import XCTest
@testable import PlusARD

/// When the lower limit of the picture is asked for (docs/protocol/ard.md 32.4,
/// rows 114 and 115).
final class PictureRateTests: XCTestCase {
    /// The seconds, counted from 1, in which `rate` asks for the lower limit,
    /// for so many packets lost in each.
    private func asks(_ lost: [Int], isLow: Bool = false, shown: (Int) -> Bool = { _ in true }) -> [Int] {
        var rate = PictureRate(limits: ARDLimits(), isLow: isLow), total = 0
        return lost.enumerated().compactMap { index, lost in
            total += lost
            return rate.second(packetsLost: total, isShown: shown(index + 1)) ? index + 1 : nil
        }
    }

    private func quiet(_ seconds: Int) -> [Int] { Array(repeating: 0, count: seconds) }

    func testTheNumbers() {
        XCTAssertEqual(ARDLimits().lowPictureBits, 8_000_000)
    }

    func testTwoCrowdedSecondsOfThirtyBringIt() {
        XCTAssertEqual(asks(quiet(2) + [100, 100]), [4])
        XCTAssertEqual(asks(quiet(5) + [4_600] + quiet(100)), [], "one alone does not")
        XCTAssertEqual(asks(quiet(5) + [99, 0] + Array(repeating: 99, count: 60)), [], "99 packets are no crowded second")
        XCTAssertEqual(asks(quiet(5) + [100] + quiet(28) + [100]), [35], "the thirtieth")
        XCTAssertEqual(asks(quiet(5) + [100] + quiet(29) + [100] + quiet(29) + [100]), [], "never two among the last 30")
    }

    func testItIsAskedForOnce() {
        XCTAssertEqual(asks(quiet(2) + Array(repeating: 700, count: 300)), [4])
        XCTAssertEqual(asks(quiet(2) + Array(repeating: 700, count: 300), isLow: true), [], "the first offer had it")
    }

    /// What is lost while the video begins, and in the second behind it.
    func testTheFirstTwoSecondsDoNotCount() {
        XCTAssertEqual(asks([3_000, 800] + quiet(60)), [])
        XCTAssertEqual(asks([3_000, 800, 800] + quiet(60)), [])
        XCTAssertEqual(asks([3_000, 800, 800, 800]), [4])
        // Another video begins, and what was lost before it still counts.
        var rate = PictureRate(limits: ARDLimits()), total = 0
        var asked: [Int] = []
        for (second, lost) in [0, 0, 0, 300, 0, 900, 900, 0, 300].enumerated() {
            if second == 5 { rate.videoBegan() }
            total += lost
            if rate.second(packetsLost: total, isShown: true) { asked.append(second) }
        }
        XCTAssertEqual(asked, [8])
    }

    /// A display that sleeps or changes. Its seconds go by all the same, and
    /// those in front of it are over after thirty.
    func testSecondsWithoutVideoDoNotCount() {
        XCTAssertEqual(asks(quiet(2) + [200, 200, 200, 200]) { $0 != 4 }, [5])
        XCTAssertEqual(asks(quiet(2) + Array(repeating: 200, count: 40)) { !(4...32).contains($0) }, [34])
        // The first two seconds are two in which it is shown.
        XCTAssertEqual(asks(Array(repeating: 200, count: 10)) { $0 > 5 }, [9])
    }

    /// Packets that come late are taken off the count again: no second is less
    /// than nothing, and the next one is measured from there.
    func testLatePacketsAreTakenOffAgain() {
        var rate = PictureRate(limits: ARDLimits())
        XCTAssertEqual([0, 0, 90, 20, 110, 60, 159, 40, 140].map { rate.second(packetsLost: $0, isShown: true) },
                       [false, false, false, false, false, false, false, false, false])
        XCTAssertFalse(rate.second(packetsLost: 0, isShown: true))
        XCTAssertTrue(rate.second(packetsLost: 100, isShown: true), "the second one, behind the 100 from 40 to 140")
    }

    /// Losses in bursts, made up after what was seen (33.19): whole seconds go by
    /// without any between those in which much is sent.
    func testANetworkThatIsTooSmallBringsItSoon() {
        XCTAssertEqual(asks(quiet(3) + [0, 1_200, 0, 0, 0, 3_100, 0]), [9])
    }

    /// Single losses of a good network, and one bad second now and then.
    func testGoodNetworksNeverBringIt() {
        XCTAssertEqual(asks((0..<1_200).map { $0 % 7 == 0 ? 60 : 1 }), [])
        XCTAssertEqual(asks((0..<1_200).map { $0 % 60 == 3 ? 4_000 : 0 }), [])
    }
}
