import XCTest
@testable import PlusARD

/// Whether the line is silent, and what a wait makes of it (docs/protocol/ard.md
/// 23.3, item 9). Times in milliseconds.
final class MediaLineTests: XCTestCase {
    private static let ms = MediaRun.ms

    /// The sound every 10 ms in these times, and the picture at those.
    private func line(sound: [ClosedRange<Int>], picture: [Int] = []) -> MediaLine {
        var line = MediaLine(limits: .standard)
        let sounds = sound.flatMap { stride(from: $0.lowerBound, through: $0.upperBound, by: 10) }.map { ($0, true) }
        for (time, isSound) in (sounds + picture.map { ($0, false) }).sorted(by: { $0.0 < $1.0 }) {
            line.heard(isSound: isSound, at: UInt64(time) * Self.ms)
        }
        return line
    }

    private func end(_ line: MediaLine, _ due: UInt64, latest: UInt64 = 9_000) -> UInt64 {
        line.end(due * Self.ms, latest: latest * Self.ms) / Self.ms
    }

    func testAWaitEndsWhenItEndsWhileTheLineSpeaks() {
        let line = line(sound: [1_000...1_300], picture: [1_100])
        XCTAssertEqual(end(line, 1_300), 1_300)
        XCTAssertEqual(end(line, 1_350), 1_350, "the next packet may be late")
        XCTAssertEqual(end(line, 1_200), 1_200, "over before now")
        XCTAssertEqual(end(line, 1_300, latest: 1_250), 1_250)
    }

    func testInASilenceOnlyTheLongestWaitIsLeft() {
        let line = line(sound: [1_000...1_100], picture: [1_095])
        XCTAssertEqual(end(line, 1_295), 9_000)
        XCTAssertEqual(end(line, 1_295, latest: 3_000), 3_000)
    }

    func testBehindTheSilenceWhatWasOnItsWayHasAMoment() {
        for (speaksAgain, expected) in [(1_290, 1_340), (1_700, 1_750), (1_244, 1_295)] as [(Int, UInt64)] {
            let line = line(sound: [1_000...1_100, speaksAgain...(speaksAgain + 400)], picture: [1_095])
            XCTAssertEqual(end(line, 1_295), expected, "\(speaksAgain)")
        }
        let line = line(sound: [1_000...1_100, 1_700...2_100], picture: [1_095])
        XCTAssertEqual(end(line, 1_745), 1_750)
        XCTAssertEqual(end(line, 1_760), 1_760, "it ends behind the silence by itself")
        XCTAssertEqual(end(line, 1_120), 1_120, "it had ended before the silence was one")
        XCTAssertEqual(end(line, 1_295, latest: 1_400), 1_400)
    }

    /// Who does not hear the sound cannot tell a silence from a still screen.
    func testWithoutTheSoundNothingIsPutOff() {
        let line = line(sound: [], picture: Array(stride(from: 1_000, through: 2_000, by: 17)) + [2_600])
        XCTAssertEqual(end(line, 2_190), 2_190)
        XCTAssertEqual(end(line, 2_800), 2_800)
        // It was there, and is not any more.
        let gone = self.line(sound: [1_000...1_200], picture: Array(stride(from: 1_000, through: 2_000, by: 17)))
        XCTAssertEqual(end(gone, 2_190), 2_190)
    }

    /// At the start nobody knows, and the first picture gets the benefit of the
    /// doubt.
    func testBeforeTheFirstPacketOfTheSound() {
        XCTAssertEqual(end(line(sound: [], picture: [1_000, 1_005]), 1_205), 9_000)
        XCTAssertEqual(end(line(sound: [1_800...1_900], picture: [1_000, 1_005]), 1_205), 1_850)
        XCTAssertEqual(end(MediaLine(limits: .standard), 1_205), 1_205)
    }

    /// For the overlay: the longest since it was last asked, and a silence that
    /// goes on counts from its beginning.
    func testTheLongestSilence() {
        var line = line(sound: [1_000...1_100, 1_370...1_400], picture: [1_095])
        func take(_ now: UInt64) -> UInt64 { line.takeLongest(at: now * Self.ms) / Self.ms }
        XCTAssertEqual(take(1_400), 270)
        XCTAssertEqual(take(1_405), 5, "asked again")
        XCTAssertEqual(take(2_400), 1_000)
        XCTAssertEqual(take(3_400), 2_000)
        line.heard(isSound: true, at: 3_900 * Self.ms)
        XCTAssertEqual(take(3_890), 2_500, "a packet from behind the end of the reading")
        XCTAssertEqual(take(3_890), 0)
        var fresh = MediaLine(limits: .standard)
        XCTAssertEqual(fresh.takeLongest(at: 9 * Self.ms), 0)
    }

    /// A packet that is read late changes nothing that is known.
    func testAnOlderArrival() {
        var line = line(sound: [1_000...1_100, 1_700...1_800], picture: [1_095])
        line.heard(isSound: false, at: 1_702 * Self.ms)
        line.heard(isSound: true, at: 900 * Self.ms)
        XCTAssertEqual(end(line, 1_295), 1_750)
        XCTAssertEqual(end(line, 1_840), 1_840)
    }
}
