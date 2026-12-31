import Foundation
import RemoteCore
import XCTest
@testable import PlusARD

/// An offer for the picture's lower limit while the video runs (docs/protocol/
/// ard.md 26.4 and 29.5), as the receiver's rules see it: against a made-up Mac
/// and in simulated time.
class LowerRateRulesTests: XCTestCase {
    fileprivate static let ms = MediaRun.ms
    fileprivate static let second = MediaMac.second
    private static let size = RemotePixelSize(width: 128, height: 128)
    private static let tall = RemotePixelSize(width: 128, height: 192)
    private static let new = MediaMac.Keys(seed: 99)

    /// Heads that nobody can read: behind a loss everything waits for a key picture.
    /// `LowerRateWholeStripsTests` has all of this with heads that can be read.
    var film: Film { .long }

    /// Video without an end from 200 ms on, and an offer for the lower limit
    /// after 4 seconds, unless `offered` says when, or nil for none. `taken`: so
    /// long behind it the Mac begins anew with its keys, or never.
    fileprivate func session(seed: UInt64 = 1, offered: UInt64? = 4 * second, taken: UInt64? = nil,
                         _ change: (inout MediaMac) -> Void = { _ in }) -> MediaRun {
        var mac = MediaMac(film: film, seed: seed, begin: MediaRun.begin + 200 * Self.ms)
        mac.goesOn = true
        change(&mac)
        let run = MediaRun(mac: mac)
        run.offer()
        if let offered { run.at(offered) { $0.offerLowerRate(Self.new) } }
        if let offered, let taken { run.at(offered + taken) { [self] in take($0) } }
        return run
    }

    private func take(_ run: MediaRun, seed: UInt64 = 77) {
        run.mac.restart(film: film, seed: seed, at: run.now, keys: Self.new)
    }

    fileprivate func check(_ run: MediaRun, _ text: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(run.allProblems, [], text, file: file, line: line)
        XCTAssertEqual(run.mac.misdirected + run.mac.strangers, 0, text, file: file, line: line)
        XCTAssertEqual(run.needless, [], text, file: file, line: line)
        XCTAssertNil(run.failure?.failure, text, file: file, line: line)
    }

    /// Of a key picture only the first packet of each strip comes in this time,
    /// and of the others nothing.
    private static func withoutAWholeStrip(from begin: UInt64, to end: UInt64) -> Road {
        Road { datagram, time in
            guard case .strip(_, _, let piece, _, let isKey) = datagram.label, time >= MediaRun.begin + begin,
                  time - MediaRun.begin < end else { return .arrives }
            return isKey && piece == 0 ? .arrives : .lost
        }
    }

    /// In milliseconds from the beginning.
    private func since(_ time: UInt64) -> Int { Int((time - MediaRun.begin) / Self.ms) }

    /// The longest time from one picture on the screen to the next, from this
    /// time on.
    fileprivate func longestGap(_ run: MediaRun, from begin: UInt64) -> Int {
        let times = run.shown.map(\.time).filter { $0 >= MediaRun.begin + begin }
        return zip(times, times.dropFirst()).map { Int(($1 - $0) / Self.ms) }.max() ?? .max
    }

    /// Whether a report of the Mac's under these keys is believed.
    private func believes(_ keys: MediaMac.Keys, _ number: UInt32, on flow: MediaChannel = .sound,
                          _ run: MediaRun) -> Bool {
        let sender = PacketMaker.bytes(UInt64(flow == .picture ? run.mac.firstSource : run.mac.soundSource), 4)
        let bytes = PacketMaker(mediaKey: keys.down[flow]).report([0x80, 200, 0, 6] + sender + [UInt8](repeating: 0, count: 20),
                                                                  number: number)
        let before = run.rules.counts
        run.act { $0.rules.receive(FlowPacket(bytes: bytes, arrival: $0.now), on: flow, at: run.now, &$1) }
        let after = run.rules.counts
        XCTAssertEqual(after.reports + after.refused + after.repeated, before.reports + before.refused + before.repeated + 1)
        return after.reports > before.reports
    }

    // MARK: The Mac takes it

    /// The old video is shown until the new one is here, and nothing about it
    /// looks like another display.
    func testTheNewVideoFollowsTheOldOne() throws {
        for seed in 1...10 as ClosedRange<UInt64> {
            let run = session(seed: seed)
            run.at(4_140 * Self.ms) { [self] in take($0, seed: seed + 100) }
            run.run(until: 12 * Self.second)
            check(run, "seed \(seed)")
            XCTAssertEqual(run.takenAt.count, 1)
            XCTAssertEqual(Double(since(try XCTUnwrap(run.takenAt.first))), 4_150, accuracy: 20)
            XCTAssertEqual(run.requests.count, 0)
            XCTAssertTrue(run.isUpToDate)
            XCTAssertLessThan(longestGap(run, from: Self.second), 60)
            XCTAssertEqual(run.sizes, [Self.size, Self.size], "so that no old rows are shown in the new video")
            XCTAssertEqual(run.shown.filter(\.isFirst).count, 1, "it is no new display")
            XCTAssertEqual(run.shown.last?.picture.round, 1)
            // The reports go on under the keys the Mac has.
            XCTAssertTrue(run.mac.underOldKeys.allSatisfy { $0 < MediaRun.begin + 4_170 * Self.ms })
            XCTAssertGreaterThanOrEqual(run.mac.heard.filter { $0.time > MediaRun.begin + 4_170 * Self.ms }.count, 10)
            // The old keys are gone with the first new strip.
            XCTAssertTrue(believes(Self.new, 1_000, run))
            XCTAssertFalse(believes(MediaMac(seed: seed, begin: 0).keys, 1_000, run))
        }
    }

    /// The figures say it from the first packet of the new video on.
    func testTheFiguresSayThatTheLimitIsLower() {
        let run = session(taken: 1_500 * Self.ms)
        run.run(until: 9 * Self.second)
        check(run)
        let lowered = run.stats.map { (since($0.time), $0.figures.isRateLowered) }
        XCTAssertTrue(lowered.allSatisfy { $0.1 == ($0.0 > 5_500) }, "\(lowered)")
        XCTAssertEqual(lowered.count, 8)
        // One that the first offer had already.
        let again = MediaRun()
        again.act { run, actions in
            run.rules.begin(.init(keys: run.mac.keys.offered, size: Self.size, names: run.mac.clientNames, isLow: true),
                            at: run.now, &actions)
        }
        again.run(until: 3 * Self.second)
        XCTAssertEqual(Set(again.stats.map(\.figures.isRateLowered)), [true])
        XCTAssertEqual(again.shown.filter(\.isFirst).count, 1)
    }

    /// The old video is worn out when the new one comes: what it lacks is not
    /// asked for any more.
    func testWhatTheOldVideoLackedIsForgotten() {
        let run = session(taken: 140 * Self.ms)
        run.road = Road { datagram, time in
            guard case .strip(_, 1, _, _, _) = datagram.label else { return .arrives }
            return time > MediaRun.begin + 4_100 * Self.ms && time < MediaRun.begin + 4_135 * Self.ms ? .lost : .arrives
        }
        run.run(until: 8 * Self.second)
        check(run)
        XCTAssertLessThanOrEqual(run.requests.count, 1)
        XCTAssertTrue(run.requests.allSatisfy { $0.time < 4_150 }, "\(run.requests)")
        XCTAssertTrue(run.isUpToDate)
        XCTAssertEqual(run.takenAt.count, 1)
    }

    /// The new video has reasons of its own: what the old one was asked for last
    /// is not what the new one's key picture is asked for.
    func testARequestOfTheNewVideoHasItsOwnReason() {
        let run = session(taken: 60 * Self.ms)
        // The decoder has the last ones inside for a while.
        run.at(3_990 * Self.ms) { $0.decodingTime = 40 * Self.ms }
        run.at(4_050 * Self.ms) { $0.trouble(about: $0.lastGiven) }
        run.road = Self.withoutAWholeStrip(from: 4_055 * Self.ms, to: 4_100 * Self.ms)
        run.run(until: 8 * Self.second)
        XCTAssertEqual(run.allProblems, [])
        XCTAssertNil(run.failure?.failure)
        XCTAssertTrue(run.isUpToDate)
        XCTAssertEqual(run.rules.counts.requests[.decoderRefused], 1)
        XCTAssertEqual(run.rules.counts.keyPicturesAsked, 2, "\(run.rules.counts.requests)")
    }

    /// Row 74 for its first picture, from its first packet on, with the reasons
    /// that hold for any video.
    func testItsFirstPictureHasTenSeconds() throws {
        let lossy = session(taken: Self.second)
        lossy.road = Self.withoutAWholeStrip(from: 5 * Self.second, to: .max)
        // What the old video lost is not the new one's.
        let whole = session(taken: Self.second)
        whole.at(4_990 * Self.ms) { $0.isDecoderGone = true }
        whole.road = Road { datagram, time in
            guard case .strip(_, 1, _, _, false) = datagram.label else { return .arrives }
            return time > MediaRun.begin + 4_500 * Self.ms && time < MediaRun.begin + 4_520 * Self.ms ? .lost : .arrives
        }
        for (run, reason) in [(lossy, MediaReceiver.Failure.stopped), (whole, .newSizeNotShown)] {
            run.run(until: 20 * Self.second)
            XCTAssertEqual(run.allProblems, [])
            XCTAssertEqual(run.takenAt.count, 1)
            let failure = try XCTUnwrap(run.failure)
            XCTAssertEqual(failure.failure, reason)
            XCTAssertEqual(Double(since(failure.time)), 15_010, accuracy: 20)
        }
    }

    /// Every packet of the new video is lost, and then the screen stands still. A
    /// report under the new keys has counted them, and that is as good as one of
    /// them: the new video is asked for a key picture, as soon as that of another
    /// display would be.
    func testItsKeyPictureIsLostWhole() throws {
        for isOldWhole in [true, false] {
            var pictures: [Int] = []
            for isForRate in [true, false] {
                let text = "the old video is whole \(isOldWhole), for the lower limit \(isForRate)"
                let run = session(offered: isForRate ? 4 * Self.second : nil, taken: isForRate ? 140 * Self.ms : nil)
                run.mac.standsStill = { $0 > MediaRun.begin + 4_150 * Self.ms }
                // Once with nothing else that would wake the receiver.
                run.mac.sendsSound = isOldWhole
                run.road = Road { datagram, time in
                    guard case .strip(_, let place, _, _, _) = datagram.label else { return .arrives }
                    let time = Int((time - MediaRun.begin) / Self.ms)
                    return (4_135..<4_400).contains(time) || !isOldWhole && place == 1 && (4_080..<4_100).contains(time)
                        ? .lost : .arrives
                }
                if !isForRate {
                    run.at(4 * Self.second) { $0.act { run, _ in run.rules.displayChanges(true, at: run.now) } }
                    run.at(4_020 * Self.ms) { run in
                        let round = MediaReceiver.Round(keys: Self.new.offered, size: Self.size)
                        run.act { $0.rules.begin(round, at: $0.now, &$1) }
                    }
                    run.at(4_140 * Self.ms) { [self] in take($0) }
                }
                run.run(until: 40 * Self.second)
                XCTAssertEqual(run.allProblems, [], text)
                XCTAssertEqual(run.needless, [], text)
                XCTAssertNil(run.failure?.failure, text)
                XCTAssertTrue(run.isUpToDate, text)
                XCTAssertEqual(run.takenAt.count, isForRate ? 1 : 0, text)
                XCTAssertEqual(run.requests.filter { $0.time > 4_600 }.count, 1, "\(text): \(run.requests)")
                XCTAssertEqual(run.shown.last?.picture.round, 1, text)
                pictures.append(since(try XCTUnwrap(run.lastShown).time))
            }
            XCTAssertEqual(pictures[0], pictures[1])
            XCTAssertLessThan(pictures[0], 5_500)
        }
    }

    /// None of its strips ever comes, and the reports do. Its ten seconds begin
    /// with the word of the report, and it is the network that ends it: what never
    /// came is not video that nobody can read.
    func testNothingOfItsPictureEverComes() throws {
        let run = session(taken: 140 * Self.ms)
        run.road = Road { datagram, time in
            guard case .strip = datagram.label, time > MediaRun.begin + 4_135 * Self.ms else { return .arrives }
            return .lost
        }
        run.run(until: 30 * Self.second)
        XCTAssertEqual(run.allProblems, [])
        XCTAssertEqual(run.needless, [])
        XCTAssertEqual(run.takenAt.count, 1)
        let failure = try XCTUnwrap(run.failure)
        XCTAssertEqual(failure.failure, .stopped)
        XCTAssertEqual(Double(since(failure.time)), 15_307, accuracy: 25)
    }

    /// Such a report counts for nothing when it is about the old video's
    /// source: the Mac may only have begun to use the new keys for its reports.
    func testAReportAboutTheOldSourceIsNoNewVideo() {
        let run = session()
        run.at(4_500 * Self.ms) { run in
            let source = PacketMaker.bytes(UInt64(run.mac.firstSource), 4)
            // It has sent more than ever came.
            let bytes = PacketMaker(mediaKey: Self.new.down.picture).report(
                [0x80, 200, 0, 6] + source + [UInt8](repeating: 0, count: 12) + PacketMaker.bytes(9_000_000, 4) + [0, 0, 0, 0],
                number: 1)
            run.act { $0.rules.receive(FlowPacket(bytes: bytes, arrival: $0.now), on: .picture, at: run.now, &$1) }
            XCTAssertEqual(run.rules.counts.refused, 0)
        }
        run.run(until: 20 * Self.second)
        // The played Mac has not switched, and complains of our reports.
        XCTAssertEqual(run.problems, [])
        XCTAssertNil(run.failure?.failure)
        XCTAssertTrue(run.hasShownAll)
        XCTAssertEqual(run.rules.counts.keyPicturesAsked, 0)
        XCTAssertEqual(run.takenAt, [])
    }

    // MARK: Until then

    /// Its losses are asked for, under its own keys, and made good.
    func testTheOldVideoIsLookedAfterMeanwhile() {
        let run = session()
        run.road = Road { datagram, time in
            guard case .strip(_, 1, _, _, false) = datagram.label else { return .arrives }
            return time > MediaRun.begin + 5 * Self.second && time < MediaRun.begin + 5_020 * Self.ms ? .lost : .arrives
        }
        run.run(until: 6_500 * Self.ms)
        check(run)
        XCTAssertEqual(run.requests.count, 1)
        XCTAssertTrue(run.isUpToDate)
        XCTAssertLessThan(longestGap(run, from: 5_300 * Self.ms), 40)
        XCTAssertEqual(run.takenAt, [])
        // Two seconds, both flows.
        XCTAssertGreaterThanOrEqual(run.mac.heard.filter { $0.time > MediaRun.begin + 4 * Self.second }.count, 4)
        XCTAssertEqual(run.mac.underOldKeys, [])
    }

    /// The first answer to its request comes damaged. It is asked again as soon
    /// as it would be without the offer.
    func testTheOldVideoIsAskedAgainAsSoonAsEver() {
        var times: [[Int]] = []
        for offered in [nil, 4 * Self.second] as [UInt64?] {
            let run = session(offered: offered)
            run.road = Road { datagram, time in
                guard case .strip(_, let place, let piece, _, let isKey) = datagram.label else { return .arrives }
                let time = Int((time - MediaRun.begin) / Self.ms)
                let isLost = isKey ? piece > 0 && (5_000..<5_300).contains(time) : place == 1 && (5_000..<5_020).contains(time)
                return isLost ? .lost : .arrives
            }
            run.run(until: 6_500 * Self.ms)
            check(run)
            XCTAssertTrue(run.isUpToDate)
            times.append(run.requests.map(\.time))
        }
        XCTAssertEqual(times[0], times[1])
        XCTAssertEqual(times[1].count, 2)
        XCTAssertLessThan(times[1].last ?? .max, 5_500)
    }

    /// Something of it is missing, and no key picture gets whole: it ends as soon
    /// as it would without the offer, also when the Mac has begun to use the new
    /// keys and only the picture under them is waited for.
    func testANetworkThatLosesTooMuchEndsTheOldVideo() throws {
        var ends: [Int] = []
        for offered in [nil, 4 * Self.second] as [UInt64?] {
            let run = session(offered: offered)
            if offered != nil { run.at(4_500 * Self.ms) { [self] in XCTAssertTrue(believes(Self.new, 1, $0)) } }
            run.road = Road { datagram, time in
                guard case .strip(_, let place, let piece, _, let isKey) = datagram.label,
                      time > MediaRun.begin + 5 * Self.second else { return .arrives }
                return isKey ? piece > 0 ? .lost : .arrives : place == 1 && time < MediaRun.begin + 5_020 * Self.ms ? .lost : .arrives
            }
            run.run(until: 30 * Self.second)
            // The played Mac has not switched, and complains of our reports.
            XCTAssertEqual(run.problems, [])
            let failure = try XCTUnwrap(run.failure)
            XCTAssertEqual(failure.failure, .stopped)
            XCTAssertEqual(run.takenAt, [])
            ends.append(since(failure.time))
        }
        XCTAssertEqual(ends[0], ends[1])
        XCTAssertLessThan(ends[0], 15_200)
    }

    /// The same for the last picture before the screen stands still, which only a
    /// report can miss.
    func testTheEndOfTheOldVideoIsLookedAfterToo() {
        let run = session { $0.standsStill = { $0 > MediaRun.begin + 5 * Self.second } }
        run.road = Road { datagram, time in
            guard case .strip = datagram.label else { return .arrives }
            return time > MediaRun.begin + 4_975 * Self.ms && time < MediaRun.begin + 5_005 * Self.ms ? .lost : .arrives
        }
        run.run(until: 6_900 * Self.ms)
        check(run)
        XCTAssertEqual(run.requests.count, 1)
        XCTAssertTrue(run.isUpToDate)
    }

    /// Its waits are not begun again by the offer: with both flows silent, and
    /// with the picture's alone (row 96).
    func testTheOldVideosSilenceCountsOn() throws {
        for flows in [[.picture, .sound], [.picture]] as [[MediaChannel]] {
            var ends: [Int] = []
            for offered in [nil, 9 * Self.second] as [UInt64?] {
                let run = session(offered: offered)
                run.road = Road { datagram, time in
                    time > MediaRun.begin + 8 * MediaMac.second && flows.contains(datagram.flow) ? .lost : .arrives
                }
                run.run(until: 40 * Self.second)
                XCTAssertEqual(run.allProblems, [])
                let failure = try XCTUnwrap(run.failure)
                XCTAssertEqual(failure.failure, .stopped)
                ends.append(since(failure.time))
                XCTAssertEqual(run.takenAt, [])
            }
            XCTAssertEqual(ends[0], ends[1], "\(flows)")
            XCTAssertLessThan(ends[0], 18_100, "\(flows)")
        }
    }

    /// The sound's way is blocked. What opens it from our side goes on under the
    /// keys the Mac has.
    func testAFlowOnWhichNothingComes() {
        for isTaken in [false, true] {
            let run = session(taken: isTaken ? 2_500 * Self.ms : nil)
            run.road = Road { datagram, _ in datagram.flow == .sound ? .lost : .arrives }
            var before = 0
            run.at(4 * Self.second) { run in before = run.sent.filter { $0.flow == .sound }.count }
            run.run(until: 12 * Self.second)
            check(run)
            XCTAssertGreaterThanOrEqual(run.sent.filter { $0.flow == .sound }.count, before + 3)
            XCTAssertEqual(run.takenAt.count, isTaken ? 1 : 0)
        }
    }

    // MARK: The Mac takes its time, or does not take it

    /// Not a word for a minute, and never one: the old video is what it would be
    /// without the offer, to the millisecond, also when it loses something, and so
    /// is another display behind it. All keys are gone at the end.
    func testAMacThatNeverSaysAnything() {
        var shown: [[Int]] = [], asked: [[Int]] = []
        for offered in [nil, 4 * Self.second] as [UInt64?] {
            let text = offered == nil ? "without the offer" : "with it"
            let run = session(offered: offered)
            run.road = Road { datagram, time in
                guard case .strip(_, 1, _, _, false) = datagram.label else { return .arrives }
                return time > MediaRun.begin + 40 * Self.second && time < MediaRun.begin + 40_020 * Self.ms ? .lost : .arrives
            }
            var before: [() -> PacketCipher?] = [], behind: [() -> PacketCipher?] = []
            run.at(64 * Self.second) { [self] run in
                XCTAssertTrue(run.isUpToDate, text)
                XCTAssertEqual(run.requests.count, 1, "\(text): \(run.requests)")
                XCTAssertEqual(Set(run.stats.map(\.figures.isRateLowered)), [false], text)
                before = ciphers(run.rules)
                XCTAssertEqual(before.count, offered == nil ? 6 : 12, text)
                run.act { run, _ in run.rules.displayChanges(true, at: run.now) }
                let display = MediaMac.Keys(seed: 100)
                run.mac.restart(film: film, seed: 78, at: run.now + 110 * Self.ms, keys: display)
                run.act { $0.rules.begin(.init(keys: display.offered, size: Self.tall), at: $0.now, &$1) }
                behind = ciphers(run.rules)
                XCTAssertEqual(behind.count, 12, text)
            }
            run.run(until: 70 * Self.second)
            check(run, text)
            XCTAssertEqual(run.takenAt, [], text)
            XCTAssertEqual(run.rules.counts.refused, 0, text)
            XCTAssertTrue(run.isUpToDate, text)
            XCTAssertEqual(run.sizes, [Self.size, Self.tall], text)
            XCTAssertEqual(run.shown.filter(\.isFirst).map(\.picture.round), [0, 1], text)
            XCTAssertEqual(before.count { $0() != nil }, 0, text)
            run.rules.end()
            XCTAssertEqual(behind.count { $0() != nil }, 0, text)
            shown.append(run.shown.map { since($0.time) })
            asked.append(run.requests.map(\.time))
        }
        XCTAssertEqual(shown[0], shown[1])
        XCTAssertEqual(asked[0], asked[1])
    }

    /// However late the Mac takes it, it is followed as one that takes it in the
    /// 0.14 seconds that were seen, whenever its answer comes: at once, right
    /// before the picture, or behind it.
    func testAMacThatTakesItLate() throws {
        for taken in [140, 3_200, 5_000, 20_000] as [UInt64] {
            for answered in [117, taken - 50, taken + 300] {
                let text = "the picture after \(taken) ms, the answer after \(answered)"
                let run = session(taken: taken * Self.ms)
                run.at((4_000 + answered) * Self.ms) { run in run.act { run, _ in run.rules.answered(at: run.now) } }
                run.at((3_995 + taken) * Self.ms) { run in
                    XCTAssertEqual(run.takenAt, [], text)
                    XCTAssertTrue(run.isUpToDate, text)
                }
                run.run(until: (12_000 + taken) * Self.ms)
                check(run, text)
                XCTAssertEqual(run.rules.counts.refused, 0, text)
                XCTAssertEqual(run.requests.count, 0, text)
                XCTAssertEqual(run.takenAt.count, 1, text)
                XCTAssertEqual(Double(since(try XCTUnwrap(run.takenAt.first))), Double(4_010 + taken), accuracy: 20, text)
                XCTAssertLessThan(longestGap(run, from: Self.second), 60, text)
                XCTAssertEqual(run.shown.filter(\.isFirst).count, 1, text)
                XCTAssertEqual(run.shown.last?.picture.round, 1, text)
                XCTAssertTrue(run.isUpToDate, text)
                XCTAssertTrue(try XCTUnwrap(run.stats.last).figures.isRateLowered, text)
            }
        }
    }

    /// A refusal, and an answer without the picture: the keys go at once, however
    /// late it comes.
    func testARefusalLetsTheNewKeysGo() {
        for refused in [300, 26_000] as [UInt64] {
            let run = session()
            run.at((4_000 + refused) * Self.ms) { run in
                run.act { run, _ in run.rules.rateRefused(at: run.now) }
            }
            run.at((4_010 + refused) * Self.ms) { [self] in XCTAssertFalse(believes(Self.new, 1, $0), "\(refused)") }
            run.run(until: 40 * Self.second)
            check(run, "\(refused)")
            XCTAssertTrue(run.hasShownAll, "\(refused)")
            XCTAssertEqual(run.takenAt, [], "\(refused)")
        }
    }

    /// Something was heard under the new keys, and no packet of the picture yet:
    /// not even a refusal takes them away then, and the video that comes under
    /// them later is shown.
    func testKeysThatWereHeardAreKept() {
        for flow in MediaChannel.allCases {
            for isRefused in [false, true] {
                let text = "\(flow), refused \(isRefused)"
                let run = session()
                run.at(4_500 * Self.ms) { [self] in XCTAssertTrue(believes(Self.new, 1, on: flow, $0), text) }
                if isRefused { run.at(4_600 * Self.ms) { $0.act { run, _ in run.rules.rateRefused(at: run.now) } } }
                run.at(8 * Self.second) { [self] run in
                    XCTAssertTrue(run.isUpToDate, text)
                    XCTAssertEqual(run.takenAt, [], text)
                    XCTAssertFalse(run.stats.last!.figures.isRateLowered, text)
                    take(run)
                }
                run.run(until: 14 * Self.second)
                XCTAssertNil(run.failure?.failure, text)
                XCTAssertEqual(run.needless, [], text)
                XCTAssertTrue(run.isUpToDate, text)
                XCTAssertEqual(run.shown.last?.picture.round, 1, text)
                XCTAssertEqual(run.takenAt.count, 1, text)
            }
        }
    }

    /// The network is gone when the offer leaves: the Mac reads it when it is
    /// back, and takes it.
    func testAGapOfTheNetworkIsNotTheMacsAnswer() {
        for end in [8, 20, 40] as [UInt64] {
            let run = session()
            run.cutOff(from: 3_950 * Self.ms, to: end * Self.second)
            run.at(end * Self.second + 300 * Self.ms) { [self] in take($0) }
            run.run(until: (end + 6) * Self.second)
            XCTAssertEqual(run.allProblems, [], "\(end)")
            XCTAssertNil(run.failure?.failure, "\(end)")
            XCTAssertEqual(run.takenAt.count, 1, "\(end)")
            XCTAssertTrue(run.isUpToDate, "\(end)")
            XCTAssertEqual(run.shown.last?.picture.round, 1, "\(end)")
        }
    }

    // MARK: Displays

    /// The display sleeps while the offer is out, and wakes as it was. Then the
    /// offer is still out: the Mac takes it in that sleep, long behind it, or
    /// never.
    func testADisplayThatSleepsMeanwhile() {
        for taken in [5, 40, nil] as [UInt64?] {
            let text = "taken after \(taken.map { "\($0)" } ?? "no") seconds"
            let run = session()
            run.at(5 * Self.second) { run in
                run.act { run, _ in run.rules.displayChanges(true, at: run.now) }
                guard taken != 5 else { return }
                run.mac.standsStill = { $0 > MediaRun.begin + 5 * Self.second && $0 < MediaRun.begin + 20 * Self.second }
            }
            run.at(20 * Self.second) { $0.act { run, _ in run.rules.displayChanges(false, at: run.now) } }
            if let taken { run.at(taken * Self.second + Self.ms) { [self] in take($0) } }
            run.run(until: 50 * Self.second)
            check(run, text)
            XCTAssertEqual(run.takenAt.count, taken == nil ? 0 : 1, text)
            XCTAssertEqual(run.shown.last?.picture.round, taken == nil ? 0 : 1, text)
            XCTAssertTrue(run.isUpToDate, text)
        }
    }

    /// An offer for another display takes its place, whether that has the size
    /// there was or not, and nothing more is said about the other one.
    func testAnotherDisplayTakesItsPlace() {
        for size in [Self.size, Self.tall] {
            let run = session()
            let display = MediaMac.Keys(seed: 100)
            run.at(5 * Self.second) { [self] run in
                run.act { run, _ in run.rules.displayChanges(true, at: run.now) }
                run.mac.restart(film: film, seed: 78, at: run.now + 110 * Self.ms, keys: display)
                let round = MediaReceiver.Round(keys: display.offered, size: size, isLow: true)
                run.act { $0.rules.begin(round, at: $0.now, &$1) }
                XCTAssertFalse(believes(Self.new, 1, run))
                // One that crosses it on the way is not to this one.
                run.act { run, _ in run.rules.rateRefused(at: run.now) }
            }
            run.run(until: 15 * Self.second)
            check(run)
            XCTAssertEqual(run.takenAt, [])
            XCTAssertEqual(run.sizes, [Self.size, size])
            XCTAssertEqual(run.shown.filter(\.isFirst).map(\.picture.round), [0, 1])
            XCTAssertTrue(run.isUpToDate)
            XCTAssertTrue(run.stats.last!.figures.isRateLowered)
        }
    }

    /// It has begun, and has no picture on the screen yet, when another display is
    /// offered for: its keys stay until that one begins, and that one waits for
    /// nothing.
    func testAnotherDisplayRightBehindItsBeginning() {
        for isGiven in [false, true] {
            for size in [Self.size, Self.tall] {
                let text = "the decoder has a strip \(isGiven), \(size.height) rows"
                let run = session()
                run.at(4_900 * Self.ms) { $0.decodingTime = isGiven ? 300 * Self.ms : 5 * Self.ms }
                if !isGiven { run.road = Self.withoutAWholeStrip(from: 5 * Self.second, to: 5_100 * Self.ms) }
                run.at(5 * Self.second) { [self] in take($0) }
                run.at(5_100 * Self.ms) { [self] run in
                    XCTAssertEqual(run.takenAt.count, 1, text)
                    XCTAssertEqual(run.sizes.count, isGiven ? 2 : 1, text)
                    // Its video goes on until the Mac has read this offer.
                    let display = MediaMac.Keys(seed: 100)
                    let round = MediaReceiver.Round(keys: display.offered, size: size, isLow: true)
                    run.act { $0.rules.begin(round, at: $0.now, &$1) }
                    XCTAssertTrue(believes(Self.new, 1_000, run), text)
                    run.mac.restart(film: film, seed: 78, at: run.now + 110 * Self.ms, keys: display)
                }
                run.at(5_300 * Self.ms) { [self] run in
                    run.decodingTime = 5 * Self.ms
                    XCTAssertFalse(believes(Self.new, 1_001, run), text)
                }
                run.run(until: 10 * Self.second)
                check(run, text)
                XCTAssertEqual(run.sizes.last, size, text)
                XCTAssertTrue(run.isUpToDate, text)
                XCTAssertEqual(run.shown.last?.picture.round, 2, text)
            }
        }
    }

    /// Its picture comes only when another display has been offered for: it is
    /// shown until the Mac has read that offer, and is not what counts.
    func testItsPictureBehindAnOfferForAnotherDisplay() {
        let run = session()
        run.at(4_500 * Self.ms) { [self] in XCTAssertTrue(believes(Self.new, 1, $0)) }
        run.at(4_600 * Self.ms) { [self] in take($0) }
        run.at(4_601 * Self.ms) { run in
            let display = MediaMac.Keys(seed: 100)
            let round = MediaReceiver.Round(keys: display.offered, size: Self.tall, isLow: true)
            run.act { $0.rules.begin(round, at: $0.now, &$1) }
            run.at(4_750 * Self.ms) { run in
                XCTAssertEqual(run.shown.last?.picture.round, 1)
                run.mac.restart(film: self.film, seed: 78, at: run.now, keys: display)
            }
        }
        run.run(until: 10 * Self.second)
        XCTAssertEqual(run.allProblems, [])
        XCTAssertNil(run.failure?.failure)
        XCTAssertEqual(run.takenAt, [])
        XCTAssertTrue(run.isUpToDate)
        XCTAssertEqual(run.shown.last?.picture.round, 2)
        XCTAssertEqual(run.shown.filter(\.isFirst).map(\.picture.round), [0, 2])
    }

    // MARK: Keys

    /// Everything that was made of a round's keys, found through the rules' own
    /// parts: what one lets go wipes itself (`PacketCipher`).
    private func ciphers(_ rules: MediaRules) -> [() -> PacketCipher?] {
        var found: [() -> PacketCipher?] = []
        func look(_ value: Any, _ depth: Int) {
            if let cipher = value as? PacketCipher { return found.append { [weak cipher] in cipher } }
            guard depth < 8 else { return }
            for child in Mirror(reflecting: value).children { look(child.value, depth + 1) }
        }
        for child in Mirror(reflecting: rules).children where child.label == "rounds" { look(child.value, 0) }
        return found
    }

    /// The offer's own keys at once, and what was made of them when their round
    /// is let go, which is as soon as nobody needs it.
    func testTheKeysAreWiped() {
        func bytes(_ keys: MediaOffer.Keys) -> [UInt8] {
            keys.soundUp.bytes + keys.soundDown.bytes + keys.pictureUp.bytes + keys.pictureDown.bytes
        }
        /// How many are left of these.
        func left(_ ciphers: [() -> PacketCipher?]) -> Int { ciphers.count { $0() != nil } }
        for end in ["taken", "ignored", "refused", "another display", "the end"] {
            let run = session(offered: nil)
            run.run(until: 3_900 * Self.ms)
            let old = ciphers(run.rules)
            // Two for each opener and one for each sealer.
            XCTAssertEqual(old.count, 6, end)
            let keys = Self.new.offered
            run.act { $0.rules.begin(.init(keys: keys, size: Self.size, isLow: true, isForRate: true), at: $0.now, &$1) }
            XCTAssertTrue(bytes(keys).allSatisfy { $0 == 0 }, end)
            let new = Array(ciphers(run.rules).dropFirst(6))
            XCTAssertEqual([left(old), new.count, left(new)], [6, 6, 6], end)
            switch end {
            case "taken":
                run.at(3_950 * Self.ms) { [self] in take($0) }
                run.run(until: 3_990 * Self.ms)
                XCTAssertEqual([left(old), left(new)], [0, 6], end)
                run.rules.end()
            case "ignored":
                run.run(until: 64 * Self.second)
                XCTAssertEqual([left(old), left(new)], [6, 6], end)
                run.rules.end()
            case "refused":
                run.act { run, _ in run.rules.rateRefused(at: run.now) }
                XCTAssertEqual([left(old), left(new)], [6, 0], end)
                run.rules.end()
            case "another display":
                run.act { $0.rules.begin(.init(keys: MediaMac.Keys(seed: 3).offered, size: Self.tall), at: $0.now, &$1) }
                XCTAssertEqual([left(old), left(new)], [6, 0], end)
                run.rules.end()
            default:
                run.rules.end()
            }
            XCTAssertEqual([left(old), left(new)], [0, 0], end)
        }
        // One that comes behind the end.
        let over = session()
        over.rules.end()
        let late = Self.new.offered
        over.act { $0.rules.begin(.init(keys: late, size: Self.size, isLow: true, isForRate: true), at: $0.now, &$1) }
        XCTAssertTrue(bytes(late).allSatisfy { $0 == 0 })
    }
}

/// The same offer where the undamaged strips go on behind a loss (26.3, item 14):
/// nothing that is so without it changes.
final class LowerRateWholeStripsTests: LowerRateRulesTests {
    private static let woven = Film.woven()
    private var isRead = true
    override var film: Film { isRead ? Self.woven : .long }

    /// A weak network: single strips are lost all the time, before the offer, while
    /// it is out and behind it. The pictures are shown all the same, of the old video
    /// and of the new one. If nobody can read the heads, more than a third is not.
    func testSingleLossesAllTheTime() {
        for seed in 1...6 as ClosedRange<UInt64> {
            for isRead in [true, false] {
                self.isRead = isRead
                let text = "seed \(seed), heads read \(isRead)"
                let run = session(seed: seed, taken: 140 * Self.ms)
                run.road = Road { datagram, _ in
                    guard case .strip(let picture, let place, _, _, let isKey) = datagram.label else { return .arrives }
                    return !isKey && picture > 20 && picture % 23 == Int(seed) && place == 1 + picture / 23 % 3 ? .lost : .arrives
                }
                run.run(until: 12 * Self.second)
                check(run, text)
                XCTAssertEqual(run.takenAt.count, 1, text)
                XCTAssertTrue(run.isUpToDate, text)
                XCTAssertEqual(run.shown.last?.picture.round, 1, text)
                let shown = Set(run.shown.map(\.picture.number))
                let first = run.shown.first { $0.picture.round == 1 }?.picture.number ?? .max
                // The old video's last ones, which waited for a lost packet when the
                // new video came, are not shown behind it.
                let missing = (0..<(shown.max() ?? 0)).filter { !shown.contains($0) && !(first - 4..<first).contains($0) }
                if isRead { XCTAssertEqual(missing, [], text) } else { XCTAssertGreaterThan(missing.count, 200, text) }
                // What is left is the wait for a packet that may be late (row 63).
                if isRead { XCTAssertLessThan(longestGap(run, from: Self.second), 90, text) }
                XCTAssertEqual(Set(run.patched.map(\.picture.round)), [0, 1], text)
            }
        }
    }
}
