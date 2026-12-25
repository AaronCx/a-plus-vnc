import Foundation
import RemoteCore
import XCTest
@testable import PlusARD

/// Nothing comes on the two flows any more: whether the network is gone or
/// only the video is blocked, and what follows from it (docs/protocol/ard.md
/// 29.4), against a made-up Mac and in simulated time. The Mac gives a sign of
/// life on the main connection every 2.1 seconds, as a real one does.
final class MediaGapTests: XCTestCase {
    private static let ms = MediaRun.ms
    private static let second = MediaMac.second

    /// A Mac that sends from 200 ms on, so its signs come at 2.3, 4.4, 6.5
    /// seconds and so on.
    private func session(limits: ARDLimits = .standard, _ change: (inout MediaMac) -> Void = { _ in }) -> MediaRun {
        var mac = MediaMac(begin: MediaRun.begin + 200 * Self.ms)
        change(&mac)
        let run = MediaRun(mac: mac, limits: limits)
        run.offer()
        return run
    }

    private func check(_ run: MediaRun, _ text: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(run.allProblems, [], text, file: file, line: line)
        XCTAssertEqual(run.needless, [], text, file: file, line: line)
        XCTAssertNil(run.failure?.failure, text, file: file, line: line)
        XCTAssertTrue(run.isUpToDate, text, file: file, line: line)
    }

    /// When and how it ended, in milliseconds.
    private func end(_ run: MediaRun, until end: UInt64) throws -> (ms: Int, reason: MediaReceiver.Failure) {
        run.run(until: end)
        XCTAssertEqual(run.allProblems, [])
        let failure = try XCTUnwrap(run.failure, "it went on")
        return (Int((failure.time - MediaRun.begin) / Self.ms), failure.failure)
    }

    // MARK: The network is gone

    /// The session stays as it is for up to a minute, and goes on by itself. A
    /// main connection that ends is not this one's to notice.
    func testVideoGoesOnBehindAGap() throws {
        for seconds in [4, 6, 9, 20, 40, 58] as [UInt64] {
            for isStill in [false, true] {
                for wait in [0, 400, 3_000] as [UInt64] {
                    let text = "\(seconds) s, still \(isStill), \(wait) ms later on the main connection"
                    let back = (10 + seconds) * Self.second
                    let run = session { mac in
                        if isStill { mac.standsStill = { $0 > MediaRun.begin + 9 * Self.second } }
                    }
                    run.cutOff(from: 10 * Self.second, to: back, wait: wait * Self.ms)
                    run.run(until: back + 8 * Self.second)
                    check(run, text)
                    XCTAssertEqual(run.requests.count, isStill ? 0 : 1, text)
                    guard !isStill else { continue }
                    let first = try XCTUnwrap(run.shown.first { $0.time > MediaRun.begin + back }, text)
                    XCTAssertLessThan(first.time - MediaRun.begin - back, Self.second, text)
                    // One second of the loss of now, and none of row 68's.
                    XCTAssertTrue(first.picture.isKey, text)
                }
            }
        }
    }

    /// Row 103. A main connection without a network has ended before that. One
    /// that has not belongs to a Mac whose system still answers, and that is all.
    func testAGapHasAnEnd() throws {
        for isStill in [false, true] {
            let run = session { mac in
                if isStill { mac.standsStill = { $0 > MediaRun.begin + 9 * Self.second } }
            }
            run.cutOff(from: 10 * Self.second, to: 600 * Self.second)
            let (time, reason) = try end(run, until: 100 * Self.second)
            XCTAssertEqual(reason, .stopped)
            XCTAssertEqual(time, 70_000, accuracy: 25)
        }
    }

    /// Row 99 counts the time in which the video ran: neither a gap nor a pause
    /// nor a display that sleeps.
    func testWhatCountsAsVideoThatRan() {
        for what in ["nothing", "a gap", "a pause", "a sleeping display", "a new size"] {
            let run = session()
            let (from, to) = (10 * Self.second, 50 * Self.second)
            switch what {
            case "a gap": run.cutOff(from: from, to: to)
            case "a pause": run.isAsleep = { $0 > MediaRun.begin + from && $0 < MediaRun.begin + to }
            case "a sleeping display":
                run.at(from) { $0.act { run, _ in run.rules.displayChanges(true, at: run.now) } }
                run.at(to) { $0.act { run, _ in run.rules.displayChanges(false, at: run.now) } }
            case "a new size":
                run.at(from) { run in
                    run.mac.restart(film: .long, seed: 77, at: run.now + 110 * Self.ms)
                    run.offer(names: false, size: RemotePixelSize(width: 128, height: 192))
                }
            default: break
            }
            run.run(until: 60 * Self.second)
            check(run, what)
            let expected: UInt64 = ["nothing", "a new size"].contains(what) ? 59_800 : 19_800
            XCTAssertEqual(Double(run.rules.counts.running / Self.ms), Double(expected), accuracy: 1_100, what)
        }
    }

    /// The last thing before the gap was a loss: every way of asking for the
    /// key picture is over long before the network is there again, and none of
    /// these waits counts.
    func testALossInFrontOfTheGap() {
        for seconds in [9, 40] as [UInt64] {
            for isStill in [false, true] {
                let run = session { mac in
                    if isStill { mac.standsStill = { $0 > MediaRun.begin + 9_900 * Self.ms } }
                }
                run.road = Road { datagram, time in
                    guard case .strip(_, 1, _, _, _) = datagram.label else { return .arrives }
                    return time > MediaRun.begin + 9_850 * Self.ms && time < MediaRun.begin + 9_900 * Self.ms ? .lost : .arrives
                }
                let back = (10 + seconds) * Self.second
                run.cutOff(from: 10 * Self.second, to: back)
                run.run(until: back + 8 * Self.second)
                check(run, "\(seconds) s, still \(isStill)")
                XCTAssertLessThan(run.requests.filter { $0.time > Int(back / Self.ms) }.count, 4)
            }
        }
    }

    /// Reports and requests go on meanwhile, because they may be what reaches
    /// the Mac first, but no faster than one a second on each flow.
    func testWhatIsSentDuringAGapTakesItsTime() {
        let run = session()
        run.road = Road { datagram, time in
            guard case .strip(_, 1, _, _, _) = datagram.label else { return .arrives }
            return time > MediaRun.begin + 9_900 * Self.ms && time < MediaRun.begin + 10 * Self.second ? .lost : .arrives
        }
        run.cutOff(from: 10 * Self.second, to: 40 * Self.second)
        run.run(until: 39 * Self.second)
        XCTAssertNil(run.failure?.failure)
        let asked = run.rules.counts.keyPicturesAsked
        for flow in MediaChannel.allCases {
            let sent = run.sent.filter { $0.flow == flow && $0.time > MediaRun.begin + 16 * Self.second }.count
            XCTAssertTrue((22...24).contains(sent), "\(sent) in 23 seconds, \(flow)")
        }
        XCTAssertGreaterThan(asked, 22, "a key picture is needed and asked for all the time")
    }

    /// One sign was under way when the network went, and all the others come in
    /// one moment when it is back, before anything of the video.
    func testTheOrderOfArrivalDeceivesNobody() {
        for later in [0, 500, 1_500] as [UInt64] {
            let run = session()
            // The sign of 10.7 s, and nothing behind it.
            run.cutOff(from: 10_701 * Self.ms, to: 25 * Self.second)
            let there = run.road.fate
            run.road.fate = { datagram, time in
                time > MediaRun.begin + 10_690 * Self.ms && time < MediaRun.begin + 25 * Self.second + later * Self.ms
                    ? .lost : there(datagram, time)
            }
            run.run(until: 32 * Self.second)
            check(run, "\(later) ms")
        }
    }

    /// Two gaps, with a moment of video between them.
    func testOneGapAfterTheOther() {
        let run = session()
        run.cutOff(from: 10 * Self.second, to: 22 * Self.second)
        run.at(23 * Self.second) { $0.cutOff(from: 23 * Self.second, to: 45 * Self.second) }
        run.run(until: 50 * Self.second)
        check(run)
        XCTAssertEqual(run.requests.count, 2)
    }

    /// The app is stopped in the middle of it.
    func testAPauseInsideAGap() {
        for asleep in [12...19, 12...40, 8...19] as [ClosedRange<UInt64>] {
            let run = session()
            run.cutOff(from: 10 * Self.second, to: 30 * Self.second)
            run.isAsleep = { $0 > MediaRun.begin + asleep.lowerBound * Self.second
                && $0 < MediaRun.begin + asleep.upperBound * Self.second }
            run.run(until: 50 * Self.second)
            check(run, "\(asleep)")
        }
    }

    /// No picture has come yet, or none of a new size: these waits stand still
    /// as well. The first one's Mac is known to give signs, because the key
    /// pictures take so long.
    func testAGapBeforeTheFirstPicture() {
        let run = session()
        run.road = Road { datagram, time in
            guard case .strip(_, 2, _, _, _) = datagram.label else { return .arrives }
            return time < MediaRun.begin + 6 * Self.second ? .lost : .arrives
        }
        run.cutOff(from: 5 * Self.second, to: 30 * Self.second)
        run.run(until: 34 * Self.second)
        check(run)
        XCTAssertTrue(run.shown.first?.isFirst == true)

        let resized = session()
        let size = RemotePixelSize(width: 128, height: 192)
        resized.at(10 * Self.second) { run in
            run.act { run, _ in run.rules.displayChanges(true, at: run.now) }
            run.mac.restart(film: .long, seed: 77, at: run.now + 110 * Self.ms)
            run.offer(names: false, size: size)
        }
        resized.cutOff(from: 10_050 * Self.ms, to: 40 * Self.second)
        resized.run(until: 44 * Self.second)
        check(resized)
        XCTAssertEqual(resized.sizes.last, size)
    }

    // MARK: Only the video is blocked

    /// The main connection goes on, so nothing is wrong with the network:
    /// video ends within about 7 seconds of its last packet, whenever the last
    /// sign of life had come.
    func testVideoThatIsBlockedAloneEnds() throws {
        for tenth in 0..<21 as Range<UInt64> {
            for isStill in [false, true] {
                let run = session { mac in
                    if isStill { mac.standsStill = { $0 > MediaRun.begin + 7 * Self.second } }
                }
                let last = 10 * Self.second + tenth * 100 * Self.ms
                run.road = Road { _, time in time > MediaRun.begin + last ? .lost : .arrives }
                let (time, reason) = try end(run, until: 30 * Self.second)
                XCTAssertEqual(reason, .stopped)
                let wait = time - Int(last / Self.ms)
                XCTAssertTrue((4_950...7_000).contains(wait), "\(wait) ms, \(tenth), still \(isStill)")
            }
        }
    }

    /// The network was gone, and only the main connection comes back.
    func testVideoStaysBlockedBehindAGap() throws {
        let run = session()
        run.cutOff(from: 10 * Self.second, to: 30 * Self.second)
        let there = run.road.fate
        run.road.fate = { $1 > MediaRun.begin + 10 * Self.second ? .lost : there($0, $1) }
        let (time, reason) = try end(run, until: 60 * Self.second)
        XCTAssertEqual(reason, .stopped)
        XCTAssertTrue((30_000...36_000).contains(time), "\(time)")
    }

    /// The same while a new size is waited for: its own wait begins anew when
    /// the main connection is there again.
    func testANewSizeThatIsBlockedBehindAGap() throws {
        let run = session()
        run.at(10 * Self.second) { run in
            run.act { run, _ in run.rules.displayChanges(true, at: run.now) }
            run.mac.restart(film: .long, seed: 77, at: run.now + 110 * Self.ms)
            run.offer(names: false, size: RemotePixelSize(width: 128, height: 192))
        }
        run.cutOff(from: 10_050 * Self.ms, to: 40 * Self.second)
        let there = run.road.fate
        run.road.fate = { $1 > MediaRun.begin + 10_050 * Self.ms ? .lost : there($0, $1) }
        let (time, reason) = try end(run, until: 70 * Self.second)
        XCTAssertEqual(reason, .stopped)
        XCTAssertTrue((50_000...54_000).contains(time), "\(time)")
    }

    // MARK: A Mac of which no sign is known

    /// One that has said nothing on the main connection while video ran says
    /// nothing with its silence either: the 5 seconds stay. In the first seconds
    /// of a video nobody can know, and it may be a gap (row 102).
    func testAMacWithoutSigns() throws {
        let never = session { $0.signOfLife = nil }
        never.cutOff(from: 10 * Self.second, to: 30 * Self.second)
        let (time, reason) = try end(never, until: 40 * Self.second)
        XCTAssertEqual(reason, .stopped)
        XCTAssertEqual(time, 15_000, accuracy: 25)

        for begin in [1_500, 2_400, 5_900] as [UInt64] {
            let early = session()
            early.cutOff(from: begin * Self.ms, to: 30 * Self.second)
            early.run(until: 34 * Self.second)
            check(early, "\(begin)")
        }
        // Its last packet is six seconds behind the first one.
        let silent = session { $0.signOfLife = nil }
        silent.cutOff(from: 6_300 * Self.ms, to: 30 * Self.second)
        XCTAssertEqual(try end(silent, until: 40 * Self.second).ms, 11_300, accuracy: 25)
        // And when only the video is blocked its signs say so, as ever.
        let blocked = session()
        blocked.road = Road { _, time in time > MediaRun.begin + 1_500 * Self.ms ? .lost : .arrives }
        XCTAssertEqual(try end(blocked, until: 40 * Self.second).ms, 6_500, accuracy: 25)
    }

    // MARK: A display that sleeps

    /// Nothing is owed by a display that sleeps (27), whatever was lost in front
    /// of it, and for as long as it takes; also when the network goes meanwhile.
    /// When it is awake and the Mac goes on by itself, so does the video.
    func testNothingIsOwedByADisplayThatSleeps() {
        for gap in [nil, 40...60, 80...130] as [ClosedRange<UInt64>?] {
            let run = session { mac in
                mac.standsStill = { $0 > MediaRun.begin + 10 * Self.second && $0 < MediaRun.begin + 120 * Self.second }
                mac.answers = { _ in 80 * Self.ms }
            }
            run.road = Road { datagram, time in
                guard case .strip(_, 1, _, _, _) = datagram.label else { return .arrives }
                return time > MediaRun.begin + 9_900 * Self.ms && time < MediaRun.begin + 10 * Self.second ? .lost : .arrives
            }
            run.mayBeMisled = true
            run.at(9_990 * Self.ms) { run in
                run.mac.answers = { _ in nil }
                run.act { run, _ in run.rules.displayChanges(true, at: run.now) }
            }
            run.at(120 * Self.second) { run in run.mac.answers = { _ in 80 * Self.ms } }
            run.at(121 * Self.second) { run in run.act { run, _ in run.rules.displayChanges(false, at: run.now) } }
            if let gap { run.cutOff(from: gap.lowerBound * Self.second, to: gap.upperBound * Self.second) }
            run.run(until: 119 * Self.second)
            XCTAssertNil(run.failure?.failure, "\(String(describing: gap))")
            XCTAssertLessThanOrEqual(run.requests.count, 1, "one may have gone out before")
            run.run(until: 135 * Self.second)
            check(run, "\(String(describing: gap))")
        }
    }

    /// The display woke, and slept again before there was an offer: the Mac has
    /// ended its media, and only its signs of life come. Behind the next offer
    /// they say nothing any more, and a gap is a gap, however long it slept.
    func testAGapBehindTheOfferOfADisplayThatSleptTwice() {
        for asleep in [3, 9, 200] as [UInt64] {
            for gap in [0, 4, 11, 40] as [UInt64] {
                let text = "asleep for \(asleep) s, a gap of \(gap) s"
                let (woke, offer) = (12 * Self.second, (14 + asleep) * Self.second)
                let run = session { mac in
                    mac.isSilent = { $0 > MediaRun.begin + woke && $0 < MediaRun.begin + offer + 110 * Self.ms }
                }
                run.at(10 * Self.second) { $0.act { run, _ in run.rules.displayChanges(true, at: run.now) } }
                run.at(offer) { run in
                    run.mac.restart(film: .long, seed: 77, at: run.now + 110 * Self.ms)
                    run.offer(names: false)
                }
                run.cutOff(from: offer + 50 * Self.ms, to: offer + 50 * Self.ms + gap * Self.second)
                run.run(until: offer + (gap + 8) * Self.second)
                check(run, text)
                XCTAssertEqual(run.shown.last?.picture.round, 1, text)
            }
        }
    }

    /// An offer is out, and the display falls asleep before the answer, before
    /// the first packet, or before the first picture. What it waits for begins
    /// anew when it is awake.
    func testAnOfferWhoseDisplayFallsAsleep() throws {
        for (what, reason) in [("answer", MediaReceiver.Failure.noAnswer), ("packet", .nothingCame),
                               ("picture", .stopped)] {
            let run = MediaRun(mac: MediaMac(begin: MediaRun.begin + (what == "picture" ? 1 : 600) * Self.second))
            run.road = Road { datagram, _ in if case .strip(_, 2, _, _, _) = datagram.label { .lost } else { .arrives } }
            run.offer(isAnswered: what != "answer")
            run.at(3 * Self.second) { $0.act { run, _ in run.rules.displayChanges(true, at: run.now) } }
            run.at(300 * Self.second) { $0.act { run, _ in run.rules.displayChanges(false, at: run.now) } }
            let (time, why) = try end(run, until: 400 * Self.second)
            XCTAssertEqual(why, reason, what)
            XCTAssertEqual(time, 310_000, accuracy: 25, what)
        }
    }

    /// What comes right behind the first packet, as the answer to the offer
    /// may, is no sign of life; and what comes in one moment is one.
    func testWhatCountsAsASign() {
        var signs = LifeSigns(limits: .standard)
        signs.mediaCame(at: 0)
        _ = signs.came(at: 900 * Self.ms)
        XCTAssertFalse(signs.isKnown)
        _ = signs.came(at: 2 * Self.second)
        XCTAssertTrue(signs.isKnown)
        XCTAssertNil(signs.provedAt)
        for piece in 0..<9 as Range<UInt64> { _ = signs.came(at: 2 * Self.second + piece * 100 * Self.ms) }
        XCTAssertNil(signs.provedAt)
        // A connection that never stops speaking gives one a second.
        _ = signs.came(at: 3 * Self.second)
        XCTAssertEqual(signs.provedAt, 3 * Self.second)
        _ = signs.came(at: 5 * Self.second)
        XCTAssertEqual(signs.provedAt, 3 * Self.second)
        signs.mediaCame(at: 6 * Self.second)
        XCTAssertNil(signs.provedAt)
        XCTAssertTrue(signs.isKnown)
    }

    /// When the Mac has just been away (29.5): for 10 seconds, whoever was away,
    /// and for as long behind that.
    func testWhatCountsAsALull() {
        var lull = MediaLull(limits: .standard)
        XCTAssertFalse(lull.isRecent(at: 100 * Self.second), "there was no video yet")
        for tenth in 1_000...1_200 as ClosedRange<UInt64> { lull.mediaCame(at: tenth * 100 * Self.ms) }
        XCTAssertFalse(lull.isRecent(at: 120 * Self.second))
        XCTAssertFalse(lull.isRecent(at: 129_999 * Self.ms))
        XCTAssertTrue(lull.isRecent(at: 130 * Self.second), "and nothing has come since")
        lull.mediaCame(at: 129_999 * Self.ms)
        XCTAssertFalse(lull.isRecent(at: 130 * Self.second))
        lull.mediaCame(at: 150 * Self.second)
        for tenth in 1_500...1_700 as ClosedRange<UInt64> {
            lull.mediaCame(at: tenth * 100 * Self.ms)
            XCTAssertEqual(lull.isRecent(at: tenth * 100 * Self.ms), tenth < 1_600, "\(tenth)")
        }
        // Without video, and with a word every two seconds, it is there. One
        // behind a pause does not hide the pause.
        for second in stride(from: 172, through: 300, by: 2) as StrideThrough<UInt64> {
            lull.macSpoke(at: second * Self.second)
            XCTAssertFalse(lull.isRecent(at: (second + 2) * Self.second))
        }
        lull.macSpoke(at: 400 * Self.second)
        XCTAssertTrue(lull.isRecent(at: 400 * Self.second))
        for second in stride(from: 402, through: 410, by: 2) as StrideThrough<UInt64> {
            lull.macSpoke(at: second * Self.second)
        }
        XCTAssertFalse(lull.isRecent(at: 410 * Self.second))
        var early = MediaLull(limits: .standard)
        for second in [1, 50] as [UInt64] { early.macSpoke(at: second * Self.second) }
        XCTAssertFalse(early.isRecent(at: 100 * Self.second), "there was no video yet")
    }
}
