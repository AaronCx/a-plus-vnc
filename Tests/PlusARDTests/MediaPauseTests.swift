import Foundation
import XCTest
@testable import PlusARD

/// A phone goes into a pocket, or an app stands still, and then it goes on
/// (docs/protocol/ard.md 29.4): what came meanwhile waits in the sockets, as
/// far as they had room for it, and is read in one moment.
final class MediaPauseTests: XCTestCase {
    private static let ms = MediaRun.ms
    private static let second = MediaMac.second

    // MARK: Pauses of every length

    enum Screen: String, CaseIterable {
        case moves
        /// For four seconds of the pause, and never again.
        case movesAtFirst = "moves 4 s"
        /// A picture now and then, five in a second.
        case types
        case stands
    }

    struct Pause {
        var seconds: UInt64
        var screen: Screen
        /// Of a hundred datagrams so many are lost, whichever way they go.
        var loss: UInt64
        var seed: UInt64
        /// What the picture's socket holds. A Mac's fill it within one to two
        /// seconds of a moving screen (21.5), those of `MediaMac` are fewer.
        var room = 400
        var decodingTime = 15 * MediaRun.ms
        /// The network goes with the app, five seconds later, and comes back
        /// so long behind it.
        var absence: UInt64 = 0
    }

    struct Outcome {
        var failure: MediaReceiver.Failure?
        /// From the wake on, or from the network's return behind it, until the
        /// screen shows what the Mac's showed then, or something later.
        var back: UInt64?
        /// The longest that a picture of the Mac's was not to be seen, nor a
        /// later one.
        var longest: UInt64 = 0
        /// Requests in the first two seconds.
        var asked = 0
        /// The shortest time between two requests.
        var spacing = UInt64.max
        var needless = 0
        var problems: [String] = []
        var isUpToDate = false
    }

    private static let film = Film.made(pictures: 3_000, groups: 3)

    /// Three or four seconds of a session, the pause, and `rest` behind it, of
    /// which nothing is lost in the last third.
    static func outcome(of pause: Pause, rest: UInt64 = 15 * second) -> Outcome {
        var random = SplitMix64Local(seed: pause.seed &* 77 &+ 5)
        let sleep = MediaRun.begin + 3 * second + random.next() % second
        let wake = sleep + pause.seconds * second
        let end = wake + rest
        let (screen, loss) = (pause.screen, pause.loss)
        let keys = random.next()

        var mac = MediaMac(film: film, seed: random.next(), begin: MediaRun.begin + 200 * ms)
        mac.goesOn = true
        mac.standsStill = { time in
            switch screen {
            case .moves: return false
            case .movesAtFirst: return time > sleep + 4 * second
            case .stands: return time > MediaRun.begin + 2 * second
            case .types:
                var key = SplitMix64Local(seed: keys ^ (time / (second / 60)))
                return time > MediaRun.begin + second && key.next() % 12 > 0
            }
        }
        let waits = (0..<64).map { _ in (40 + random.next() % 200) * ms }
        mac.answers = { waits[$0 % 64] }
        let run = MediaRun(mac: mac)
        let dice = Mutexed(random)
        let isLost: @Sendable (UInt64) -> Bool = { time in
            time > MediaRun.begin + second && time < end - rest / 3 && dice.next() % 100 < loss
        }
        let back = wake + pause.absence
        let isAway: @Sendable (UInt64) -> Bool = { back > wake && $0 > sleep + 5 * second && $0 < back }
        run.road = Road { _, time in isAway(time) || isLost(time) ? .lost : .arrives }
        run.back = Road { _, time in isAway(time) || isLost(time) ? .lost : .arrives }
        run.isAsleep = { $0 >= sleep && $0 < wake }
        run.room.picture = pause.room
        run.room.sound = 21_800
        run.decodingTime = pause.decodingTime
        run.decodingPace = 6 * ms
        run.decoderRoom = 18
        run.offer()
        run.run(until: end - MediaRun.begin)

        var outcome = Outcome(failure: run.failure?.failure, problems: run.allProblems, isUpToDate: run.isUpToDate)
        let last = run.mac.pictures.lastIndex { $0.time < back } ?? 0
        var next = run.shown.startIndex
        for picture in run.mac.pictures[last...] where picture.time < end - rest / 5 {
            while next < run.shown.endIndex, run.shown[next].picture.number < picture.number { next += 1 }
            let since = max(picture.time, back)
            let time = next < run.shown.endIndex ? max(run.shown[next].time, since) - since : end - since
            outcome.longest = max(outcome.longest, time)
            if picture.number == run.mac.pictures[last].number, next < run.shown.endIndex { outcome.back = time }
        }
        outcome.asked = run.asks.filter { $0 >= back && $0 < back + 2 * second }.count
        for (one, other) in zip(run.asks, run.asks.dropFirst()) { outcome.spacing = min(outcome.spacing, other - one) }
        outcome.needless = run.needless.count
        return outcome
    }

    /// The person has the picture back within two seconds, whatever the pause
    /// and whatever the screen did meanwhile, and the Mac is not asked more than
    /// a loss needs.
    func testVideoGoesOnAfterAPause() {
        // Early full sockets, late full ones, and a network that is back later
        // than the app: each of them takes its turn with each screen.
        var pauses: [Pause] = []
        for seconds in [10, 20, 60] as [UInt64] {
            for screen in Screen.allCases {
                for loss in [0, 2] as [UInt64] {
                    let turn = (Int(seconds / 10 + loss / 2) + pauses.count / 2) % 3
                    pauses.append(Pause(seconds: seconds, screen: screen, loss: loss, seed: seconds + loss,
                                        room: turn == 1 ? 21_800 : 400, absence: turn == 2 ? 2_500 * Self.ms : 0))
                }
            }
        }
        let outcomes = Gathered<[(Pause, Outcome)]>([])
        let all = pauses
        DispatchQueue.concurrentPerform(iterations: all.count) { index in
            let outcome = Self.outcome(of: all[index])
            outcomes.change { $0.append((all[index], outcome)) }
        }
        XCTAssertEqual(outcomes.value.count, pauses.count)
        for (pause, outcome) in outcomes.value {
            let text = "\(pause)"
            XCTAssertNil(outcome.failure, text)
            XCTAssertEqual(outcome.problems, [], text)
            XCTAssertEqual(outcome.needless, 0, text)
            XCTAssertTrue(outcome.isUpToDate, text)
            XCTAssertLessThan(outcome.back ?? .max, 2 * Self.second, text)
            XCTAssertGreaterThanOrEqual(outcome.spacing, 250 * Self.ms, text)
            // Without a loss one is enough, and while the network was away two
            // more can have been lost.
            XCTAssertLessThanOrEqual(outcome.asked, pause.loss > 0 ? 8 : pause.absence > 0 ? 3 : 1, text)
        }
    }

    /// Reports and requests go by the clock: one of each for all that waited,
    /// and not one for each second of it.
    func testWhatIsReadBehindAPauseIsOneMoment() {
        var mac = MediaMac(film: Self.film, begin: MediaRun.begin + 200 * Self.ms)
        mac.goesOn = true
        let run = MediaRun(mac: mac)
        let (sleep, wake) = (MediaRun.begin + 3 * Self.second, MediaRun.begin + 13 * Self.second)
        run.isAsleep = { $0 >= sleep && $0 < wake }
        run.room.picture = 400
        // Something is missing in what waits, and the end of it as well.
        run.road = Road { datagram, _ in
            if case .strip(200, _, _, _, _) = datagram.label { .lost } else { .arrives }
        }
        run.offer()
        run.run(until: 16 * Self.second)
        XCTAssertEqual(run.allProblems, [])
        XCTAssertEqual(run.needless, [])
        XCTAssertNil(run.failure?.failure)
        XCTAssertTrue(run.isUpToDate)
        for flow in MediaChannel.allCases {
            let first = run.sent.filter { $0.flow == flow && $0.time >= wake && $0.time < wake + 200 * Self.ms }
            XCTAssertLessThanOrEqual(first.count, 1, "\(flow)")
        }
        XCTAssertEqual(run.asks.count, 1)
    }

    /// A request went out just before the pause, and its answer is far back in
    /// what waits. Until that is read nobody asks again.
    func testTheAnswerIsInWhatWaited() {
        var mac = MediaMac(film: Self.film, begin: MediaRun.begin + 200 * Self.ms)
        mac.goesOn = true
        mac.answers = { _ in 4 * Self.second }
        let run = MediaRun(mac: mac)
        run.road = Road { datagram, _ in
            if case .strip(160, _, _, _, _) = datagram.label { .lost } else { .arrives }
        }
        run.isAsleep = { $0 >= MediaRun.begin + 3 * Self.second && $0 < MediaRun.begin + 13 * Self.second }
        run.offer()
        run.run(until: 16 * Self.second)
        XCTAssertEqual(run.allProblems, [])
        XCTAssertEqual(run.needless, [])
        XCTAssertNil(run.failure?.failure)
        XCTAssertEqual(run.asks.count, 1)
        XCTAssertTrue(run.isUpToDate)
    }

    /// Row 68 counts time in which strips come. Those that waited came long
    /// ago, and all of them are one gap: somebody types while the client is
    /// away, and one picture of it is lost.
    func testRowSixtyEightAndWhatWaited() {
        var mac = MediaMac(film: Self.film, begin: MediaRun.begin + 200 * Self.ms)
        mac.goesOn = true
        let (sleep, wake) = (MediaRun.begin + 3 * Self.second, MediaRun.begin + 63 * Self.second)
        mac.standsStill = { ($0 - MediaRun.begin) / (Self.second / 60) % 12 > 0 }
        let run = MediaRun(mac: mac)
        run.isAsleep = { $0 >= sleep && $0 < wake }
        run.road = Road { datagram, time in
            guard case .strip = datagram.label else { return .arrives }
            return time > sleep + 900 * Self.ms && time < sleep + 1_100 * Self.ms ? .lost : .arrives
        }
        run.offer()
        run.run(until: 66 * Self.second)
        XCTAssertEqual(run.allProblems, [])
        XCTAssertNil(run.failure?.failure)
        XCTAssertEqual(run.asks.count, 1)
        XCTAssertTrue(run.isUpToDate)
    }

    /// Row 94: the decoder's word that all is well waits as well, behind the
    /// packets.
    func testADecoderThatNobodyHeard() {
        var mac = MediaMac(begin: MediaRun.begin + 200 * Self.ms)
        mac.answers = { _ in 60 * Self.ms }
        let run = MediaRun(mac: mac)
        run.decodingTime = 150 * Self.ms
        run.road = Road { datagram, _ in
            if case .strip(100, 3, _, _, _) = datagram.label { .lost } else { .arrives }
        }
        // The key picture is with the decoder by now, and not out of it.
        run.at(2_067 * Self.ms) { run in run.act { run, _ in run.rules.decoderIsInTrouble(at: run.now) } }
        run.isAsleep = { $0 >= MediaRun.begin + 2_070 * Self.ms && $0 < MediaRun.begin + 2_900 * Self.ms }
        run.offer()
        run.run(until: 5 * Self.second)
        XCTAssertEqual(run.allProblems, [])
        XCTAssertEqual(run.asks.count, 1)
        XCTAssertEqual(run.needless, [])
        XCTAssertTrue(run.isUpToDate)
    }

    /// A receiver that is too slow for the stream has always something unread.
    /// It reports and asks all the same.
    func testAReceiverThatNeverCatchesUp() {
        var mac = MediaMac(film: Self.film, begin: MediaRun.begin + 200 * Self.ms)
        mac.goesOn = true
        let run = MediaRun(mac: mac)
        run.behind = 500 * Self.ms
        run.road = Road { datagram, _ in
            if case .strip(200, 1, _, _, _) = datagram.label { .lost } else { .arrives }
        }
        run.offer()
        run.run(until: 10 * Self.second)
        XCTAssertEqual(run.allProblems, [])
        XCTAssertNil(run.failure?.failure)
        XCTAssertEqual(run.asks.count, 1)
        XCTAssertTrue(run.isUpToDate)
        for flow in MediaChannel.allCases {
            XCTAssertGreaterThanOrEqual(run.sent.filter { $0.flow == flow }.count, 8, "\(flow)")
        }
    }
}

/// What several threads put together.
final class Gathered<Content>: @unchecked Sendable {
    private let lock = NSLock()
    private var content: Content

    init(_ content: Content) { self.content = content }

    var value: Content { lock.withLock { content } }

    func change(_ body: (inout Content) -> Void) { lock.withLock { body(&content) } }
}
