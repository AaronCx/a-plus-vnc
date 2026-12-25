import Foundation
import RemoteCore
import XCTest
@testable import PlusARD

/// The figures of a running video for the owner's overlay, from the rules on
/// (the README, "Statistics").
final class MediaStatsTests: XCTestCase {
    private static let ms = MediaRun.ms
    private typealias Reason = RemoteVideoStats.KeyPictureReason

    /// Without an end, at 60 pictures a second. Picture 48 leaves at 1,000 ms.
    private func session(_ prepare: (inout MediaMac) -> Void = { _ in }) -> MediaRun {
        var mac = MediaMac(begin: MediaRun.begin + 200 * Self.ms)
        mac.goesOn = true
        prepare(&mac)
        let run = MediaRun(mac: mac)
        // So that there is always a picture inside.
        run.decodingTime = 30 * Self.ms
        run.at(0) { $0.offer() }
        return run
    }

    func testOnceASecond() {
        let run = session()
        run.run(until: 5_100 * Self.ms)
        let times = run.stats.map { ($0.time - MediaRun.begin) / Self.ms }
        XCTAssertEqual(times.count, 4)
        for (time, second) in zip(times, 1...) { XCTAssertEqual(Double(time), Double(200 + 1_000 * second), accuracy: 20) }
        for (_, figures) in run.stats {
            XCTAssertEqual(figures.packetsLost, 0)
            XCTAssertEqual(figures.keyPicturesRequested, [:])
            XCTAssertEqual(figures.keyPicturesReceived, 1)
            XCTAssertLessThan(figures.jitterMilliseconds, 1)
            XCTAssertLessThan(figures.longestSilenceMilliseconds, 21, "the sound comes every 20 ms here")
        }
    }

    /// Each reason, from what brings it about.
    func testTheReasons() {
        func asked(_ reasons: [Reason: Int], lost: ClosedRange<Int>, _ text: String,
                   standsStill: Bool = false, _ prepare: (inout MediaMac) -> Void = { _ in },
                   plan: (MediaRun) -> Void = { _ in },
                   isLost: @escaping @Sendable (Int, Int, Int, Bool) -> Bool = { _, _, _, _ in false },
                   line: UInt = #line) {
            let run = session(prepare)
            if standsStill { run.mac.standsStill = { $0 > MediaRun.begin + 1_005 * MediaRun.ms } }
            run.road.fate = { datagram, _ in
                guard case .strip(let picture, let place, let piece, _, let isKey) = datagram.label else { return .arrives }
                return isLost(picture, place, piece, isKey) ? .lost : .arrives
            }
            plan(run)
            run.run(until: 3_300 * Self.ms)
            guard let last = run.stats.last?.figures else { return XCTFail("\(text): none", line: line) }
            XCTAssertEqual(last.keyPicturesRequested, reasons, text, line: line)
            XCTAssertTrue(lost.contains(last.packetsLost), "\(text): \(last.packetsLost) lost", line: line)
            XCTAssertEqual(last.keyPicturesReceived, 1 + reasons.values.reduce(0, +), text, line: line)
            XCTAssertEqual(run.allProblems, [], text, line: line)
        }
        asked([.packetsMissing: 1], lost: 1...1, "a packet", isLost: { $0 == 48 && $1 == 1 && $2 == 0 && !$3 })
        asked([.packetsMissing: 1], lost: 1...9, "a strip", isLost: { picture, place, _, _ in picture == 48 && place == 2 })
        asked([.pictureUnfinished: 1], lost: 0...9, "the last strip", standsStill: true,
              isLost: { picture, place, _, _ in picture == 48 && place == 3 })
        asked([.streamEndMissing: 1], lost: 1...99, "the last picture", standsStill: true,
              isLost: { picture, _, _, _ in picture == 48 })
        asked([:], lost: 0...0, "a strip that was not sent", { $0.leavesOut = { $0 == 48 && $1 == 3 } })
        // Row 113: for a second, until the key picture that is asked for.
        asked([.partLeftOut: 1], lost: 0...0, "strips that were not sent", { $0.leavesOut = { (48...110).contains($0) && $1 == 3 } })
        asked([.decoderRefused: 1], lost: 0...0, "the decoder", plan: { run in
            run.at(1_010 * MediaRun.ms) { $0.trouble(.decoder(-12909), about: $0.lastGiven) }
        })
        asked([.decoderFellBehind: 1], lost: 0...0, "a slow one", plan: { run in
            run.at(1_010 * MediaRun.ms) { $0.trouble(.fellBehind, about: $0.lastGiven) }
        })
        asked([.unreadable: 1], lost: 0...0, "another format", plan: { run in
            run.at(1_010 * MediaRun.ms) { $0.trouble(.noFormat, about: $0.lastGiven) }
        })
    }

    /// A request that is repeated is for what it was for the first time.
    func testARepeatedRequest() {
        let run = session()
        run.road.fate = { datagram, _ in
            guard case .strip(let picture, let place, let piece, _, let isKey) = datagram.label else { return .arrives }
            return picture == 48 && place == 1 && piece == 0 || picture > 48 && isKey ? .lost : .arrives
        }
        run.run(until: 3_300 * Self.ms)
        XCTAssertGreaterThan(run.asks.count, 2)
        // Between the last figures and the end of the run there may be one more.
        let counted = run.stats.last?.figures.keyPicturesRequested ?? [:]
        XCTAssertEqual(Array(counted.keys), [.packetsMissing])
        XCTAssertEqual(counted[.packetsMissing], run.asks.filter { $0 <= run.stats.last!.time }.count)
    }

    /// The video begins without its key picture.
    func testNoBeginning() {
        let run = session()
        run.road.fate = { datagram, _ in
            if case .strip(0, 0, _, _, _) = datagram.label { .lost } else { .arrives }
        }
        run.run(until: 2_300 * Self.ms)
        XCTAssertEqual(run.stats.last?.figures.keyPicturesRequested, [.noBeginning: 1])
    }

    /// A pause of the line, and one that goes on.
    func testASilenceAndTheJitter() throws {
        let run = session()
        run.road.pause = { datagram, _ in
            switch datagram.label {
            case .strip(100, 3, 0, _, _): 300 * MediaRun.ms
            case .strip(240, 3, 0, _, _): 2_500 * MediaRun.ms
            default: nil
            }
        }
        run.run(until: 8_300 * Self.ms)
        let silences = run.stats.map(\.figures.longestSilenceMilliseconds)
        XCTAssertLessThan(silences[0], 21)
        XCTAssertEqual(silences[1], 300, accuracy: 25, "\(silences)")
        XCTAssertEqual(silences.max() ?? 0, 2_500, accuracy: 25, "\(silences)")
        XCTAssertEqual(silences.filter { $0 > 900 }.count, 3, "it is seen while it goes on: \(silences)")
        XCTAssertGreaterThan(run.stats.map(\.figures.jitterMilliseconds).max() ?? 0, 1)
        XCTAssertLessThan(try XCTUnwrap(run.stats.last).figures.longestSilenceMilliseconds, 21)
        XCTAssertEqual(run.stats.last?.figures.keyPicturesRequested, [:])
    }
}
