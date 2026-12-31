import Foundation
import RemoteCore
import XCTest
@testable import PlusARD

/// What a session with video decides by itself (docs/protocol/ard.md 21.2,
/// 26.3, 27 and 29.4), against a made-up Mac and in simulated time.
final class MediaRulesTests: XCTestCase {
    private static let ms = MediaRun.ms
    private static let second = MediaMac.second

    /// A run whose Mac sends from 200 ms on, with an offer that was answered.
    private func session(seed: UInt64 = 1, limits: ARDLimits = .standard, names: Bool = true,
                     _ change: (inout MediaMac) -> Void = { _ in }) -> MediaRun {
        var mac = MediaMac(seed: seed, begin: MediaRun.begin + 200 * Self.ms)
        change(&mac)
        let run = MediaRun(mac: mac, limits: limits)
        run.offer(names: names)
        return run
    }

    /// Loses the packets that `isLost` names.
    private static func losing(_ isLost: @escaping @Sendable (MediaMac.Label) -> Bool) -> Road {
        Road { datagram, _ in isLost(datagram.label) ? .lost : .arrives }
    }

    private func check(_ run: MediaRun, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(run.allProblems, [], file: file, line: line)
        XCTAssertEqual(run.mac.misdirected, 0, file: file, line: line)
        XCTAssertEqual(run.needless, [], file: file, line: line)
        XCTAssertNil(run.failure?.failure, file: file, line: line)
    }

    // MARK: Nothing is wrong

    func testAQuietSessionShowsEveryPictureAndAsksForNothing() throws {
        let run = session()
        run.run(until: 10 * Self.second)
        check(run)
        XCTAssertTrue(run.hasShownAll)
        XCTAssertGreaterThan(run.shown.count, 580)
        XCTAssertEqual(run.shown.map(\.isFirst).filter { $0 }.count, 1)
        XCTAssertTrue(run.shown[0].isFirst)
        XCTAssertEqual(run.sizes, [RemotePixelSize(width: 128, height: 128)])
        XCTAssertEqual(run.requests.count, 0)
        XCTAssertEqual(run.firstPacketAt, MediaRun.begin + 202 * Self.ms)
        // A report on each flow with the first packet there, then one a
        // second, and nothing before.
        for flow in MediaChannel.allCases {
            let times = run.mac.heard.filter { $0.flow == flow }.map(\.time)
            XCTAssertEqual(times.count, 10, "\(flow)")
            XCTAssertLessThan(times[0], MediaRun.begin + 210 * Self.ms)
            for (one, next) in zip(times, times.dropFirst()) {
                XCTAssertGreaterThanOrEqual(next - one, Self.second)
                XCTAssertLessThan(next - one, Self.second + 20 * Self.ms)
            }
        }
        XCTAssertEqual(run.sent.count, 20)
        let counts = run.rules.counts
        XCTAssertEqual(counts.pictures, run.shown.count)
        XCTAssertEqual(counts.keyPicturesCame, 1)
        XCTAssertEqual([counts.lost, counts.refused, counts.repeated, counts.keyPicturesAsked], [0, 0, 0, 0])
        XCTAssertEqual(counts.reports, 18)
        XCTAssertEqual(counts.soundPackets, 490)
        // Two packets in each strip of the key picture, one in every other.
        XCTAssertEqual(counts.packets, 18 + 490 + 4 + 4 * run.shown.count)
    }

    /// 28.5: the sound goes on to its own rules once a picture has been on the
    /// screen, with the time it came and the number of its round.
    func testTheSoundBeginsWithTheFirstPicture() throws {
        let run = session()
        run.road = Self.losing { label in
            if case .strip(let number, _, _, _, _) = label { number < 60 } else { false }
        }
        run.at(4 * Self.second) { $0.mac.restart(film: $0.mac.film, seed: 9, at: $0.now); $0.offer() }
        run.run(until: 8 * Self.second)
        XCTAssertNil(run.failure?.failure)
        let shown = try XCTUnwrap(run.shown.first?.time)
        XCTAssertGreaterThan(shown, MediaRun.begin + Self.second)
        XCTAssertGreaterThan(run.rules.counts.soundPackets, run.sounds.count + 40, "the others are counted")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(run.sounds.first?.time), shown)
        XCTAssertLessThan(try XCTUnwrap(run.sounds.first?.time), shown + 40 * Self.ms)
        for sound in run.sounds { XCTAssertLessThanOrEqual(sound.arrival, sound.time) }
        XCTAssertEqual(Set(run.sounds.map(\.round)).count, 2)
        XCTAssertEqual(run.sounds.map(\.round), run.sounds.map(\.round).sorted())
    }

    /// The last report before the end names all four sources, and what the
    /// Mac sent.
    func testTheReportsSayWhatCame() throws {
        let run = session()
        run.road = Self.losing { label in
            if case .strip(100, 2, _, _, _) = label { true } else { false }
        }
        run.run(until: 5 * Self.second)
        check(run)
        let report = try XCTUnwrap(run.mac.heard.last { $0.flow == .picture })
        XCTAssertEqual(report.blocks.map { $0.source &- run.mac.firstSource }, [0, 1, 2, 3])
        XCTAssertEqual(report.blocks.map(\.lost), [0, 0, 1, 0])
        XCTAssertEqual(run.rules.counts.lost, 1)
        let sound = try XCTUnwrap(run.mac.heard.last { $0.flow == .sound })
        XCTAssertEqual(sound.blocks.map(\.source), [run.mac.soundSource])
    }

    /// A still screen is no fault for as long as anything comes, and with the
    /// sound off that is one report a second on each flow (29.4).
    func testAStillScreenIsLeftAlone() {
        for hasSound in [true, false] {
            let run = session { mac in
                mac.sendsSound = hasSound
                mac.standsStill = { $0 > MediaRun.begin + Self.second && $0 < MediaRun.begin + 60 * Self.second }
            }
            run.run(until: 62 * Self.second)
            check(run)
            XCTAssertEqual(run.requests.count, 0, "sound \(hasSound)")
            XCTAssertTrue(run.hasShownAll)
        }
    }

    /// Late within the wait of row 63, twice, and out of order: nothing is
    /// lost, so nothing is asked for.
    func testLatePacketsAndDoublesAreNoLoss() {
        let run = session()
        let random = Mutexed(SplitMix64Local(seed: 5))
        run.road = Road { _, time in
            // When the very first key picture comes behind two others, one is
            // asked for (23.3, item 7).
            guard time > MediaRun.begin + 300 * Self.ms else { return .arrives }
            let throwOf = random.next() % 10
            return throwOf < 3 ? .late(random.next() % (45 * Self.ms)) : throwOf < 5 ? .twice(random.next() % (90 * Self.ms)) : .arrives
        }
        // The film is over after ten seconds.
        run.run(until: 20 * Self.second)
        check(run)
        XCTAssertEqual(run.requests.count, 0)
        XCTAssertTrue(run.hasShownAll)
        XCTAssertGreaterThan(run.rules.counts.repeated, 500)
        XCTAssertEqual(run.rules.counts.lost, 0)
    }

    // MARK: Each kind of loss

    /// One loss, whatever it takes away: one request, and the picture comes
    /// back with its answer. Also when the screen stands still behind it.
    func testThePictureComesBackAfterEachKindOfLoss() {
        let lost = 100
        let kinds: [(String, @Sendable (MediaMac.Label) -> Bool)] = [
            ("the first packet of a strip", { if case .strip(lost, 0, 0, _, _) = $0 { true } else { false } }),
            ("one in the middle", { if case .strip(lost, 1, 1, _, _) = $0 { true } else { false } }),
            ("the last packet of a strip", { if case .strip(lost, 2, 2, _, _) = $0 { true } else { false } }),
            ("the last packet of the picture", { if case .strip(lost, 3, 2, _, _) = $0 { true } else { false } }),
            ("the top strip", { if case .strip(lost, 0, _, _, _) = $0 { true } else { false } }),
            ("the lowest strip", { if case .strip(lost, 3, _, _, _) = $0 { true } else { false } }),
            ("the whole picture", { if case .strip(lost, _, _, _, _) = $0 { true } else { false } }),
            ("five pictures", { if case .strip(lost - 4...lost, _, _, _, _) = $0 { true } else { false } }),
        ]
        let time = MediaRun.begin + 200 * Self.ms + UInt64(lost) * Self.second / 60 + Self.ms
        for (name, isLost) in kinds {
            for isStill in [false, true] {
                for wait in [40, 80, 250, 400, 600] as [UInt64] {
                    let run = session { mac in
                        mac.film = Film.made(pictures: 600, groups: 2, bytes: 250, keyBytes: 700)
                        mac.pieceBytes = 100
                        mac.answers = { _ in wait * Self.ms }
                        if isStill { mac.standsStill = { $0 > time } }
                    }
                    run.road = Self.losing(isLost)
                    run.run(until: 6 * Self.second)
                    let text = "\(name), \(isStill ? "still" : "moving"), \(wait) ms"
                    XCTAssertEqual(run.allProblems, [], text)
                    XCTAssertNil(run.failure?.failure, text)
                    XCTAssertEqual(run.requests.count, 1, text)
                    XCTAssertEqual(run.requests.first?.format, 1, text)
                    XCTAssertTrue(run.isUpToDate, text)
                    XCTAssertEqual(run.rules.counts.keyPicturesAsked, 1, text)
                    XCTAssertEqual(run.rules.counts.keyPicturesCame, 2, text)
                    guard let request = run.requests.first else { continue }
                    let asked = request.time - Int((time - MediaRun.begin) / Self.ms)
                    // Behind a hole 50 ms, behind a silence 200, and when
                    // nothing shows it, with the next report: at most a second
                    // later, and 200 ms more.
                    let isHidden = isStill && (name == "the whole picture" || name == "five pictures")
                    XCTAssertLessThan(asked, isHidden ? 1_250 : isStill ? 210 : 75, text)
                }
            }
        }
    }

    /// Everything of the first key picture is lost, or a part of it.
    func testTheFirstKeyPictureIsLost() {
        for place in 0...4 {
            for isStill in [false, true] {
                let run = session { mac in
                    if isStill { mac.standsStill = { _ in true } }
                }
                run.road = Self.losing { label in
                    guard case .strip(0, let its, _, _, _) = label else { return false }
                    return place == 4 || its == place
                }
                run.run(until: 4 * Self.second)
                let text = "strip \(place), \(isStill ? "still" : "moving")"
                XCTAssertEqual(run.allProblems, [], text)
                XCTAssertNil(run.failure?.failure, text)
                XCTAssertEqual(run.requests.count, 1, text)
                // Without a packet of the top strip nobody knows its source
                // before the Mac's first report.
                XCTAssertLessThanOrEqual(run.mac.misdirected, place == 0 ? 2 : 0, text)
                XCTAssertTrue(run.isUpToDate, text)
                XCTAssertEqual(run.shown.first?.isFirst, true, text)
            }
        }
    }

    /// The answer is lost as well: all of it, so that only time tells, or one
    /// packet, so that its hole does.
    func testTheAnswerIsLostToo() throws {
        let whole = session()
        whole.road = Self.losing { label in
            guard case .strip(let picture, _, _, _, let isKey) = label else { return false }
            return picture == 100 || isKey && picture > 100 && picture < 120
        }
        whole.run(until: 5 * Self.second)
        check(whole)
        XCTAssertTrue(whole.isUpToDate)
        guard whole.requests.count == 2 else { return XCTFail("\(whole.requests)") }
        // The strips behind the lost key picture have a hole in front of
        // them, but none of them says that it was the answer.
        XCTAssertGreaterThanOrEqual(whole.requests[1].time - whole.requests[0].time, 250)
        XCTAssertLessThan(whole.requests[1].time - whole.requests[0].time, 720)

        let part = session()
        part.road = Self.losing { label in
            guard case .strip(let picture, let place, _, _, let isKey) = label else { return false }
            return picture == 100 || isKey && picture > 100 && picture < 120 && place == 2
        }
        part.run(until: 5 * Self.second)
        check(part)
        XCTAssertTrue(part.isUpToDate)
        guard part.requests.count == 2 else { return XCTFail("\(part.requests)") }
        let apart = part.requests[1].time - part.requests[0].time
        XCTAssertGreaterThanOrEqual(apart, 250)
        XCTAssertLessThan(apart, 300)
    }

    /// Row 84: whatever is lost, never two requests within 250 ms; and row 92:
    /// a Mac that needs 620 ms gets no second one for the same loss.
    func testRequestsKeepTheirDistance() {
        for wait in stride(from: 20, through: 620, by: 60) {
            let run = session { mac in
                mac.answers = { _ in UInt64(wait) * Self.ms }
                mac.standsStill = { $0 > MediaRun.begin + 11 * Self.second }
            }
            run.road = Self.losing { label in
                guard case .strip(let picture, _, _, _, let isKey) = label else { return false }
                return !isKey && picture % 40 == 39
            }
            run.run(until: 13 * Self.second)
            check(run)
            XCTAssertGreaterThan(run.requests.count, 5)
            let times = run.requests.map(\.time)
            for (one, next) in zip(times, times.dropFirst()) { XCTAssertGreaterThanOrEqual(next - one, 249, "\(wait)") }
            // Every request had its key picture, and none got two.
            XCTAssertEqual(run.rules.counts.keyPicturesCame, 1 + times.count, "\(wait)")
        }
    }

    /// 26.3, item 3: the other form after a second, with one number for one
    /// command, and another once a key picture has come.
    func testTheOtherFormAfterASecond() {
        let run = session { mac in
            mac.standsStill = { $0 > MediaRun.begin + Self.second }
            mac.answers = { $0 == 4 || $0 == 9 ? 50 * Self.ms : nil }
        }
        run.road = Road { datagram, time in
            guard case .strip(_, 3, _, _, let isKey) = datagram.label else { return .arrives }
            let since = time - MediaRun.begin
            return since > 980 * Self.ms && since < Self.second || isKey && since > 6 * Self.second && since < 6_001 * Self.ms
                ? .lost : .arrives
        }
        run.run(until: 5 * Self.second)
        check(run)
        XCTAssertEqual(run.requests.map(\.format), [1, 1, 4, 4, 4])
        XCTAssertEqual(run.requests.map(\.number), [nil, nil, 0, 0, 0])
        XCTAssertTrue(run.isUpToDate)
        let times = run.requests.map(\.time)
        for (one, next) in zip(times, times.dropFirst()) { XCTAssertEqual(next - one, 700, accuracy: 2) }
        // A new need begins with the first form again, and a new number.
        run.at(6 * Self.second) { $0.mac.standsStill = { _ in false } }
        run.at(6_300 * Self.ms) { run in
            run.mac.standsStill = { _ in true }
            run.road.fate = { _, _ in .arrives }
        }
        run.at(6_283 * Self.ms) { $0.road.fate = { datagram, _ in
            if case .strip = datagram.label { .lost } else { .arrives }
        } }
        run.run(until: 14 * Self.second)
        check(run)
        XCTAssertEqual(run.requests.map(\.format), [1, 1, 4, 4, 4, 1, 1, 4, 4, 4])
        XCTAssertEqual(run.requests.suffix(3).map(\.number), [1, 1, 1])
        XCTAssertTrue(run.isUpToDate)
    }

    /// On a still screen the Mac is asked again and again, while the last whole
    /// picture stays. But a picture that stays for good with a hole in it is
    /// no video: after ten seconds of that Standard has its turn (row 97).
    func testAMacThatNeverAnswersIsAskedAgainOnAStillScreen() throws {
        let run = session { mac in
            mac.standsStill = { $0 > MediaRun.begin + Self.second }
            mac.answers = { _ in nil }
        }
        run.road = Road { datagram, time in
            guard case .strip(_, 1, _, _, _) = datagram.label else { return .arrives }
            return time > MediaRun.begin + 980 * Self.ms ? .lost : .arrives
        }
        run.mayBeMisled = true
        let (time, reason) = try XCTUnwrap(failure(run))
        XCTAssertEqual(reason, .stopped)
        XCTAssertEqual(run.requests.count, 15)
        XCTAssertEqual(time, (run.requests.first?.time ?? 0) + 10_000, accuracy: 5)
        XCTAssertEqual(run.needless, [])

        // An answer that comes late, but comes, begins the ten seconds anew,
        // although its key strip lacks a packet and nothing can be shown.
        let late = session { mac in
            mac.standsStill = { $0 > MediaRun.begin + Self.second }
            mac.answers = { $0 == 13 ? 40 * Self.ms : nil }
        }
        late.road = run.road
        late.mayBeMisled = true
        late.road.fate = { datagram, time in
            guard case .strip(_, let place, let piece, _, let isKey) = datagram.label else { return .arrives }
            return time > MediaRun.begin + 980 * Self.ms && (isKey ? place == 0 && piece == 1 : place == 1) ? .lost : .arrives
        }
        let (end, last) = try XCTUnwrap(failure(late, until: 25 * Self.second))
        XCTAssertEqual(last, .stopped)
        let answered = try XCTUnwrap(late.requests.dropFirst(13).first?.time)
        XCTAssertEqual(end, answered + 10_055, accuracy: 20)
    }

    /// An answer that begins late and takes its time is an answer all the
    /// same: while it comes in, nothing is asked for again (26.3, item 3).
    func testAnAnswerThatIsComingInIsWaitedFor() {
        let run = session { mac in
            mac.film = Film.made(pictures: 600, groups: 4, bytes: 90, keyBytes: 1_200)
            mac.pieceBytes = 100
            mac.standsStill = { $0 > MediaRun.begin + Self.second }
            mac.answers = { _ in 500 * Self.ms }
        }
        run.road = Road { datagram, time in
            guard case .strip(let picture, let place, let piece, _, let isKey) = datagram.label,
                  time > MediaRun.begin + Self.second / 2 else { return .arrives }
            return isKey ? .late(UInt64(piece) * 40 * Self.ms) : picture == 45 && place == 1 ? .lost : .arrives
        }
        run.run(until: 5 * Self.second)
        check(run)
        XCTAssertEqual(run.requests.count, 1)
        XCTAssertTrue(run.isUpToDate)
        // It did take longer than row 92 waits for one that does not come.
        XCTAssertGreaterThan((run.lastShown?.time ?? 0) - MediaRun.begin,
                             UInt64(run.requests.first?.time ?? 0) * Self.ms + 700 * Self.ms)
    }

    /// The same on a moving one, also when the Mac does answer and a part of
    /// each answer is lost: row 68's ten seconds, and it is the network that
    /// is at fault.
    func testAPictureThatIsNeverWholeEndsVideoOnAMovingScreen() throws {
        for answers in [false, true] {
            let run = session { mac in
                mac.film = Film.made(pictures: 3_000, groups: 4)
                if !answers { mac.answers = { _ in nil } }
            }
            run.road = Self.losing { label in
                guard case .strip(let picture, let place, _, _, let isKey) = label else { return false }
                return picture == 100 && place == 1 || picture > 100 && place == 2 && isKey
            }
            run.run(until: 20 * Self.second)
            XCTAssertEqual(run.allProblems, [])
            let failure = try XCTUnwrap(run.failure)
            XCTAssertEqual(failure.failure, .stopped)
            let lost = 200 + 100 * 1_000 / 60
            XCTAssertEqual(Int((failure.time - MediaRun.begin) / Self.ms), lost + 10_050, accuracy: 60)
        }
    }

    /// Seen at a real Mac: some packets are lost, and the request or its answer
    /// is lost as well, more than once. That lasts for seconds, and it is no
    /// reason to leave.
    func testABadMomentOfSomeSecondsEndsNothing() {
        let run = session { $0.film = Film.made(pictures: 3_000, groups: 4) }
        run.road = Self.losing { if case .strip(100, 1, _, _, _) = $0 { true } else { false } }
        run.back = Road { _, time in time < MediaRun.begin + 10 * Self.second ? .lost : .arrives }
        run.run(until: 13 * Self.second)
        check(run)
        XCTAssertTrue(run.isUpToDate)
        XCTAssertGreaterThan(run.rules.counts.keyPicturesAsked, 8)
    }

    // MARK: Names

    /// Without the offer's names nothing is asked for before the Mac's first
    /// report has told them, and everything after it (26.5).
    func testTheNamesAreLearnedFromTheMac() throws {
        let run = session(names: false)
        run.road = Self.losing { if case .strip(3, 1, _, _, _) = $0 { true } else { false } }
        run.run(until: 4 * Self.second)
        check(run)
        XCTAssertEqual(run.mac.strangers, 0)
        guard run.requests.count == 1 else { return XCTFail("\(run.requests)") }
        // The first report leaves the Mac 905 ms after its first packet.
        XCTAssertGreaterThan(run.requests[0].time, 1_105)
        XCTAssertLessThan(run.requests[0].time, 1_115)
        XCTAssertTrue(run.isUpToDate)
        XCTAssertGreaterThan(run.mac.heard.filter { $0.flow == .sound }.count, 1)
    }

    /// The Mac's word counts more than what somebody read in the offer.
    func testAWrongNameIsPutRight() {
        let run = session(names: false)
        let round = MediaReceiver.Round(keys: run.mac.keys.offered, size: RemotePixelSize(width: 128, height: 128),
                                        names: PerChannel { _ in 99 })
        run.act { $0.rules.begin(round, at: $0.now, &$1) }
        run.run(until: 4 * Self.second)
        XCTAssertNil(run.failure?.failure)
        XCTAssertEqual(run.mac.strangers, 2)
        XCTAssertGreaterThan(run.mac.heard.count, 4)
    }

    // MARK: The first words

    /// Section 21.2, item 4: only when nothing has come for a second, and
    /// then every two; on each flow by itself.
    func testAFlowIsOpenedFromOurSideWhenNothingComes() {
        var mac = MediaMac(begin: MediaRun.begin + 60 * Self.second)
        mac.sendsReports = false
        let run = MediaRun(mac: mac)
        run.offer()
        run.run(until: 4_900 * Self.ms)
        check(run)
        for flow in MediaChannel.allCases {
            XCTAssertEqual(run.sent.filter { $0.flow == flow }.map { ($0.time - MediaRun.begin) / Self.ms },
                           [1_000, 3_000], "\(flow)")
        }
        XCTAssertTrue(run.mac.heard.allSatisfy { $0.blocks.isEmpty && $0.request == nil })

        // The sound is off, and no report comes there: the picture's flow
        // stands on its own.
        let quiet = session {
            $0.sendsSound = false
            $0.sendsReports = false
        }
        quiet.run(until: 5_500 * Self.ms)
        check(quiet)
        XCTAssertEqual(quiet.sent.filter { $0.flow == .sound }.map { ($0.time - MediaRun.begin) / Self.ms },
                       [1_000, 3_000, 5_000])
        XCTAssertEqual(quiet.sent.filter { $0.flow == .picture }.count, 6)

        // The same when the picture was sooner than the answer.
        mac = MediaMac(begin: MediaRun.begin + 200 * Self.ms)
        mac.sendsSound = false
        mac.sendsReports = false
        let early = MediaRun(mac: mac)
        early.offer(isAnswered: false)
        early.at(700 * Self.ms) { $0.act { run, _ in run.rules.answered(at: run.now) } }
        early.run(until: 4_500 * Self.ms)
        check(early)
        XCTAssertEqual(early.sent.filter { $0.flow == .sound }.map { ($0.time - MediaRun.begin) / Self.ms },
                       [1_700, 3_700])
    }

    // MARK: The reasons of 29.4

    private func failure(_ run: MediaRun, until end: UInt64 = 20 * MediaMac.second) -> (ms: Int, MediaReceiver.Failure)? {
        run.run(until: end)
        XCTAssertEqual(run.allProblems, [])
        return run.failure.map { (Int(($0.time - MediaRun.begin) / Self.ms), $0.failure) }
    }

    func testNoAnswer() throws {
        let run = MediaRun(mac: MediaMac(begin: MediaRun.begin + 60 * Self.second))
        run.mac.sendsReports = false
        run.offer(isAnswered: false)
        let (time, reason) = try XCTUnwrap(failure(run))
        XCTAssertEqual(reason, .noAnswer)
        XCTAssertEqual(time, 10_000)
        XCTAssertEqual(run.sent.count, 0)
    }

    func testAnAnswerAndNoPacket() throws {
        let run = MediaRun(mac: MediaMac(begin: MediaRun.begin + 60 * Self.second))
        run.offer(isAnswered: false)
        run.at(700 * Self.ms) { $0.act { run, _ in run.rules.answered(at: run.now) } }
        let (time, reason) = try XCTUnwrap(failure(run))
        XCTAssertEqual(reason, .nothingCame)
        XCTAssertEqual(time, 10_700)
    }

    func testPacketsAndNoneValid() throws {
        // The Mac has other keys than the offer: a change of the protocol.
        let run = MediaRun(mac: MediaMac(begin: MediaRun.begin + 200 * Self.ms))
        let other = MediaMac.Keys(seed: 99).offered
        run.act { run, actions in
            run.rules.begin(MediaReceiver.Round(keys: other, size: RemotePixelSize(width: 128, height: 128)), at: run.now, &actions)
            run.rules.answered(at: run.now)
        }
        run.run(until: 20 * Self.second)
        XCTAssertEqual(run.problems, [])
        let (time, reason) = try XCTUnwrap(run.failure)
        XCTAssertEqual(time, MediaRun.begin + 10 * Self.second)
        guard case .noneValid(let count) = reason else { return XCTFail("\(reason)") }
        XCTAssertGreaterThan(count, 1_000)
        XCTAssertNil(run.firstPacketAt)
        XCTAssertEqual(run.rules.counts.packets, 0)
        XCTAssertEqual(run.rules.counts.keyPicturesAsked, 0)
    }

    func testPacketsAndNoPicture() throws {
        // A part of every key picture is lost: that is the network.
        let run = session()
        run.road = Self.losing { if case .strip(_, 2, _, _, true) = $0 { true } else { false } }
        let (time, reason) = try XCTUnwrap(failure(run))
        XCTAssertEqual(reason, .stopped)
        XCTAssertEqual(time, 10_202)
        XCTAssertGreaterThan(run.requests.count, 14)

        // Nothing is lost, and what comes has another form than the one we
        // know: that is not.
        for first in [0x60, 0x68] as [UInt8] {
            let other = session { $0.film = Film.unknown(first) }
            let (end, why) = try XCTUnwrap(failure(other))
            XCTAssertEqual(why, .noPicture, "\(first)")
            XCTAssertEqual(end, 10_202)
        }
    }

    /// A payload that nobody can read, and a packet that did not come: the
    /// network has its part in it, so it is not the format.
    func testNoPictureAndBothReasons() throws {
        let run = session { $0.film = Film.unknown(0x60) }
        run.road = Self.losing { $0 == .strip(picture: 5, place: 1, piece: 0, pieces: 1, isKey: false) }
        let (time, reason) = try XCTUnwrap(failure(run))
        XCTAssertEqual(run.road.lost, 1)
        XCTAssertEqual(reason, .stopped)
        XCTAssertEqual(time, 10_202)
    }

    func testAPictureAndThenSilence() throws {
        let run = session { mac in mac.isSilent = { $0 > MediaRun.begin + 3 * Self.second } }
        let (time, reason) = try XCTUnwrap(failure(run))
        XCTAssertEqual(reason, .stopped)
        // 2 seconds behind the second sign of life, which came at 6.5.
        XCTAssertEqual(time, 8_502, accuracy: 20)
        // The reports went on, and nobody was asked for anything: the last
        // picture was whole.
        XCTAssertEqual(run.requests.count, 0)
        XCTAssertEqual(run.mac.heard.last.map { Int(($0.time - MediaRun.begin) / Self.ms) } ?? 0, 8_210, accuracy: 60)
    }

    /// A silence that is shorter ends nothing: 4.2 seconds were seen.
    func testAShorterSilence() {
        let run = session { mac in
            mac.isSilent = { $0 > MediaRun.begin + 3 * Self.second && $0 < MediaRun.begin + 7_800 * Self.ms }
        }
        run.run(until: 12 * Self.second)
        check(run)
        XCTAssertTrue(run.isUpToDate)
    }

    /// Row 93: an app that was put to sleep finds an old clock. What it did
    /// not see is no silence.
    func testTimeInWhichNobodyListenedIsNoSilence() {
        let run = session()
        run.isAsleep = { $0 > MediaRun.begin + 2 * Self.second && $0 < MediaRun.begin + 40 * Self.second }
        // The sockets were full long ago, and nothing was kept.
        run.road = Road { _, time in
            time > MediaRun.begin + 2 * Self.second && time < MediaRun.begin + 40 * Self.second ? .lost : .arrives
        }
        run.run(until: 45 * Self.second)
        check(run)
        XCTAssertTrue(run.isUpToDate)
        XCTAssertLessThan(run.requests.count, 3)
    }

    /// The sockets keep what comes in a pause, the sound's small packets for
    /// much longer than the picture's, and all of it is read in a moment, one
    /// part after the other. It came at the times of the pause, and no wait
    /// goes by those.
    func testWhatWaitedDuringAPauseIsNoTime() {
        for isStill in [false, true] {
            let run = session { mac in
                if isStill { mac.standsStill = { $0 > MediaRun.begin + 16 * Self.second } }
            }
            run.readings = 64
            run.isAsleep = { $0 > MediaRun.begin + 3 * Self.second && $0 < MediaRun.begin + 18 * Self.second }
            run.road = Road { datagram, time in
                datagram.flow == .picture && time > MediaRun.begin + 4 * Self.second
                    && time < MediaRun.begin + 18 * Self.second ? .lost : .arrives
            }
            run.run(until: 23 * Self.second)
            check(run)
            XCTAssertTrue(run.isUpToDate, "still \(isStill)")
        }
    }

    /// The same with a loss at the beginning of the pause: the key picture
    /// that is asked for cannot be among what waited, so row 68 does not go by
    /// those times either.
    func testALossBeforeWhatWaitedDuringAPauseIsMadeGood() {
        let run = session()
        run.readings = 64
        run.isAsleep = { $0 > MediaRun.begin + 3 * Self.second && $0 < MediaRun.begin + 9 * Self.second }
        run.road = Self.losing { if case .strip(180, 1, _, _, _) = $0 { true } else { false } }
        run.run(until: 12 * Self.second)
        check(run)
        XCTAssertTrue(run.isUpToDate)
        // They do go by the times of what waited, all in one moment.
        XCTAssertGreaterThanOrEqual(run.requests.count, 1)
        XCTAssertLessThanOrEqual(run.requests.count, 6)
    }

    /// 29.4: the sound goes on, and it says nothing about the picture, whose own
    /// flow has died. On that one a report came every second, also from a
    /// still screen.
    func testThePicturesFlowDiesAlone() throws {
        for isStill in [false, true] {
            let run = session { mac in
                if isStill { mac.standsStill = { $0 > MediaRun.begin + 2 * Self.second } }
            }
            run.road = Road { datagram, time in
                datagram.flow == .picture && time > MediaRun.begin + 3 * Self.second ? .lost : .arrives
            }
            let (time, reason) = try XCTUnwrap(failure(run), "still \(isStill)")
            XCTAssertEqual(reason, .stopped)
            // The last report came at 2.1 seconds.
            XCTAssertEqual(time, isStill ? 12_107 : 12_987, accuracy: 25)
            XCTAssertEqual(run.requests.count, 0)
        }
    }

    /// Nine reports in a row are lost while the screen stands still, and the
    /// sound comes all the time: that ends nothing.
    func testALongSilenceOfThePicturesFlow() {
        let run = session { mac in mac.standsStill = { $0 > MediaRun.begin + 2 * Self.second && $0 < MediaRun.begin + 15 * Self.second } }
        run.road = Road { datagram, time in
            datagram.flow == .picture && time > MediaRun.begin + 2_500 * Self.ms && time < MediaRun.begin + 11_500 * Self.ms
                ? .lost : .arrives
        }
        run.run(until: 18 * Self.second)
        check(run)
        XCTAssertTrue(run.isUpToDate)
        XCTAssertEqual(run.requests.count, 0)
    }

    /// 22.5 and 29.4: the app was stopped and the Mac's screen moved on, for
    /// some seconds or for an hour. The numbers of the packets are far ahead
    /// then, at some distances so that they look like old ones, and video goes
    /// on all the same: behind a key picture, on a screen that moves and on
    /// one that stands still by now.
    func testThePictureComesBackAfterAPause() {
        for skipped in [1_025, 32_768, 40_000, 65_000, 65_535, 65_536, 65_537, 98_304, 4_100_000] {
            for isStill in [false, true] {
                let run = session { mac in
                    mac.film = Film.made(pictures: 600, groups: 8, bytes: 250, keyBytes: 700)
                    mac.pieceBytes = 100
                    if isStill { mac.standsStill = { $0 > MediaRun.begin + 2 * Self.second } }
                }
                run.at(3 * Self.second) { $0.skip(packets: skipped) }
                run.run(until: 8 * Self.second)
                let text = "\(skipped) packets, still \(isStill)"
                XCTAssertEqual(run.allProblems, [], text)
                XCTAssertEqual(run.needless, [], text)
                XCTAssertNil(run.failure?.failure, text)
                XCTAssertTrue(run.isUpToDate, text)
                XCTAssertGreaterThan(run.lastShown?.time ?? 0, MediaRun.begin + 3 * Self.second, text)
                XCTAssertLessThanOrEqual(run.requests.count, 3, text)
                XCTAssertGreaterThanOrEqual(run.requests.count, 1, text)
                // The four strips' own, and the few that came before their
                // numbers were understood.
                XCTAssertEqual(run.rules.counts.lost, 4 * skipped, accuracy: 20, text)

                // Whatever is lost now is found as ever: the client has not
                // lost count.
                let before = run.requests.count
                run.at(8 * Self.second) { $0.mac.standsStill = { $0 < MediaRun.begin + 9 * Self.second || $0 > MediaRun.begin + 9_500 * Self.ms } }
                run.at(9_490 * Self.ms) { $0.road.fate = { datagram, _ in
                    if case .strip(_, _, _, _, false) = datagram.label { .lost } else { .arrives }
                } }
                run.run(until: 13 * Self.second)
                XCTAssertEqual(run.requests.count, before + 1, text)
                XCTAssertTrue(run.isUpToDate, text)
                XCTAssertEqual(run.needless, [], text)
            }
        }
    }

    /// Too far for the search of 22.5: nothing of the picture is believed any
    /// more, but its reports are, so nobody could say that the flow is dead.
    /// The requests that bring nothing end video (row 97).
    func testAPauseThatIsTooLong() throws {
        let run = session()
        run.at(3 * Self.second) { $0.skip(packets: 4_300_000) }
        let (time, reason) = try XCTUnwrap(failure(run))
        XCTAssertEqual(reason, .stopped)
        // The next report but one, its 200 ms, and ten seconds.
        XCTAssertEqual(time, 13_310, accuracy: 20)
        XCTAssertEqual(run.requests.count, 15)
    }

    // MARK: The decoder

    /// It fails with a strip, says so, and nothing it makes before the next
    /// key picture is shown.
    func testADecoderThatFailsGetsAKeyPicture() {
        for isStill in [false, true] {
            let run = session { mac in
                if isStill { mac.standsStill = { $0 > MediaRun.begin + 200 * Self.ms + 100 * Self.second / 60 + Self.ms } }
            }
            run.decoding = { picture, place in picture.number == 100 && place == 2 ? .fails : .decodes }
            run.run(until: 5 * Self.second)
            check(run)
            XCTAssertEqual(run.requests.count, 1, "still \(isStill)")
            XCTAssertLessThan(run.requests.first?.time ?? 0, 200 + 1_667 + 20)
            XCTAssertTrue(run.isUpToDate)
            XCTAssertFalse(run.shown.contains { $0.picture.number >= 100 && $0.picture.number < 103 && !$0.picture.isKey })
        }
    }

    /// A slow decoder says that it had trouble when the key picture that
    /// makes it good is here already. That is no reason to ask again.
    func testTroubleFromBeforeTheKeyPictureIsNoReasonToAsk() {
        let run = session { $0.answers = { _ in 60 * Self.ms } }
        run.decodingTime = 150 * Self.ms
        run.road = Self.losing { if case .strip(100, 3, _, _, _) = $0 { true } else { false } }
        // What the decoder says about picture 100, whose lowest strip it
        // never got, comes with the next picture it finishes.
        run.at(200 * Self.ms + 1_667 * Self.ms + 200 * Self.ms) { $0.trouble(about: 100) }
        run.run(until: 5 * Self.second)
        check(run)
        XCTAssertEqual(run.requests.count, 1)
        XCTAssertTrue(run.isUpToDate)
    }

    /// From the decoder's trouble on, what it still has inside is not shown:
    /// not before the next key picture is given to it, and not after that.
    func testWhatIsInTheDecoderWhenItIsInTroubleIsNotShown() {
        let run = session { $0.answers = { _ in 60 * Self.ms } }
        run.decodingTime = 150 * Self.ms
        run.at(2 * Self.second) { $0.trouble(about: $0.mac.last!.number - 5) }
        run.run(until: 5 * Self.second)
        XCTAssertEqual(run.allProblems, [])
        XCTAssertEqual(run.requests.count, 1)
        XCTAssertTrue(run.isUpToDate)
        let behind = run.shown.first { $0.time > MediaRun.begin + 2 * Self.second }
        XCTAssertEqual(behind?.picture.isKey, true)
        // The key picture was in the decoder while others were still inside.
        XCTAssertLessThan((behind?.picture.time ?? .max) - MediaRun.begin, 2_150 * Self.ms)
    }

    /// While a loss is known, the decoder's trouble changes nothing: the
    /// pictures from before the loss that are still inside are good.
    func testTroubleDuringAKnownLossHidesNothing() {
        let run = session()
        run.decodingTime = 150 * Self.ms
        run.road = Self.losing { if case .strip(100, 1, _, _, _) = $0 { true } else { false } }
        // Picture 100 leaves at 1,867 ms. The next one shows the loss, and
        // the wait for the packet is over 50 ms later.
        run.at(1_945 * Self.ms) { run in
            XCTAssertEqual(run.rules.counts.keyPicturesAsked, 1)
            run.trouble(about: 97)
        }
        run.run(until: 5 * Self.second)
        check(run)
        XCTAssertEqual(run.requests.count, 1)
        XCTAssertEqual(Array(run.shown.prefix(100).map(\.picture.number)), Array(0..<100))
        XCTAssertTrue(run.isUpToDate)
    }

    /// Rows that the Mac has left out for too long are no loss (row 113). The
    /// decoder's word counts while a key picture is asked for because of them:
    /// that request is lost here, and the rows come back by themselves.
    func testTroubleWhileOldRowsAreAskedFor() {
        let run = session()
        run.mac.leavesOut = { (48...112).contains($0) && $1 == 2 }
        run.back = Road { _, time in time < MediaRun.begin + 2_100 * Self.ms ? .lost : .arrives }
        // Picture 108 is the 61st. It leaves at 2,000 ms, and what it lacks is
        // known when the next one is here.
        run.at(2_040 * Self.ms) { run in
            XCTAssertEqual(run.rules.counts.keyPicturesAsked, 1)
            run.trouble(about: 109)
        }
        run.run(until: 5 * Self.second)
        XCTAssertEqual(run.allProblems, [])
        XCTAssertNil(run.failure?.failure)
        XCTAssertEqual(run.requests.count, 1, "of two that were sent")
        XCTAssertTrue(run.isUpToDate)
        let next = run.shown.first { $0.time > MediaRun.begin + 2_040 * Self.ms }
        XCTAssertEqual(next?.picture.isKey, true, "nothing is shown from the trouble on")
    }

    /// But when it is about the key picture itself, another one is needed.
    func testAKeyPictureThatFailsIsAskedForAgain() {
        let run = session { mac in
            mac.standsStill = { $0 > MediaRun.begin + 2 * Self.second }
        }
        run.road = Road { datagram, time in
            guard case .strip(_, 3, _, _, _) = datagram.label else { return .arrives }
            return time > MediaRun.begin + 1_980 * Self.ms && time < MediaRun.begin + 2_001 * Self.ms ? .lost : .arrives
        }
        run.mayBeMisled = true
        run.decoding = { picture, _ in picture.isKey && picture.number > 0 && picture.number < 110 ? .fails : .decodes }
        run.run(until: 6 * Self.second)
        check(run)
        guard run.requests.count == 2 else { return XCTFail("\(run.requests)") }
        XCTAssertTrue(run.isUpToDate)
        XCTAssertEqual(run.requests[1].time - run.requests[0].time, 290, accuracy: 25)
    }

    /// A decoder that never answers: the session ends when it is known that
    /// nothing comes, and not before.
    func testADecoderThatIsGone() throws {
        let run = session()
        run.isDecoderGone = true
        let (time, reason) = try XCTUnwrap(failure(run))
        XCTAssertEqual(reason, .noPicture)
        XCTAssertEqual(time, 10_202)

        let later = session()
        later.at(2 * Self.second) { $0.isDecoderGone = true }
        // The strip decoder says so when too much waits (row 69), and ends
        // video itself long before this (`StripDecoderTests`).
        for tenth in 23..<140 { later.at(UInt64(tenth) * 100 * Self.ms) { $0.trouble(about: $0.lastGiven) } }
        let (end, second) = try XCTUnwrap(failure(later))
        XCTAssertEqual(second, .stopped)
        XCTAssertEqual(end, 12_300, accuracy: 60)
    }

    /// The pictures that a decoder has not answered for are remembered up to
    /// what it can hold (row 69), however long it is silent.
    func testPicturesInTheDecoderAreRememberedUpToABound() {
        var limits = ARDLimits.standard
        limits.firstVideoPictureWait = 600 * Self.second
        limits.stripsWaiting = 64
        let run = session(limits: limits)
        run.isDecoderGone = true
        for step in 1...50 {
            run.run(until: UInt64(step) * 100 * Self.ms)
            XCTAssertLessThanOrEqual(run.rules.picturesGiven, 72)
        }
        XCTAssertEqual(run.rules.picturesGiven, 72)
        check(run)
    }

    /// Behind the last action nothing changes and nothing is due, whoever has
    /// still something to say.
    func testNothingBehindTheEnd() throws {
        let run = session()
        run.decodingTime = 200 * Self.ms
        run.run(until: 2 * Self.second)
        let inside = try XCTUnwrap(run.mac.last)
        var actions: [MediaRules.Action] = []
        run.rules.fail(.flowEnded(.picture, .cancelled), &actions)
        XCTAssertEqual(actions.count, 1)
        XCTAssertNil(run.rules.deadline)
        let counts = run.rules.counts
        actions = []
        XCTAssertEqual(run.rules.decoded(inside.timeStamp, at: run.now, &actions), .drop)
        run.rules.decoderIsInTrouble(.fellBehind, about: inside.timeStamp, at: run.now, &actions)
        run.rules.displayChanges(true, at: run.now)
        run.rules.answered(at: run.now)
        for (_, datagram) in run.mac.send(until: run.now + Self.second) {
            run.rules.receive(FlowPacket(bytes: datagram.bytes, arrival: run.now), on: datagram.flow, at: run.now, &actions)
        }
        run.rules.pass(at: run.now + 60 * Self.second, readUntil: run.now + 60 * Self.second, &actions)
        run.rules.fail(.stopped, &actions)
        XCTAssertEqual(actions.count, 0)
        XCTAssertNil(run.rules.deadline)
        XCTAssertEqual(run.rules.counts, counts)
        XCTAssertEqual(run.rules.picturesGiven, 0)
    }

    // MARK: A new size

    private func resize(_ run: MediaRun, _ size: RemotePixelSize, seed: UInt64) {
        run.mac.restart(film: run.mac.film.weave == nil ? .long : run.mac.film, seed: seed, at: run.now + 110 * Self.ms)
        run.offer(names: false, size: size)
    }

    /// From the display request to the new picture: silence is no fault, the
    /// old video's losses are nobody's business, the decoder hears of the size
    /// right in front of the first new strip, and the names still hold.
    func testANewSize() throws {
        let run = session()
        run.at(2 * Self.second) { run in
            run.act { run, _ in run.rules.displayChanges(true, at: run.now) }
            run.mac.isSilent = { $0 < MediaRun.begin + 8 * Self.second }
        }
        // Lost just before: a request would be answered with nothing.
        run.road = Road { datagram, time in
            guard case .strip(_, 1, _, _, _) = datagram.label else { return .arrives }
            return time > MediaRun.begin + 1_980 * Self.ms && time < MediaRun.begin + 2 * Self.second ? .lost : .arrives
        }
        let size = RemotePixelSize(width: 128, height: 192)
        run.at(8 * Self.second) { [self] in resize($0, size, seed: 77) }
        run.run(until: 12 * Self.second)
        check(run)
        XCTAssertEqual(run.sizes, [RemotePixelSize(width: 128, height: 128), size])
        XCTAssertEqual(run.requests.count, 0)
        XCTAssertEqual(run.shown.filter(\.isFirst).map(\.picture.round), [0, 1])
        XCTAssertTrue(run.isUpToDate)
        XCTAssertEqual(run.mac.strangers, 0)
        // The reports' numbers went on under the new keys: the Mac would have
        // complained.
        XCTAssertGreaterThan(run.mac.heard.filter { $0.time > MediaRun.begin + 9 * Self.second }.count, 4)
    }

    /// The old video goes on until the new one is there, and none of its
    /// strips comes behind the new size, however late.
    func testTheOldVideoEndsWithTheFirstNewStrip() {
        for seed in 1...20 as ClosedRange<UInt64> {
            let run = session(seed: seed)
            run.road = Road { datagram, time in
                guard case .strip(let picture, _, _, _, _) = datagram.label else { return .arrives }
                // The last pictures of the old video come in the middle of
                // the new one.
                return time < MediaRun.begin + 2_100 * Self.ms && picture > 100 && picture % 3 == 0 ? .late(48 * Self.ms) : .arrives
            }
            run.at(2 * Self.second) { [self] run in
                run.act { run, _ in run.rules.displayChanges(true, at: run.now) }
                resize(run, RemotePixelSize(width: 128, height: 192), seed: seed + 100)
            }
            run.run(until: 4 * Self.second)
            check(run)
            XCTAssertEqual(run.sizes.count, 2)
            XCTAssertEqual(run.requests.count, 0, "seed \(seed), \(run.requests)")
            XCTAssertTrue(run.isUpToDate)
            XCTAssertEqual(run.shown.filter(\.isFirst).count, 2)
        }
    }

    /// The Mac needs a second to begin with the new keys. Until then the old
    /// video is shown, and the reports go out under the keys the Mac has; from
    /// its first new packet on under the new ones. And once the first new strip
    /// has gone to the decoder, nothing under the old keys is believed.
    func testBothSetsOfKeysHaveTheirTime() {
        let run = session()
        let old = PerChannel { PacketMaker(mediaKey: run.mac.keys.down[$0]) }
        let new = MediaMac.Keys(seed: 99)
        let source = run.mac.firstSource
        /// A report of the old video, far ahead of all others.
        func late(_ number: UInt32, _ flow: MediaChannel, _ run: MediaRun) -> Bool {
            let sender = PacketMaker.bytes(UInt64(flow == .picture ? source : run.mac.soundSource), 4)
            let bytes = old[flow].report([0x80, 200, 0, 6] + sender + [UInt8](repeating: 0, count: 20), number: number)
            let before = run.rules.counts
            run.act { $0.rules.receive(FlowPacket(bytes: bytes, arrival: $0.now), on: flow, at: run.now, &$1) }
            let after = run.rules.counts
            XCTAssertEqual(after.reports + after.refused, before.reports + before.refused + 1)
            return after.reports > before.reports
        }
        run.at(2 * Self.second) { run in
            let round = MediaReceiver.Round(keys: new.offered, size: RemotePixelSize(width: 128, height: 192), names: nil)
            run.act { $0.rules.begin(round, at: $0.now, &$1) }
        }
        run.at(2_900 * Self.ms) { run in
            XCTAssertTrue(run.isUpToDate)
            XCTAssertEqual(run.shown.count, run.due.last.map { $0.number + 1 })
            for flow in MediaChannel.allCases { XCTAssertTrue(late(1_000, flow, run)) }
        }
        run.at(3 * Self.second) { $0.mac.restart(film: .long, seed: 77, at: $0.now, keys: new) }
        run.at(3_500 * Self.ms) { run in
            XCTAssertEqual(run.shown.filter(\.isFirst).count, 2)
            for flow in MediaChannel.allCases { XCTAssertFalse(late(1_001, flow, run)) }
        }
        run.run(until: 6 * Self.second)
        check(run)
        XCTAssertEqual(run.requests.count, 0)
        XCTAssertTrue(run.isUpToDate)
        // A report that was under way when the Mac began anew.
        XCTAssertTrue(run.mac.underOldKeys.allSatisfy { $0 < MediaRun.begin + 3_030 * Self.ms }, "\(run.mac.underOldKeys)")
        XCTAssertGreaterThanOrEqual(run.mac.heard.filter { $0.time > MediaRun.begin + 3_030 * Self.ms }.count, 4)
    }

    /// The new offer names us in another way, and a report of the old video,
    /// which still has the old names, comes behind it. The key picture is
    /// asked for under the new one.
    func testANewSizeWithNewNames() {
        let run = session()
        let names = PerChannel<UInt32> { $0 == .picture ? 0x1111 : 0x2222 }
        run.at(2_110 * Self.ms) { run in
            run.act { run, _ in run.rules.displayChanges(true, at: run.now) }
            run.mac.restart(film: .long, seed: 77, at: run.now + 60 * Self.ms, names: names)
            let round = MediaReceiver.Round(keys: run.mac.keys.offered, size: RemotePixelSize(width: 128, height: 192),
                                            names: names)
            run.act { $0.rules.begin(round, at: $0.now, &$1) }
        }
        run.road = Road { datagram, time in
            switch datagram.label {
            // The Mac's reports leave at 1,105 ms, 2,105 ms and so on.
            case .report(2): .late(50 * Self.ms)
            case .strip(_, 2, _, _, true): time > MediaRun.begin + Self.second && time < MediaRun.begin + 2_300 * Self.ms
                ? .lost : .arrives
            default: .arrives
            }
        }
        run.run(until: 5 * Self.second)
        check(run)
        XCTAssertEqual(run.mac.strangers, 0)
        XCTAssertEqual(run.requests.count, 1)
        XCTAssertTrue(run.isUpToDate)
        XCTAssertEqual(run.shown.filter(\.isFirst).count, 2)
    }

    /// Without its first strip nothing of the new video has gone to the
    /// decoder, and the old round is still there. The request goes out under
    /// the new keys all the same: the Mac has begun to use them.
    func testANewSizeWithItsKeyPictureLost() {
        for lost in [0, 2] {
            let run = session()
            run.at(2 * Self.second) { [self] run in
                run.act { run, _ in run.rules.displayChanges(true, at: run.now) }
                resize(run, RemotePixelSize(width: 128, height: 192), seed: 77)
            }
            run.road = Road { datagram, time in
                guard case .strip(_, lost, _, _, true) = datagram.label else { return .arrives }
                return time > MediaRun.begin + 2 * Self.second && time < MediaRun.begin + 2_200 * Self.ms ? .lost : .arrives
            }
            run.run(until: 5 * Self.second)
            check(run)
            XCTAssertEqual(run.requests.count, 1, "\(lost)")
            XCTAssertTrue(run.isUpToDate, "\(lost)")
            XCTAssertEqual(run.shown.filter(\.isFirst).count, 2, "\(lost)")
            XCTAssertTrue(run.mac.underOldKeys.allSatisfy { $0 < MediaRun.begin + 2_115 * Self.ms }, "\(run.mac.underOldKeys)")
        }
    }

    /// Row 74.
    func testANewSizeThatNeverShows() throws {
        let run = session()
        run.at(2 * Self.second) { [self] run in
            run.act { run, _ in run.rules.displayChanges(true, at: run.now) }
            resize(run, RemotePixelSize(width: 128, height: 192), seed: 77)
        }
        run.road = Road { datagram, time in
            guard case .strip(_, 2, _, _, _) = datagram.label else { return .arrives }
            return time > MediaRun.begin + 2_050 * Self.ms ? .lost : .arrives
        }
        let (time, reason) = try XCTUnwrap(failure(run))
        XCTAssertEqual(reason, .stopped, "a strip of it never came")
        XCTAssertEqual(time, 12_000, accuracy: 2)

        let whole = session()
        whole.at(2 * Self.second) { [self] run in
            run.act { run, _ in run.rules.displayChanges(true, at: run.now) }
            resize(run, RemotePixelSize(width: 128, height: 192), seed: 77)
            run.isDecoderGone = true
        }
        let (end, why) = try XCTUnwrap(failure(whole))
        XCTAssertEqual(why, .newSizeNotShown)
        XCTAssertEqual(end, 12_000, accuracy: 2)
    }

    /// The display was asked for and stayed: the old video is watched again.
    func testADisplayThatStays() throws {
        let run = session()
        run.at(2 * Self.second) { run in
            run.act { run, _ in run.rules.displayChanges(true, at: run.now) }
            run.mac.isSilent = { $0 > MediaRun.begin + 2 * Self.second }
        }
        run.at(9 * Self.second) { $0.act { run, _ in run.rules.displayChanges(false, at: run.now) } }
        let (time, reason) = try XCTUnwrap(failure(run))
        XCTAssertEqual(reason, .stopped)
        XCTAssertEqual(time, 14_000, accuracy: 2)
    }

    /// Row 59: a third round waits until the second one's size has been read
    /// and shown.
    func testAThirdRoundWaits() {
        let run = session()
        // The second round's first picture stays in the decoder for long.
        run.at(1_900 * Self.ms) { $0.decodingTime = 400 * Self.ms }
        let sizes = [192, 256, 320].map { RemotePixelSize(width: 128, height: $0) }
        run.at(2 * Self.second) { [self] in resize($0, sizes[0], seed: 77) }
        run.at(2_300 * Self.ms) { run in
            XCTAssertEqual(run.sizes.count, 2)
            XCTAssertEqual(run.shown.filter(\.isFirst).count, 1)
        }
        // Two more: the last one wins.
        run.at(2_301 * Self.ms) { [self] in resize($0, sizes[1], seed: 78) }
        run.at(2_302 * Self.ms) { [self] in resize($0, sizes[2], seed: 79) }
        run.at(2_450 * Self.ms) { run in
            XCTAssertEqual(run.sizes.count, 2)
            run.decodingTime = 5 * Self.ms
        }
        run.run(until: 8 * Self.second)
        XCTAssertEqual(run.allProblems, [])
        XCTAssertNil(run.failure?.failure)
        // What came of the last one while it waited was refused, its key
        // picture too, so another one was asked for.
        XCTAssertEqual(run.requests.count, 1)
        XCTAssertEqual(run.sizes, [RemotePixelSize(width: 128, height: 128), sizes[0], sizes[2]])
        XCTAssertTrue(run.isUpToDate)
        XCTAssertEqual(run.shown.filter(\.isFirst).count, 3)
    }

    /// The decoder has a part of a key picture, and then the display falls
    /// asleep. On waking the Mac has ended that video, so the offer for the same
    /// size waits for nothing: no picture of the one before it comes any more.
    func testAnOfferForTheSameSizeDoesNotWait() {
        for isFirst in [true, false] {
            for asleep in [2, 30] as [UInt64] {
                let text = "the first offer \(isFirst), asleep for \(asleep) s"
                let run = session()
                let size = RemotePixelSize(width: 128, height: 128)
                // The key picture that is not whole is the one of this moment.
                let begin: UInt64 = isFirst ? 0 : 5 * Self.second
                if !isFirst { run.at(begin) { [self] in resize($0, size, seed: 77) } }
                run.road = Road { datagram, time in
                    guard case .strip(_, 2, _, _, _) = datagram.label else { return .arrives }
                    return time > MediaRun.begin + begin && time < MediaRun.begin + begin + Self.second ? .lost : .arrives
                }
                run.at(begin + 400 * Self.ms) { run in
                    XCTAssertEqual(run.sizes.count, isFirst ? 1 : 2, "the decoder has heard of it: \(text)")
                    run.mac.isSilent = { _ in true }
                    run.act { run, _ in run.rules.displayChanges(true, at: run.now) }
                }
                let offer = begin + asleep * Self.second
                run.at(offer) { [self] run in
                    run.mac.isSilent = { _ in false }
                    resize(run, size, seed: 78)
                }
                run.run(until: offer + 5 * Self.second)
                check(run)
                XCTAssertTrue(run.isUpToDate, text)
                XCTAssertEqual(run.shown.last?.picture.round, isFirst ? 1 : 2, text)
                XCTAssertEqual(run.shown.filter(\.isFirst).count, isFirst ? 1 : 2, text)
            }
        }
    }

    /// A round of which the decoder has heard nothing makes room at once.
    func testARoundThatNeverBeganIsReplaced() {
        let run = session()
        run.at(2 * Self.second) { [self] run in
            run.mac.isSilent = { _ in true }
            resize(run, RemotePixelSize(width: 128, height: 192), seed: 77)
        }
        run.at(4 * Self.second) { [self] run in
            let replaced = PacketMaker(mediaKey: run.mac.keys.down.picture)
            run.mac.isSilent = { _ in false }
            resize(run, RemotePixelSize(width: 128, height: 256), seed: 78)
            // Its keys are gone: nobody will send anything under them.
            let refused = run.rules.counts.refused
            let bytes = replaced.report([0x80, 200, 0, 6] + [UInt8](repeating: 1, count: 24), number: 1)
            run.act { $0.rules.receive(FlowPacket(bytes: bytes, arrival: $0.now), on: .picture, at: run.now, &$1) }
            XCTAssertEqual(run.rules.counts.refused, refused + 1)
        }
        run.run(until: 6 * Self.second)
        check(run)
        XCTAssertEqual(run.sizes.map(\.height), [128, 256])
        XCTAssertTrue(run.isUpToDate)
    }

    // MARK: All of it together

    /// Each case once with strips of which each is made from the one before it, and
    /// once with strips that are made as a Mac's are and say so.
    private func eachOfBothFilms(_ target: String, _ body: (inout SplitMix64Local, _ isWoven: Bool, String) -> Void) {
        MediaFuzzTests.each(target, share: 30) { random, name in
            for isWoven in [false, true] {
                var random = random
                body(&random, isWoven, "\(name)\(isWoven ? " woven" : "")")
            }
        }
    }

    /// Fifteen seconds of anything: single losses and bursts, late packets and
    /// doubles, still screens and short silences, a decoder that fails, lost
    /// requests, answers after 40 to 600 ms, a new size. For three more
    /// seconds nothing goes wrong. The model of the decoder watches that it
    /// is never given a strip it cannot decode, the run that no request goes
    /// out without a reason, and the Mac every datagram.
    func testRandomSessions() {
        var ended = 0
        var asked = 0
        eachOfBothFilms("session") { random, isWoven, name in
            let end = 15 * Self.second
            let stops = (0..<4).map { _ -> Range<UInt64> in
                let from = MediaRun.begin + random.next() % end
                return from..<(from + random.next() % (3 * Self.second))
            }
            let silence = MediaRun.begin + random.next() % end
            let waits = (0..<200).map { _ in (40 + random.next() % 560) * Self.ms }
            let run = session(seed: random.next(), names: random.next() % 2 == 0) { mac in
                mac.film = isWoven ? Film.woven(pictures: 300, groups: 3, bytes: 250, keyBytes: 900)
                    : Film.made(pictures: 300, groups: 3, bytes: 250, keyBytes: 900)
                mac.pieceBytes = 110
                mac.standsStill = { time in stops.contains { $0.contains(time) } }
                mac.isSilent = { $0 > silence && $0 < silence + 800 * Self.ms }
                mac.answers = { waits[$0 % 200] }
            }
            let dice = Mutexed(random)
            let losses = random.next() % 30
            let burst = Mutexed(random)
            var bursts = [(UInt64, UInt64)]()
            for _ in 0..<3 {
                let from = MediaRun.begin + burst.next() % end
                bursts.append((from, from + burst.next() % (200 * Self.ms)))
            }
            let holes = bursts
            run.road = Road { _, time in
                guard time < MediaRun.begin + end, time > MediaRun.begin + 300 * Self.ms else { return .arrives }
                if holes.contains(where: { time >= $0.0 && time < $0.1 }), dice.next() % 3 > 0 { return .lost }
                let throwOf = dice.next() % 10_000
                return throwOf < losses ? .lost : throwOf < 300 ? .late(dice.next() % (40 * Self.ms))
                    : throwOf < 400 ? .twice(dice.next() % (300 * Self.ms)) : .arrives
            }
            // A burst may take whole strips of one source, and nothing shows
            // that before the source goes on.
            run.mayBeMisled = true
            run.back = Road { _, time in
                time < MediaRun.begin + end && dice.next() % 20 == 0 ? .lost : .late(dice.next() % (20 * Self.ms))
            }
            let bad = Set((0..<2).map { _ in Int(random.next() % 900) })
            run.decoding = { picture, place in
                bad.contains(picture.number) && place == 1 && picture.time < MediaRun.begin + end ? .fails : .decodes
            }
            if random.next() % 2 == 0 {
                run.at(random.next() % end) { [self] run in
                    run.act { run, _ in run.rules.displayChanges(true, at: run.now) }
                    resize(run, RemotePixelSize(width: 128, height: 192), seed: 1_000)
                }
            }
            run.run(until: end + 3 * Self.second)

            XCTAssertEqual(run.allProblems, [], name)
            XCTAssertEqual(run.needless, [], name)
            let times = run.requests.map(\.time)
            for (one, next) in zip(times, times.dropFirst()) { XCTAssertGreaterThanOrEqual(next - one, 229, name) }
            asked += times.count
            if let (time, reason) = run.failure {
                // Only when nothing could be shown for ten seconds.
                ended += 1
                XCTAssertTrue([.stopped, .newSizeNotShown].contains(reason), "\(name): \(reason)")
                XCTAssertGreaterThan(time - (run.lastWhole?.time ?? 0), 10 * Self.second, name)
            } else {
                XCTAssertTrue(run.isUpToDate, "\(name): \(run.lastShown?.picture.number ?? -1) of \(run.due.last?.number ?? -1), \(run.requests)")
            }
        }
        print("media-sessions: \(asked) requests, \(ended) ended for want of a picture")
    }

    /// Fifteen seconds of a Mac that leaves strips out, one or some of them for
    /// up to forty pictures, key pictures too. Where nothing is lost, nothing is
    /// asked for and every picture is shown from the first one on for which
    /// there are rows. Where something is, all is well three seconds later.
    func testRandomSessionsOfAMacThatLeavesStripsOut() {
        eachOfBothFilms("cut") { random, isWoven, name in
            let end = 15 * Self.second
            var cuts = [(pictures: Range<Int>, places: UInt64)]()
            for _ in 0..<12 {
                let first = Int(random.next() % 900)
                cuts.append((first..<(first + 1 + Int(random.next() % 40)), 1 + random.next() % 15))
            }
            let left = cuts
            // In a row the same strip stays under row 113's number.
            let isLeftOut: @Sendable (Int, Int) -> Bool = { picture, place in
                picture < 900 && picture % 50 != 0 && left.contains { $0.pictures.contains(picture) && $0.places >> UInt64(place) & 1 == 1 }
                    // A picture of which nothing comes at all is none.
                    && !(0..<4).allSatisfy { place in left.contains { $0.pictures.contains(picture) && $0.places >> UInt64(place) & 1 == 1 } }
            }
            let run = session(seed: random.next(), names: true) { mac in
                mac.film = isWoven ? Film.woven(pictures: 300, groups: 3, bytes: 250, keyBytes: 900, leavesOut: isLeftOut)
                    : Film.made(pictures: 300, groups: 3, bytes: 250, keyBytes: 900)
                mac.pieceBytes = 110
                mac.goesOn = true
                mac.leavesOut = isLeftOut
            }
            let isLossy = random.next() % 2 == 0
            let dice = Mutexed(random)
            if isLossy {
                run.mayBeMisled = true
                run.road = Road { _, time in
                    guard time < MediaRun.begin + end, time > MediaRun.begin + 300 * Self.ms else { return .arrives }
                    let throwOf = dice.next() % 10_000
                    return throwOf < 15 ? .lost : throwOf < 300 ? .late(dice.next() % (40 * Self.ms)) : .arrives
                }
            } else {
                // Not the first packets of all, in front of which nothing is
                // known.
                run.road = Road { _, time in
                    time > MediaRun.begin + 300 * Self.ms && dice.next() % 100 < 2 ? .late(dice.next() % (8 * Self.ms)) : .arrives
                }
            }
            run.run(until: end + 3 * Self.second)
            XCTAssertEqual(run.allProblems, [], name)
            XCTAssertNil(run.failure?.failure, name)
            // What the heads of a film say of strips that are left out holds in each
            // round of it, so there is no end of them, and the wait for one goes on.
            let behind = (run.due.last?.number ?? -1) - (run.lastShown?.picture.number ?? -1)
            XCTAssertLessThan(behind, isWoven ? 4 : 1, "\(name): \(run.requests)")
            guard !isLossy else { return }
            XCTAssertEqual(run.requests.count, 0, name)
            let shown = run.shown.map(\.picture.number)
            XCTAssertEqual(shown, Array((shown.first ?? 0)...(shown.last ?? 0)), name)
        }
    }

    // MARK: Nonsense, keys and memory

    /// Whatever anybody sends to the two ports changes nothing but a count.
    func testGarbageBetweenThePackets() {
        MediaFuzzTests.each("receiver", share: 15) { random, name in
            let run = MediaRun(mac: MediaMac(seed: random.next(), begin: MediaRun.begin + 200 * Self.ms))
            run.offer()
            let foreign = MediaMac.Keys(seed: random.next())
            let maker = PacketMaker(mediaKey: foreign.down.picture)
            for step in 0..<400 {
                let flow: MediaChannel = random.next() % 2 == 0 ? .picture : .sound
                var bytes = (0..<Int(random.next() % 200)).map { _ in UInt8(truncatingIfNeeded: random.next()) }
                switch random.next() % 4 {
                case 0: break
                case 1 where bytes.count > 1: bytes[0] = 0x80; bytes[1] = [100, 101, 200, 201, 228][Int(random.next() % 5)]
                case 2: bytes = maker.media(PacketMaker.header(source: run.mac.firstSource, sequence: UInt16(step)), bytes, rollover: 0)
                default: bytes = maker.report([0x80, 200, 0, 6] + [UInt8](repeating: 1, count: 24), number: UInt32(step))
                }
                let sent = bytes
                run.at(UInt64(step) * 7 * Self.ms) { run in
                    run.act { run, actions in
                        run.rules.receive(FlowPacket(bytes: sent, arrival: run.now), on: flow, at: run.now, &actions)
                    }
                }
            }
            run.run(until: 3 * Self.second)
            XCTAssertEqual(run.allProblems, [], name)
            XCTAssertNil(run.failure?.failure, name)
            XCTAssertTrue(run.hasShownAll, name)
            XCTAssertEqual(run.requests.count, 0, name)
            XCTAssertEqual(run.rules.counts.refused + run.rules.counts.repeated, 400, name)
        }
    }

    /// Row 71, with the header of 12 bytes and the tag of 10. The picture's
    /// packets may be longer.
    func testTheSizeOfAPacketOfSound() {
        let run = session()
        run.run(until: 500 * Self.ms)
        for (flow, bytes, isTaken) in [(.sound, 2_048, true), (.sound, 2_049, false), (.picture, 2_049, true)]
            as [(MediaChannel, Int, Bool)] {
            var header = PacketMaker.header(source: 0x77, sequence: 1)
            header[1] = flow.payloadType
            let packet = PacketMaker(mediaKey: run.mac.keys.down[flow])
                .media(header, [UInt8](repeating: 0x5a, count: bytes - 22), rollover: 0)
            XCTAssertEqual(packet.count, bytes)
            let before = run.rules.counts
            run.act { $0.rules.receive(FlowPacket(bytes: packet, arrival: $0.now), on: flow, at: run.now, &$1) }
            XCTAssertEqual(run.rules.counts.packets - before.packets, isTaken ? 1 : 0, "\(flow) \(bytes)")
            XCTAssertEqual(run.rules.counts.refused - before.refused, isTaken ? 0 : 1, "\(flow) \(bytes)")
        }
    }

    func testTheKeysAreWiped() {
        let run = MediaRun()
        func all(_ keys: MediaOffer.Keys) -> [UInt8] {
            keys.soundUp.bytes + keys.soundDown.bytes + keys.pictureUp.bytes + keys.pictureDown.bytes
        }
        let size = RemotePixelSize(width: 128, height: 128)
        let keys = (0..<5).map { MediaMac.Keys(seed: $0).offered }
        XCTAssertTrue(all(keys[0]).contains { $0 != 0 })
        run.act { $0.rules.begin(.init(keys: keys[0], size: size), at: $0.now, &$1) }
        XCTAssertTrue(all(keys[0]).allSatisfy { $0 == 0 })
        run.act { $0.rules.begin(.init(keys: keys[1], size: size), at: $0.now, &$1) }
        XCTAssertTrue(all(keys[1]).allSatisfy { $0 == 0 })
        // One of another size that waits, one that takes its place, and one
        // behind the end.
        let (other, tall) = (session(), RemotePixelSize(width: 128, height: 192))
        other.isDecoderGone = true
        other.run(until: 500 * Self.ms)
        other.act { $0.rules.begin(.init(keys: keys[2], size: tall), at: $0.now, &$1) }
        XCTAssertFalse(all(keys[2]).allSatisfy { $0 == 0 })
        other.act { $0.rules.begin(.init(keys: keys[3], size: tall), at: $0.now, &$1) }
        XCTAssertTrue(all(keys[2]).allSatisfy { $0 == 0 })
        other.rules.end()
        XCTAssertTrue(all(keys[3]).allSatisfy { $0 == 0 })
        other.act { $0.rules.begin(.init(keys: keys[4], size: size), at: $0.now, &$1) }
        XCTAssertTrue(all(keys[4]).allSatisfy { $0 == 0 })
    }

    /// Four minutes with losses, still screens and new sizes: after the first
    /// one nothing takes more memory.
    func testMemoryDoesNotGrow() {
        let run = session { mac in
            // XCTest remembers every error that is thrown, and a head that cannot be
            // read is one.
            mac.film = .woven()
            mac.keepsRecords = false
            mac.standsStill = { ($0 - MediaRun.begin) % (20 * Self.second) > 16 * Self.second }
        }
        run.keepsRecords = false
        let random = Mutexed(SplitMix64Local(seed: 11))
        run.road = Road { _, _ in
            let throwOf = random.next() % 2_000
            return throwOf < 2 ? .lost : throwOf < 40 ? .late(random.next() % (45 * Self.ms)) : .arrives
        }
        for minute in 0..<8 {
            run.at(UInt64(minute * 30 + 25) * Self.second) { [self] in
                resize($0, RemotePixelSize(width: 128, height: 128 + minute), seed: UInt64(minute) + 50)
            }
        }
        var blocks: [Int] = []
        for minute in 1...4 {
            run.run(until: UInt64(minute) * 60 * Self.second)
            var statistics = malloc_statistics_t()
            malloc_zone_statistics(nil, &statistics)
            blocks.append(Int(statistics.blocks_in_use))
            XCTAssertLessThanOrEqual(run.rules.picturesGiven, 72)
            XCTAssertLessThan(run.rules.bytesHeld, 100_000)
        }
        check(run)
        XCTAssertGreaterThan(run.shownCount, 8_000)
        // 3,000 pictures and 12,000 strips a minute: one block kept for each
        // tenth of them would be seen.
        XCTAssertLessThan(blocks[3] - blocks[0], 900, "\(blocks)")
        print("media-memory: blocks in use after each minute \(blocks), \(run.shownCount) pictures, "
            + "\(run.rules.counts.keyPicturesAsked) requests")
    }
}

/// A random source for closures that have to be `Sendable`, in tests that use
/// one thread.
final class Mutexed: @unchecked Sendable {
    private var random: SplitMix64Local
    init(_ random: SplitMix64Local) { self.random = random }
    func next() -> UInt64 { random.next() }
}
