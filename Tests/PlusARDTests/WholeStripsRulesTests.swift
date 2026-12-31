import Foundation
import RemoteCore
import VideoToolbox
import XCTest
@testable import PlusARD

/// What goes on behind a loss (docs/protocol/ard.md 26.3, item 14): strips that
/// are made from each other as a Mac's are and say so, against a made-up Mac and
/// in simulated time.
final class WholeStripsRulesTests: XCTestCase {
    private final class Box: @unchecked Sendable { var value = Int.max }

    private static let ms = MediaRun.ms
    private static let second = MediaMac.second
    private static let film = Film.woven()
    /// The same with heads that nobody can read: nothing goes on behind a loss then.
    private static let unread = Film.made()

    /// Video from 200 ms on; a key picture comes 300 ms after it was asked for.
    private func session(_ film: Film = film, seed: UInt64 = 1, _ change: (inout MediaMac) -> Void = { _ in }) -> MediaRun {
        var mac = MediaMac(seed: seed, begin: MediaRun.begin + 200 * Self.ms)
        mac.film = film
        mac.answers = { _ in 300 * Self.ms }
        change(&mac)
        let run = MediaRun(mac: mac)
        run.offer()
        return run
    }

    /// These strips do not come: four numbers a picture.
    private static func losing(_ strips: Set<Int>) -> Road {
        Road { datagram, _ in
            guard case .strip(let picture, let place, _, _, _) = datagram.label else { return .arrives }
            return strips.contains(4 * picture + place) ? .lost : .arrives
        }
    }

    private func check(_ run: MediaRun, _ text: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(run.allProblems, [], text, file: file, line: line)
        XCTAssertEqual(run.needless, [], text, file: file, line: line)
        XCTAssertNil(run.failure?.failure, text, file: file, line: line)
        XCTAssertEqual(run.rules.counts.picturesPatched, run.patched.count, text, file: file, line: line)
        XCTAssertEqual(run.rules.counts.pictures, run.shown.count, text, file: file, line: line)
    }

    /// The number of the picture with which the film began again, the so many-th
    /// time.
    private func key(_ run: MediaRun, _ index: Int = 1) throws -> Int {
        let keys = run.mac.pictures.filter { picture in run.mac.film.groups.contains { $0.lowerBound == picture.picture } }
        return try XCTUnwrap(keys.count > index ? keys[index].number : nil)
    }

    /// Until this picture, what was shown has new rows exactly where the film says
    /// that nothing is missing; and one without any is not there.
    private func compare(_ run: MediaRun, without lost: Set<Int>, until key: Int, _ text: String = "",
                         file: StaticString = #filePath, line: UInt = #line) {
        let whole = run.mac.film.weave!.whole(without: lost)
        for number in 0..<key {
            let places = Set((0..<4).filter { whole.contains(4 * number + $0) })
            let shown = run.shown.first { $0.picture.number == number }
            XCTAssertEqual(shown?.places ?? [], places, "\(text) picture \(number)", file: file, line: line)
        }
        for shown in run.shown where shown.picture.number >= key {
            let there = (0..<4).filter { !run.mac.leavesOut(shown.picture.number, $0, inFilm: shown.picture.picture) }
            XCTAssertEqual(shown.places, Set(there), "\(text) picture \(shown.picture.number)", file: file, line: line)
        }
    }

    // MARK: Losses

    /// A strip of each place is lost: the others go on, pictures without a new
    /// strip are not shown, and one key picture is asked for and makes it good.
    func testALossInEachPlace() throws {
        for place in 0..<4 {
            for picture in 100..<105 {
                let text = "\(picture), \(place)"
                let run = session()
                run.road = Self.losing([4 * picture + place])
                run.run(until: 5 * Self.second)
                check(run, text)
                XCTAssertEqual(run.requests.count, 1, text)
                XCTAssertTrue(run.isUpToDate, text)
                let key = try key(run)
                XCTAssertGreaterThan(key, picture + 15, text)
                compare(run, without: [4 * picture + place], until: key, text)
                XCTAssertGreaterThan(run.patched.count, place < 2 ? 15 : 0, text)
                // Below the first place all others go on all the time.
                if place > 0 { XCTAssertEqual(run.shown.map(\.picture.number), Array(0..<run.shown.count), text) }
                XCTAssertEqual(run.waits.count, 0, text)
                XCTAssertEqual(run.rules.counts.picturesCut, 0, text)
                XCTAssertEqual(run.stats.last?.figures.picturesPatched, run.patched.count, text)
            }
        }
    }

    /// Two at a time, in one picture and in others, and the second while the key
    /// picture is on its way.
    func testTwoLosses() throws {
        for (first, second) in [(400, 402), (400, 403), (401, 407), (402, 403), (403, 409), (402, 422), (401, 440), (403, 436)] {
            let run = session()
            run.road = Self.losing([first, second])
            run.run(until: 5 * Self.second)
            check(run, "\(first), \(second)")
            XCTAssertTrue(run.isUpToDate)
            let key = try key(run)
            XCTAssertGreaterThan(4 * key, second)
            compare(run, without: [first, second], until: key, "\(first), \(second)")
            XCTAssertEqual(run.requests.count, 1, "\(first), \(second)")
        }
    }

    /// The key picture that was asked for is lost as well. What was whole goes on
    /// until then, nothing of the new group is shown before a key picture, and that
    /// is asked for again.
    func testALostKeyPicture() throws {
        let probe = session()
        probe.road = Self.losing([401])
        probe.run(until: 3 * Self.second)
        let lost = try key(probe)
        let run = session()
        run.road = Self.losing([401, 4 * lost])
        run.run(until: 6 * Self.second)
        check(run)
        XCTAssertEqual(try key(run), lost)
        XCTAssertGreaterThanOrEqual(run.requests.count, 2)
        let next = try key(run, 2)
        XCTAssertGreaterThan(next, lost + 5)
        XCTAssertEqual(run.shown.last { $0.picture.number < next }?.picture.number, lost - 1)
        compare(run, without: Set((4 * lost)..<(4 * next)).union([401]), until: next)
        XCTAssertTrue(run.isUpToDate)
    }

    /// In the first key picture: no picture is shown before one that is whole, for
    /// there are no old rows of this video. In the lower half that is the next one
    /// whose strip is made from the first place, in the upper half the key picture.
    func testALossInTheFirstPicture() throws {
        for place in 0..<4 {
            let run = session()
            run.road = Self.losing([place])
            run.run(until: 4 * Self.second)
            check(run, "\(place)")
            XCTAssertEqual(run.shown.first?.picture.number, place < 2 ? try key(run) : place, "\(place)")
            XCTAssertEqual(run.requests.count, 1)
            XCTAssertEqual(run.shown.first?.isFirst, true)
            XCTAssertEqual(run.shown.first?.places, [0, 1, 2, 3])
            XCTAssertEqual(run.patched, [])
        }
    }

    /// There are rows for every place before a picture lacks nothing. That is no first
    /// picture: it would end the wait for one (row 74).
    func testRowsOfAllPlacesAreNoFirstPicture() throws {
        for answers in [true, false] {
            var ends: [UInt64?] = []
            for film in [Film.made(pictures: 3_000, groups: 1), Film.woven(pictures: 3_000, groups: 1)] {
                let run = session(film) { if !answers { $0.answers = { _ in nil } } }
                // The lowest place comes again with picture 3, which lacks the second.
                run.road = Self.losing([3, 4 * 3 + 1])
                run.run(until: 15 * Self.second)
                XCTAssertEqual(run.allProblems, [])
                XCTAssertEqual(run.shown.first?.picture.number, answers ? try key(run) : nil)
                ends.append(run.failure?.time)
            }
            XCTAssertEqual(ends[0], ends[1])
            XCTAssertEqual(ends[0] == nil, answers)
        }
    }

    /// One head cannot be read. Without a loss nobody notices. Behind one in its
    /// place or another, it and what is made from it are not there.
    func testAHeadThatCannotBeRead() throws {
        var strips = Self.film.strips
        strips[4 * 98 + 1] = [[0x02, 1, 0x80, 0, 0, 0, 0, 0x5a] + [UInt8](repeating: 0x5a, count: 40)]
        var film = Film(EncodedStrips(width: 128, height: 32, sets: Array(strips[0].dropLast()),
                                      strips: strips.map { $0.filter { $0[0] >> 1 < 32 } }), picturesInGroup: 600)
        film.weave = Self.film.weave
        let quiet = session(film)
        quiet.run(until: 4 * Self.second)
        check(quiet)
        XCTAssertTrue(quiet.hasShownAll)

        let run = session(film)
        run.road = Self.losing([403])
        run.run(until: 5 * Self.second)
        check(run)
        XCTAssertEqual(run.requests.count, 1)
        // It was given, and so was all that is in front of the loss. Behind it its
        // place has old rows.
        let key = try key(run)
        let whole = Self.film.weave!.whole(without: [403, 4 * 98 + 1])
        XCTAssertEqual(run.shown.first { $0.picture.number == 100 }?.places, [0, 1, 2])
        for number in 101..<key {
            XCTAssertEqual(run.shown.first { $0.picture.number == number }?.places,
                           Set((0..<4).filter { whole.contains(4 * number + $0) }), "\(number)")
            XCTAssertFalse(whole.contains(4 * number + 1))
        }
    }

    /// A stream in which no head can be read: nothing goes on behind the loss. What
    /// came in front of it in the same picture is on the screen all the same.
    func testNothingCanBeRead() throws {
        let run = session(Self.unread)
        run.road = Self.losing([401])
        run.run(until: 5 * Self.second)
        check(run)
        XCTAssertEqual(run.requests.count, 1)
        XCTAssertEqual(run.patched.map(\.picture.number), [100])
        XCTAssertEqual(run.patched.first?.places, [0])
        let key = try key(run)
        XCTAssertEqual(run.shown.last { $0.picture.number < key }?.picture.number, 100)
        XCTAssertTrue(run.isUpToDate)
    }

    // MARK: Without a loss

    /// Without one nothing differs: the same strips in the same order at the same
    /// times, whether the heads can be read or not.
    func testWithoutALossNothingDiffers() {
        for leavesOut in [false, true] {
            // In the woven film the heads say which strips are left out.
            let isLeftOut: @Sendable (Int, Int) -> Bool = { leavesOut && $0 % 600 > 5 && ($0 / 7 + $1) % 3 == 0 }
            let runs = [Self.unread, Film.woven(leavesOut: isLeftOut)].map { film in
                let run = session(film) { $0.leavesOut = isLeftOut; $0.pieceBytes = 1_200 }
                run.road = Road { datagram, time in
                    // A few come late, but not too late.
                    if case .strip(let picture, let place, _, _, _) = datagram.label, picture > 2, (picture * 4 + place) % 23 == 0 {
                        return .late(20 * Self.ms)
                    }
                    return .arrives
                }
                run.run(until: 9 * Self.second)
                check(run, "\(leavesOut)")
                XCTAssertEqual(run.requests.count, 0)
                XCTAssertEqual(run.rules.counts.picturesPatched, 0)
                return run
            }
            XCTAssertGreaterThan(runs[0].decoded.count, leavesOut ? 1_300 : 2_000)
            XCTAssertEqual(runs[0].decoded.map(\.timeStamp).count, runs[1].decoded.map(\.timeStamp).count)
            XCTAssertEqual(runs[0].decoded.map(\.timeStamp).map { $0 &- runs[0].decoded[0].timeStamp },
                           runs[1].decoded.map(\.timeStamp).map { $0 &- runs[1].decoded[0].timeStamp })
            XCTAssertEqual(runs[0].shown.map(\.time), runs[1].shown.map(\.time))
            XCTAssertEqual(runs[0].shown.map(\.places), runs[1].shown.map(\.places))
            XCTAssertEqual(runs[0].rules.counts.picturesCut, runs[1].rules.counts.picturesCut)
            XCTAssertEqual(runs[0].rules.counts.picturesCut > 0, leavesOut)
        }
    }

    // MARK: Strips that the Mac leaves out

    /// A loss, and strips left out in the same picture and behind it. A picture
    /// counts as patched when a place of it is old because of the loss, and not
    /// when only the Mac left something out; and as cut only where nothing is lost.
    func testALossAndStripsThatWereLeftOut() throws {
        // Place 1 is lost, and place 2 is left out in the same picture and in
        // every third.
        let film = Film.woven(turns: { _, _ in false }) { picture, place in picture > 90 && picture % 3 == 1 && place == 2 }
        let run = session(film)
        run.road = Self.losing([401])
        run.run(until: 5 * Self.second)
        check(run)
        XCTAssertEqual(run.requests.count, 1)
        let key = try key(run)
        compare(run, without: [401], until: key)
        // All of them have an old place 1.
        XCTAssertEqual(run.patched.map(\.picture.number), Array(100..<key))
        // Before the loss, and behind the key picture.
        let cut = run.shown.filter { !($0.picture.number >= 100 && $0.picture.number < key) && $0.places.count < 4 }
        XCTAssertGreaterThan(cut.count, 3)
        XCTAssertEqual(run.rules.counts.picturesCut, cut.count)

        // One packet of a strip is lost, and the Mac leaves its place out right behind
        // it: those rows are old because of the loss all the same.
        let same = Film.woven(turns: { _, _ in false }) { picture, place in (101...110).contains(picture) && place == 3 }
        let third = session(same) { $0.pieceBytes = 30 }
        third.road = Road { datagram, _ in
            if case .strip(100, 3, 1, _, _) = datagram.label { .lost } else { .arrives }
        }
        third.run(until: 5 * Self.second)
        XCTAssertEqual(third.allProblems, [])
        XCTAssertEqual(third.requests.count, 1)
        XCTAssertEqual(third.shown.filter { !$0.places.contains(3) }.map(\.picture.number), Array(100..<(try self.key(third))))
        XCTAssertEqual(third.rules.counts.picturesPatched, try self.key(third) - 100)

        // The strip that is lost is one that nothing is made from any more, for the
        // next one of its place is made from the first: only its own picture has
        // old rows because of it. Then only the Mac leaves some out.
        let healed = Film.woven(turns: { picture, place in picture == 101 && place == 3 }) { picture, place in
            picture > 101 && picture % 3 == 1 && place == 2
        }
        let other = session(healed)
        other.road = Self.losing([403])
        other.run(until: 5 * Self.second)
        check(other)
        XCTAssertEqual(other.patched.map(\.picture.number), [100])
        XCTAssertEqual(other.requests.count, 1, "one is asked for all the same")
        let next = try self.key(other)
        let between = other.shown.filter { $0.picture.number > 101 && $0.picture.number < next }
        XCTAssertGreaterThan(between.filter { $0.places.count == 3 }.count, 4)
        XCTAssertEqual(other.rules.counts.picturesPatched, 1)
    }

    /// The key picture comes right behind a picture of which the Mac left the last
    /// place out, or one or two later. That one has no old rows because of the loss.
    func testAStripLeftOutRightInFrontOfTheKeyPicture() throws {
        let film = Film.woven(turns: { picture, place in picture == 101 && place == 2 }) { picture, place in
            picture % 3 == 1 && place == 3
        }
        var behind: Set<Int> = []
        for wait in stride(from: 290 as UInt64, through: 340, by: 10) {
            let run = session(film) { $0.answers = { _ in wait * Self.ms } }
            run.road = Self.losing([402])
            run.run(until: 5 * Self.second)
            check(run, "\(wait)")
            XCTAssertEqual(run.patched.map(\.picture.number), [100], "\(wait)")
            behind.insert(try key(run) % 3)
        }
        XCTAssertEqual(behind, [0, 1, 2])
    }

    // MARK: A decoder that does not go on

    /// The decoder refuses a strip that it got behind a loss. From then on nothing
    /// is given behind a loss, for the rest of the connection; and the key picture
    /// that was asked for makes this one good.
    func testADecoderThatRefuses() throws {
        let run = session()
        run.decoding = { picture, place in picture.number == 104 && place == 0 ? .fails : .decodes }
        run.road = Self.losing([401, 4 * 200 + 3])
        run.run(until: 7 * Self.second)
        check(run)
        XCTAssertEqual(run.waits.count, 1)
        XCTAssertEqual(run.waits.first?.trouble, .decoder(-12909))
        XCTAssertEqual(run.requests.count, 2)
        XCTAssertTrue(run.isUpToDate)
        XCTAssertEqual(run.patched.map(\.picture.number), Array(100..<104))
        let (first, second) = (try key(run, 1), try key(run, 2))
        XCTAssertGreaterThan(second, 200)
        let last = try XCTUnwrap(run.shown.last?.picture.number)
        let numbers = [0..<104, first..<200, second..<(last + 1)].flatMap(Array.init)
        XCTAssertEqual(run.shown.map(\.picture.number), numbers)
        // Another round of keys changes nothing of that.
        run.mac.restart(film: Self.film, seed: 5, at: run.now + 100 * Self.ms)
        run.offer(names: false)
        let lost = (run.mac.last?.number ?? 0) + 100
        run.road = Self.losing([4 * lost + 1])
        run.run(until: 12 * Self.second)
        check(run)
        XCTAssertEqual(run.patched.count, 4)
        XCTAssertFalse(run.shown.contains { $0.picture.number == lost })
        XCTAssertEqual(run.waits.count, 1)
    }

    /// The decoder takes the strips that it gets behind a loss and hands none of them
    /// out (25.4). It has them only by this rule, so they do not end the video any
    /// sooner: without a key picture it ends when it always did, and with a late one
    /// it goes on. Nor do they when it began with that before the loss, and never
    /// stops.
    func testADecoderThatHandsNothingOutBehindALoss() throws {
        let sets = CarriedStrips.small.sets
        let behind = 401..<6_000
        for (answer, withheld, end) in [(nil, behind, .stopped), (2_600, behind, nil), (700, behind, nil),
                                        (2_600, 240..<12_000, .unreadable)] as [(UInt64?, Range<Int>, MediaReceiver.Failure?)] {
            let films = [Film.made(pictures: 1_500, groups: 3, sets: sets), Film.woven(pictures: 1_500, groups: 3, room: 4, sets: sets)]
            let runs = films.map { film in
                let run = session(film) { $0.answers = { _ in answer.map { $0 * Self.ms } } }
                run.timed = TimedDecoder(strip: 8 * Self.ms)
                run.timed?.answer = {
                    withheld.contains(film.weave == nil ? $0.mark : $0.wovenMark) ? .withheld : ScriptedDecoder.pixels($0)
                }
                run.road = Self.losing([400])
                run.run(until: 14 * Self.second)
                XCTAssertEqual(run.allProblems, [])
                return run
            }
            let text = "\(answer ?? 0) ms, \(withheld)"
            XCTAssertGreaterThan(runs[1].decoded.count, runs[0].decoded.count + 40, text)
            XCTAssertEqual(runs[1].failure?.failure, end, text)
            XCTAssertEqual(runs[1].failure?.time, runs[0].failure?.time, text)
            XCTAssertEqual(runs[1].shown.map(\.picture.number), runs[0].shown.map(\.picture.number), text)
            XCTAssertEqual(runs[1].asks, runs[0].asks, text)
            XCTAssertEqual(runs[1].waits.count, 0, text)
            XCTAssertEqual(runs[1].patched, [], text)
            if end == nil { XCTAssertTrue(runs[1].isUpToDate, text) }
        }
    }

    /// The decoder says so only when the key picture has come already.
    func testARefusalThatIsHeardLate() throws {
        let run = session { $0.answers = { _ in 60 * Self.ms } }
        run.decoding = { picture, place in picture.number == 102 && place == 0 ? .fails : .decodes }
        run.decodingTime = 150 * Self.ms
        run.road = Self.losing([401, 4 * 200 + 3])
        run.run(until: 6 * Self.second)
        XCTAssertEqual(run.waits.count, 1)
        XCTAssertNil(run.failure?.failure)
        XCTAssertTrue(run.isUpToDate)
        XCTAssertFalse(run.shown.contains { $0.picture.number == 200 })
    }

    /// A decoder may say that it has failed in place of refusing the strip, and that
    /// counts as well. What it still has inside then is not shown, though it comes
    /// out: it is behind the refused one.
    func testWhatIsInsideTheDecoderAtARefusal() throws {
        for status in [kVTVideoDecoderBadDataErr, kVTVideoDecoderMalfunctionErr] {
            let run = session()
            run.decodingTime = 60 * Self.ms
            run.road = Self.losing([401, 4 * 250 + 3])
            // The pictures 100 to 104 have gone in together, when the loss was known.
            run.at(200 * Self.ms + 104 * Self.second / 60 + 5 * Self.ms) { $0.trouble(.decoder(status), about: $0.lastGiven) }
            run.run(until: 7 * Self.second)
            check(run, "\(status)")
            XCTAssertEqual(run.waits.map(\.trouble), [.decoder(status)])
            XCTAssertEqual(run.patched, [], "\(status)")
            let first = try key(run)
            XCTAssertEqual(run.shown.last { $0.picture.number < first }?.picture.number, 99, "\(status)")
            XCTAssertEqual(run.requests.count, 2, "\(status)")
            XCTAssertTrue(run.isUpToDate, "\(status)")
        }
    }

    /// A session that is gone, and errors of another kind for what was still inside:
    /// they come from the first, and say nothing of the strips either.
    func testErrorsThatFollowFromASessionThatIsGone() throws {
        let run = session()
        run.road = Self.losing([401, 4 * 250 + 3])
        run.at(200 * Self.ms + 104 * Self.second / 60 + 5 * Self.ms) {
            $0.trouble(.decoder(kVTInvalidSessionErr), about: $0.lastGiven)
            $0.trouble(.decoder(kVTVideoDecoderBadDataErr), about: $0.lastGiven)
        }
        run.run(until: 7 * Self.second)
        check(run)
        XCTAssertEqual(run.waits.count, 0)
        XCTAssertTrue(run.patched.contains { $0.picture.number == 250 })
        XCTAssertTrue(run.isUpToDate)
    }

    /// The decoder refuses a strip of the key picture that was asked for. That one
    /// followed no loss, and the strips behind it build on what was refused: none of
    /// them is given, another key picture is asked for, and the rule holds.
    func testAStripOfTheAnswerIsRefused() throws {
        for place in 0..<4 {
            let run = session()
            run.decoding = { picture, other in
                (101..<130).contains(picture.number) && picture.isKey && other == place ? .fails : .decodes
            }
            run.road = Self.losing([401, 4 * 250 + 3])
            run.run(until: 7 * Self.second)
            check(run, "\(place)")
            let (refused, next) = (try key(run, 1), try key(run, 2))
            XCTAssertLessThan(refused, 130)
            XCTAssertEqual(run.waits.count, 0, "\(place)")
            XCTAssertEqual(run.requests.count, 3, "\(place)")
            XCTAssertFalse(run.shown.contains { (refused..<next).contains($0.picture.number) }, "\(place)")
            XCTAssertTrue(run.patched.contains { $0.picture.number == 250 }, "\(place)")
            XCTAssertTrue(run.isUpToDate, "\(place)")
        }
    }

    /// Trouble that says nothing of the strip: the session is gone, for one that
    /// the system took away, or the client is behind. All that the decoder had is
    /// gone with it, so everything waits for the key picture; but the rule holds
    /// behind the next loss.
    func testOtherTroubleBehindALoss() throws {
        for trouble in [StripDecoder.Trouble.decoder(kVTInvalidSessionErr), .decoder(kVTVideoDecoderNotAvailableNowErr),
                        .decoder(kVTCouldNotFindVideoDecoderErr), .fellBehind, .sessionPause] {
            let run = session()
            run.road = Self.losing([401, 4 * 250 + 3])
            // Picture 104 is in the decoder.
            run.at(200 * Self.ms + 104 * Self.second / 60 + 5 * Self.ms) { $0.trouble(trouble, about: $0.lastGiven) }
            run.run(until: 7 * Self.second)
            XCTAssertEqual(run.waits.count, 0, "\(trouble)")
            XCTAssertNil(run.failure?.failure)
            XCTAssertTrue(run.isUpToDate)
            let patched = run.patched.map(\.picture.number)
            let first = try key(run)
            XCTAssertEqual(patched.filter { $0 < first }, Array(100...104), "\(trouble)")
            XCTAssertTrue(patched.contains(250), "\(trouble)")
        }
    }

    /// And an error in front of any loss: the strips behind it build on what is
    /// gone. That a strip could not be decoded says nothing of those behind a loss.
    func testAnErrorWithoutALoss() throws {
        let run = session()
        run.decoding = { picture, place in picture.number == 100 && place == 2 ? .fails : .decodes }
        run.road = Self.losing([4 * 200 + 3])
        run.run(until: 6 * Self.second)
        check(run)
        XCTAssertEqual(run.waits.count, 0)
        XCTAssertEqual(run.requests.count, 2)
        XCTAssertEqual(run.patched.first?.picture.number, 200)
        XCTAssertTrue(run.isUpToDate)
    }

    // MARK: Another round of keys

    /// The Mac shows another display, or takes the lower limit, right behind a loss
    /// or shortly before the new video has one. The old video's strips go on until
    /// then, and in the new one nothing is made from them.
    func testALossWhileTheVideoBeginsAnew() throws {
        for isForRate in [false, true] {
            for lost in [250, 256, 260] {
                for new in [nil, 1, 8] as [Int?] {
                    let text = "\(isForRate ? "rate" : "display"), \(lost), \(new ?? -1)"
                    let keys = MediaMac.Keys(seed: 99)
                    let run = session { $0.answers = { _ in 900 * Self.ms } }
                    // The offer behind picture 254, and what comes of it behind 266.
                    let begins = Box()
                    run.road = Road { datagram, _ in
                        guard case .strip(let picture, let place, _, _, _) = datagram.label else { return .arrives }
                        if picture == lost, place == 1 { return .lost }
                        guard let new, begins.value != .max else { return .arrives }
                        return picture == begins.value + new && place == 2 ? .lost : .arrives
                    }
                    let time = 200 * Self.ms + 254 * Self.second / 60 + Self.ms
                    run.at(time) { run in
                        if isForRate {
                            run.offerLowerRate(keys)
                        } else {
                            let round = MediaReceiver.Round(keys: keys.offered, size: RemotePixelSize(width: 128, height: 128), names: nil)
                            run.act { $0.rules.begin(round, at: $0.now, &$1) }
                            run.act { run, _ in run.rules.answered(at: run.now) }
                        }
                    }
                    run.at(time + 200 * Self.ms) { run in
                        begins.value = (run.mac.last?.number ?? 0) + 1
                        run.mac.restart(film: Self.film, seed: 77, at: run.now, keys: keys)
                    }
                    run.run(until: 9 * Self.second)
                    check(run, text)
                    XCTAssertTrue(run.isUpToDate, text)
                    XCTAssertEqual(run.shown.last?.picture.round, 1, text)
                    let whole = Self.film.weave!.whole(without: [4 * lost + 1])
                    let old = run.shown.filter { $0.picture.round == 0 }
                    for shown in old {
                        XCTAssertEqual(shown.places, Set((0..<4).filter { whole.contains(4 * shown.picture.number + $0) }), text)
                    }
                    // It goes on until the new one is here, if the offer does not end
                    // it.
                    if isForRate || lost == 250 { XCTAssertTrue(run.patched.contains { $0.picture.round == 0 }, text) }
                    // In the new one it is as in the old one.
                    let fresh = Self.film.weave!.whole(without: new.map { [4 * $0 + 2] } ?? [])
                    let key = run.mac.pictures.first { $0.round == 1 && $0.number > begins.value && $0.picture % 600 == 0 }?.number ?? .max
                    for shown in run.shown where shown.picture.round == 1 && shown.picture.number < key {
                        let number = shown.picture.number - begins.value
                        XCTAssertEqual(shown.places, Set((0..<4).filter { fresh.contains(4 * number + $0) }), "\(text) \(number)")
                    }
                    if new != nil { XCTAssertTrue(run.patched.contains { $0.picture.round == 1 }, text) }
                }
            }
        }
    }

    // MARK: The end

    /// No key picture comes. Pictures with old rows are shown all the time, and the
    /// video ends at the same moment as when nobody could read a head.
    func testTheEndComesAsSoonAsEver() throws {
        for isStill in [true, false] {
            var ends: [UInt64] = []
            var asks: [[UInt64]] = []
            for film in [Film.made(pictures: 3_000, groups: 1), Film.woven(pictures: 3_000, groups: 1)] {
                let run = session(film) {
                    $0.answers = { _ in nil }
                    if isStill { $0.standsStill = { $0 > MediaRun.begin + 3 * Self.second } }
                }
                run.road = Self.losing([401])
                run.run(until: 30 * Self.second)
                XCTAssertEqual(run.allProblems, [])
                let failure = try XCTUnwrap(run.failure)
                XCTAssertEqual(failure.failure, .stopped)
                ends.append(failure.time)
                asks.append(run.asks)
                XCTAssertEqual(run.lastWhole?.picture.number, 99)
                guard film.weave != nil else { continue }
                XCTAssertGreaterThan(run.patched.count, isStill ? 60 : 550)
                if !isStill { XCTAssertGreaterThan(try XCTUnwrap(run.shown.last).time, failure.time - 100 * Self.ms) }
            }
            XCTAssertEqual(ends[0], ends[1])
            XCTAssertEqual(asks[0], asks[1])
        }
    }

    /// Key pictures come and never a whole picture: each time one strip of the key
    /// picture is lost.
    func testKeyPicturesButNoWholePicture() throws {
        var ends: [UInt64] = []
        for film in [Film.made(pictures: 3_000, groups: 1), Film.woven(pictures: 3_000, groups: 1, turns: { _, _ in false })] {
            let run = session(film) { $0.goesOn = true }
            run.road = Road { datagram, time in
                guard case .strip(let picture, 3, _, _, let isKey) = datagram.label else { return .arrives }
                return picture == 100 || picture > 100 && isKey ? .lost : .arrives
            }
            run.run(until: 20 * Self.second)
            XCTAssertEqual(run.allProblems, [])
            let failure = try XCTUnwrap(run.failure)
            XCTAssertEqual(failure.failure, .stopped)
            ends.append(failure.time)
            XCTAssertEqual(run.lastWhole?.picture.number, 99)
            XCTAssertGreaterThan(run.rules.counts.keyPicturesCame, 5)
        }
        XCTAssertEqual(ends[0], ends[1])
    }
}
