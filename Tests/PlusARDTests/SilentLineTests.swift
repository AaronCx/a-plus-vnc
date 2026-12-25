import Foundation
import XCTest
@testable import PlusARD

/// A line that falls silent and brings everything at once afterwards, as a weak
/// wireless network does it (docs/protocol/ard.md 33.17), with the rules, the
/// real `StripDecoder` and a decoder that takes its time.
///
/// Nothing is lost there, so nothing may be asked for. A client that asks gets a
/// key picture, as large as many others, and that makes the next silence longer.
/// And what is lost is asked for as soon as ever.
///
/// The arrivals are made here, from seeds. `PLUSARD_PAUSE_SEEDS` sets how many
/// of the random sessions are tried.
final class SilentLineTests: XCTestCase {
    private static let ms = MediaRun.ms
    /// With sets that a decoder takes. Two packets to a strip, and 14 to a key
    /// strip.
    private static let film = Film.made(bytes: 60, sets: CarriedStrips.small.sets)
    private static let pieces = 2
    private static let keyPieces = 14

    /// `strip`: how long the decoder takes for one, eight of them at a time.
    private func session(strip: UInt64 = 8 * ms, pause: (@Sendable (MediaMac.Datagram, Int) -> UInt64?)? = nil) -> MediaRun {
        var mac = MediaMac(film: Self.film, begin: MediaRun.begin + 200 * Self.ms)
        mac.pieceBytes = 32
        mac.goesOn = true
        let run = MediaRun(mac: mac)
        run.timed = TimedDecoder(strip: strip)
        run.road.pause = pause
        run.at(0) { $0.offer() }
        return run
    }

    /// Nothing was asked for, and every picture was shown, the last of them not
    /// long ago.
    private func checkWhole(_ run: MediaRun, _ text: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(run.allProblems, [], text, file: file, line: line)
        XCTAssertNil(run.failure?.failure, text, file: file, line: line)
        XCTAssertEqual(run.rules.counts.lost, 0, text, file: file, line: line)
        XCTAssertEqual(run.asks.map { ($0 - MediaRun.begin) / Self.ms }, [], text, file: file, line: line)
        XCTAssertEqual(run.shown.map(\.picture.number), Array(0..<run.shown.count), text, file: file, line: line)
        XCTAssertGreaterThan(run.shown.count, 1, text, file: file, line: line)
    }

    // MARK: Nothing is lost

    private enum Place: CaseIterable {
        case inTheFirstKeyStrip, behindTheFirstKeyStrip, inAStrip, betweenStrips, inFrontOfTheLastPacket
        case betweenPictures, inFrontOfAReport, behindAReport

        func isHere(_ datagram: MediaMac.Datagram) -> Bool {
            switch (self, datagram.label) {
            case (.inTheFirstKeyStrip, .strip(0, 0, 3, _, _)), (.behindTheFirstKeyStrip, .strip(0, 0, keyPieces - 1, _, _)),
                 (.inAStrip, .strip(60, 1, 0, _, _)), (.betweenStrips, .strip(60, 1, pieces - 1, _, _)),
                 (.inFrontOfTheLastPacket, .strip(60, 3, 0, _, _)), (.betweenPictures, .strip(60, 3, pieces - 1, _, _)),
                 // The report of 1,105 ms leaves behind picture 54.
                 (.inFrontOfAReport, .strip(54, 3, pieces - 1, _, _)): true
            case (.behindAReport, .report(1)): datagram.flow == .sound
            default: false
            }
        }
    }

    /// One pause of the line, at every kind of place.
    func testAPauseIsNoLoss() {
        for place in Place.allCases {
            for (strip, pause) in [(5, 90), (30, 90), (5, 200), (30, 300), (5, 500), (30, 500), (5, 1_000), (30, 1_000)] as [(UInt64, UInt64)] {
                let run = session(strip: strip * Self.ms) { datagram, _ in place.isHere(datagram) ? pause * MediaRun.ms : nil }
                run.run(until: (1_600 + 2 * pause) * Self.ms)
                let text = "\(pause) ms \(place), \(strip) ms for a strip"
                XCTAssertEqual(run.road.pauses, 1, text)
                checkWhole(run, text)
                XCTAssertEqual(run.troubles, [], text)
            }
        }
    }

    /// Pauses of up to a second at any place, one after the other, some of them
    /// right behind the first packet that ended the last one. The decoder takes
    /// 5 to 40 ms for a strip. Eight at a time, that is less than 240 in a second
    /// from 34 ms on, so the Mac sends three pictures of four then: for a decoder
    /// that is too slow for the stream there is another test.
    func testPausesAtRandomPlaces() {
        let seeds = Int(ProcessInfo.processInfo.environment["PLUSARD_PAUSE_SEEDS"] ?? "") ?? 8
        var pauses = 0
        for seed in 1...UInt64(max(seeds, 1)) {
            var random = SplitMix64Local(seed: seed)
            let strip = 5 + random.next() % 36
            let most = [20, 150, 600][Int(random.next() % 3)] as UInt64
            // By the number of the datagram.
            var plan: [Int: UInt64] = [:]
            var at = 0
            for _ in 0..<200 {
                at += 1 + Int(random.next() % most)
                plan[at] = (random.next() % 4 == 0 ? 1_000 : 20 + random.next() % 480) * Self.ms
            }
            let places = plan
            let run = session(strip: strip * Self.ms) { places[$1] }
            if strip > 32 { run.mac.standsStill = { ($0 - MediaRun.begin) * 60 / 1_000_000_000 % 4 == 0 } }
            run.run(until: 6_000 * Self.ms)
            pauses += run.road.pauses
            checkWhole(run, "seed \(seed), \(strip) ms for a strip, a pause every \(most / 2) packets")
        }
        XCTAssertGreaterThan(pauses, 5 * seeds)
    }

    // MARK: Something is lost

    /// Every key picture brings a pause with it, as a large one may on a weak
    /// network. One packet is lost, one key picture is asked for, and that is
    /// all: the rules before asked every 300 ms from then on, without an end.
    func testTheAnswerBringsAPauseWithIt() {
        for (place, piece) in [(0, 5), (0, Self.keyPieces - 1), (3, 0)] {
            for pause in [200, 300, 500, 1_000] as [UInt64] {
                let run = session { datagram, _ in
                    guard case .strip(49..., place, piece, _, true) = datagram.label else { return nil }
                    return pause * MediaRun.ms
                }
                run.road.fate = { datagram, _ in
                    if case .strip(48, 1, 1, _, _) = datagram.label { .lost } else { .arrives }
                }
                run.run(until: 3_000 * Self.ms)
                let text = "\(pause) ms behind packet \(piece) of strip \(place)"
                XCTAssertEqual(run.allProblems, [], text)
                XCTAssertEqual(run.road.pauses, 1, text)
                XCTAssertEqual(run.asks.count, 1, text)
                XCTAssertGreaterThan(run.lastShown?.picture.number ?? 0, 100, text)
            }
        }
    }

    /// The silence holds back a request that goes out in it, so the Mac hears of
    /// it only when the line speaks again, and has its time for the answer from
    /// then on. 620 ms is the longest that was seen (26.5).
    func testARequestInASilence() {
        for answer in [110, 620] as [UInt64] {
            for silence in [90, 300, 700, 1_000] as [UInt64] {
                let run = session { datagram, _ in
                    if case .strip(50, 3, Self.pieces - 1, _, _) = datagram.label { silence * MediaRun.ms } else { nil }
                }
                run.road.fate = { datagram, _ in
                    if case .strip(48, 0, 0, _, _) = datagram.label { .lost } else { .arrives }
                }
                // Picture 50 leaves at 1,033 ms.
                let quiet = MediaRun.begin + 1_035 * Self.ms..<MediaRun.begin + (1_035 + silence) * Self.ms
                run.back.fate = { _, time in quiet.contains(time) ? .late(quiet.upperBound - time) : .arrives }
                run.mac.answers = { _ in answer * MediaRun.ms }
                run.run(until: 3_500 * Self.ms)
                let text = "\(silence) ms, an answer after \(answer)"
                XCTAssertEqual(run.allProblems, [], text)
                XCTAssertEqual(run.road.pauses, 1, text)
                XCTAssertEqual(run.asks.map { ($0 - MediaRun.begin) / Self.ms }, [1_052], text)
                XCTAssertEqual(run.rules.counts.keyPicturesCame, 2, text)
                XCTAssertTrue(run.isUpToDate, text)
            }
        }
    }

    private struct Loss {
        let name: String
        /// Nothing moves behind the first picture that lacks something.
        var isStill = false
        var hasSound = true
        /// Milliseconds from the first lost packet's leaving to each request, as
        /// the rules had them before a silence was told from a loss.
        let before: [Double]
        let isLost: @Sendable (_ picture: Int, _ place: Int, _ piece: Int, _ isKey: Bool) -> Bool
    }

    /// Picture 48 leaves at 1,000 ms.
    private static let losses = [
        Loss(name: "the first packet of the first strip", before: [52]) { $0 == 48 && $1 == 0 && $2 == 0 && !$3 },
        Loss(name: "the first packet of the last strip", before: [52]) { $0 == 48 && $1 == 3 && $2 == 0 && !$3 },
        Loss(name: "the last packet of the first strip", before: [68.7]) { $0 == 48 && $1 == 0 && $2 == 1 && !$3 },
        Loss(name: "the last packet of the last strip", before: [68.7]) { $0 == 48 && $1 == 3 && $2 == 1 && !$3 },
        Loss(name: "two strips", before: [68.7]) { picture, place, _, _ in picture == 48 && place > 1 },
        Loss(name: "two pictures", before: [85.4]) { picture, _, _, _ in picture == 48 || picture == 49 },
        Loss(name: "six pictures", before: [152]) { picture, _, _, _ in (48..<54).contains(picture) },
        Loss(name: "the last packet", isStill: true, before: [202]) { $0 == 48 && $1 == 3 && $2 == 1 && !$3 },
        Loss(name: "the last packet, without sound", isStill: true, hasSound: false, before: [202]) {
            $0 == 48 && $1 == 3 && $2 == 1 && !$3
        },
        Loss(name: "the last strip", isStill: true, before: [202]) { picture, place, _, _ in picture == 48 && place == 3 },
        // The Mac's report tells it.
        Loss(name: "all of the last picture", isStill: true, before: [307]) { picture, _, _, _ in picture == 48 },
        Loss(name: "all of the last picture, without sound", isStill: true, hasSound: false, before: [307]) { picture, _, _, _ in
            picture == 48
        },
        // Behind the first request each key picture that answers one.
        Loss(name: "a packet, and all of each answer", before: [52, 752, 1_452]) { $0 == 48 && $1 == 1 && $2 == 0 || $0 > 48 && $3 },
        Loss(name: "a packet, and the first strip of each answer", before: [52, 302, 552, 802, 1_052, 1_302, 1_552]) {
            $0 == 48 && $1 == 1 && $2 == 0 || $0 > 48 && $1 == 0 && $3
        },
        Loss(name: "a packet, and the last strip of each answer", before: [52, 302, 552, 802, 1_052, 1_302, 1_552]) {
            $0 == 48 && $1 == 1 && $2 == 0 || $0 > 48 && $1 == 3 && $3
        },
        Loss(name: "a packet, and one of each answer", before: [52, 302, 552, 802, 1_052, 1_302, 1_552]) {
            $0 == 48 && $1 == 1 && $2 == 0 || $0 > 48 && $1 == 0 && $2 == 5 && $3
        },
    ]

    /// What is lost while the line speaks is asked for no later than before.
    func testALossIsAskedForAsSoonAsBefore() {
        for loss in Self.losses {
            let run = session()
            run.mac.sendsSound = loss.hasSound
            let isLost = loss.isLost
            run.road.fate = { datagram, _ in
                guard case .strip(let picture, let place, let piece, _, let isKey) = datagram.label else { return .arrives }
                return isLost(picture, place, piece, isKey) ? .lost : .arrives
            }
            if loss.isStill { run.mac.standsStill = { $0 > MediaRun.begin + 1_005 * MediaRun.ms } }
            run.run(until: 2_600 * Self.ms)
            let asks = run.asks.map { Double($0 - MediaRun.begin) / 1e6 - 1_000 }
            XCTAssertEqual(run.allProblems, [], loss.name)
            XCTAssertEqual(asks.count, loss.before.count, "\(loss.name): \(asks)")
            for (now, before) in zip(asks, loss.before) { XCTAssertLessThanOrEqual(now, before + 0.1, "\(loss.name): \(asks)") }
        }
    }

    /// The last packet in front of a silence is lost. Nobody can know that before
    /// the line speaks again, and 50 ms later it is asked for, whatever comes
    /// then; or after two seconds, if nothing does.
    func testALossInFrontOfASilence() {
        for (silence, expected) in [(100, 202), (300, 353), (1_000, 1_053), (3_500, 2_002)] as [(UInt64, UInt64)] {
            let run = session { datagram, _ in
                if case .strip(48, 3, 0, _, _) = datagram.label { silence * MediaRun.ms } else { nil }
            }
            run.road.fate = { datagram, _ in
                if case .strip(48, 3, 1, _, _) = datagram.label { .lost } else { .arrives }
            }
            run.mac.standsStill = { $0 > MediaRun.begin + 1_005 * MediaRun.ms }
            run.run(until: 6_000 * Self.ms)
            XCTAssertEqual(run.allProblems, [])
            XCTAssertEqual(Double((run.asks.first ?? 0) - MediaRun.begin) / 1e6 - 1_000, Double(expected), accuracy: 12, "\(silence) ms")
            XCTAssertTrue(run.isUpToDate, "\(silence) ms")
        }
    }

    // MARK: A strip that the Mac leaves out

    /// Nothing behind it needs it, so every picture is shown, those with the
    /// old rows in the hole among them, and nothing is asked for (24.2). At the
    /// beginning a Mac left out the same strips for half a second.
    func testAStripThatTheMacLeavesOut() {
        for takesNumber in [false, true] {
            let run = session()
            run.mac.leavesOut = { $0 == 48 && $1 == 3 || $0 == 60 && $1 < 2 || (70..<102).contains($0) && $1 > 1 }
            run.mac.leftOutTakesNumber = takesNumber
            run.run(until: 2_500 * Self.ms)
            XCTAssertEqual(run.allProblems, [])
            XCTAssertEqual(run.rules.counts.lost, 0)
            XCTAssertEqual(run.asks, [])
            XCTAssertEqual(run.stats.last?.figures.picturesCut, 34)
            let shown = run.shown.map(\.picture.number)
            XCTAssertEqual(shown, Array(0...(shown.last ?? 0)))
            XCTAssertGreaterThan(shown.last ?? 0, 130)
            // Only the first of the long row waits for what does not come.
            let late = run.shown.filter { $0.time - $0.picture.time > 60 * Self.ms }.map(\.picture.number)
            XCTAssertTrue(late.allSatisfy { (70...74).contains($0) }, "\(late)")
        }
    }

    /// It leaves out the same strips for good, also of the key pictures that it
    /// is asked for. The upper half moves on meanwhile, but ten seconds behind
    /// the first request that is no video any more (row 113).
    func testAMacThatNeverSendsTheLowerHalfAgain() {
        let run = session()
        run.mac.leavesOut = { $0 >= 48 && $1 > 1 }
        run.run(until: 12_500 * Self.ms)
        XCTAssertEqual(run.allProblems, [])
        guard let failure = run.failure, let first = run.asks.first else { return XCTFail("it went on") }
        XCTAssertEqual(failure.failure, .stopped)
        XCTAssertEqual(Double(failure.time - first) / 1e9, 10, accuracy: 0.1)
        XCTAssertTrue((9...10).contains(run.asks.count), "\(run.asks.count) requests")
        let shown = run.shown.map(\.picture.number)
        XCTAssertEqual(shown, Array(0...(shown.last ?? 0)), "nothing stood still")
    }

    /// Another strip each time: no row gets old, so this may go on.
    func testAMacThatLeavesOutAnotherStripEachTime() {
        let run = session()
        run.mac.leavesOut = { $0 >= 48 && $1 == $0 % 4 }
        run.run(until: 13_000 * Self.ms)
        XCTAssertEqual(run.allProblems, [])
        XCTAssertNil(run.failure?.failure)
        XCTAssertEqual(run.asks, [])
    }

    // MARK: A decoder that is too slow

    /// Slower than the stream for good, by a sixth: it has to fall behind, and
    /// each time it does a key picture is needed. That is every few seconds, and
    /// no picture is older than what row 69 lets wait.
    func testADecoderThatIsTooSlowForGood() {
        let run = session(strip: 40 * Self.ms)
        run.run(until: 15_000 * Self.ms)
        XCTAssertEqual(run.allProblems, [])
        XCTAssertNil(run.failure?.failure)
        XCTAssertTrue((1...3).contains(run.asks.count), "\(run.asks.count) requests")
        XCTAssertEqual(Set(run.troubles), ["fellBehind"])
        let oldest = run.shown.map { $0.time - $0.picture.time }.max() ?? 0
        XCTAssertLessThan(oldest, 1_300 * Self.ms)
    }
}
