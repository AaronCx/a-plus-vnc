import Foundation
import XCTest
@testable import PlusARD

/// The assembler and a Mac together, as random walks over fifteen seconds: the
/// Mac sends sixty pictures a second and stands still at times, packets are
/// late, come twice and are lost, one by one and in bursts, the Mac's encoder
/// begins anew, and a caller asks for a key picture whenever
/// `needsKeyPicture` is true, but at most every 250 ms (docs/protocol/ard.md
/// 23.3, 26.3 and 26.5). Named and repeated like the inputs of
/// MediaFuzzTests, with the target `walk`.
///
/// What must come out: a bounded time after the last trouble every picture
/// is whole again, and nothing is hidden on the way.
final class MediaWalkTests: XCTestCase {
    private static let ms: UInt64 = 1_000_000
    /// A sixtieth of a second.
    private static let tick: UInt64 = 16_666_667
    private static let asking = 250 * ms
    /// The longest answer to a request, and how many in a row the Mac does
    /// not answer at all.
    private static let answer = 600 * ms
    private static let ignored = 2
    /// How late a packet may be.
    private static let jitter = 45 * ms
    /// From the last trouble to the last picture that is not whole: the loss
    /// is known after at most 200 ms, because the line may have fallen
    /// silent with it. Then come the requests, the answer, and the key
    /// picture itself.
    private static let bound = 200 * ms + UInt64(1 + ignored) * asking + answer + jitter + 2 * tick

    private struct Arrival {
        var time: UInt64
        var packet: Int
    }

    /// Which strips a decoder could use: it needs all of them, one behind
    /// the other, from a key strip on.
    private struct Decoder {
        var last: Int?

        mutating func take(_ index: Int, isKey: Bool) -> Bool {
            let isGood = isKey || last == index - 1
            last = isGood ? index : nil
            return isGood
        }
    }

    private struct Walk {
        var random: SplitMix64Local
        var maker: VideoMaker
        var assembler = PictureAssembler()
        var time = 1_000 * MediaWalkTests.ms
        /// What is on its way, in the order of arrival.
        var arrivals: [Arrival] = []
        var next = 0
        /// When the Mac answers requests.
        var answers: [UInt64] = []
        var ignored = 0
        var asked: UInt64?
        /// The last loss, new beginning, or end of a still screen.
        var trouble: UInt64 = 0
        /// The time each picture was sent at, and the time stamps of those
        /// that were shown whole.
        var sent: [(time: UInt64, timeStamp: UInt32, isDue: Bool)] = []
        var whole: Set<UInt32> = []
        var given: [(index: Int, isInPlace: Bool, followsLoss: Bool, isGood: Bool)] = []
        var decoder = Decoder()
        var problems: [String] = []
        /// Without new beginnings no strip is given out behind a later one.
        var isInOrder = true

        mutating func below(_ count: UInt64) -> UInt64 { random.next() % count }

        mutating func take(_ events: [VideoEvent]) {
            for event in events {
                switch event {
                case .strip(let strip):
                    guard let index = maker.strips.lastIndex(where: {
                        $0.timeStamp == strip.timeStamp && $0.source == strip.source
                    }), maker.strips[index].units.last == strip.units.last?.bytes else {
                        problems.append("a strip that nobody sent")
                        continue
                    }
                    if isInOrder, let last = given.last?.index, last >= index { problems.append("a strip out of order") }
                    let isGood = decoder.take(index, isKey: strip.isKey)
                    given.append((index, strip.place == maker.strips[index].place, strip.followsLoss, isGood))
                case .pictureEnd(let end):
                    if end.isWhole {
                        whole.insert(end.timeStamp)
                        // Until the key picture of a new group is here, its
                        // sources can look like others of the old one, but
                        // never like all four.
                        if !given.suffix(4).allSatisfy({ $0.isGood && $0.isInPlace }) {
                            problems.append("a whole picture that is not")
                        }
                    }
                case .keyPictureNeeded: break
                }
            }
        }

        /// Up to `end`, with the assembler's own deadlines and the caller's
        /// requests in between.
        mutating func pass(until end: UInt64) {
            while true {
                let arrival = next < arrivals.count ? arrivals[next].time : .max
                let due = assembler.deadline ?? .max
                guard min(arrival, due) < end else { break }
                if due < arrival {
                    take(assembler.expire(at: due))
                    if let deadline = assembler.deadline, deadline <= due { problems.append("a time that does not pass") }
                    ask(at: due)
                } else {
                    take(assembler.receive(maker.packets[arrivals[next].packet].packet, at: arrival))
                    next += 1
                    ask(at: arrival)
                }
                if problems.count > 3 { return }
            }
            time = end
            ask(at: end)
        }

        mutating func ask(at now: UInt64) {
            guard assembler.needsKeyPicture, asked.map({ now >= $0 + MediaWalkTests.asking }) ?? true else { return }
            asked = now
            // Only the first source sends key pictures, and nobody knows
            // whether a Mac answers when another one is named.
            guard assembler.firstSource == maker.sources[0] else { return }
            if ignored < MediaWalkTests.ignored, below(4) == 0 {
                ignored += 1
            } else {
                ignored = 0
                answers.append(now + 40 * MediaWalkTests.ms + below(560) * MediaWalkTests.ms)
            }
        }

        /// One picture on its way, with what befalls it.
        mutating func send(key: Bool, lost: UInt64, burst: Bool, jitter: UInt64, isDue: Bool) {
            let first = maker.packets.count
            let timeStamp = maker.timeStamp
            let sizes = (0..<4).map { place in [6 + Int(below(key && place == 0 ? 12_000 : 2_500))] }
            maker.picture(key: key, sizes: sizes)
            let count = UInt64(maker.packets.count - first)
            let start = burst ? first + Int(below(count)) : 0
            let length = burst ? Int(1 + below(2 * count)) : 0
            var isHit = false
            for index in first..<maker.packets.count {
                if below(1_000) < lost || (start..<(start + length)).contains(index) {
                    isHit = true
                    continue
                }
                let late = below(8) == 0 ? below(jitter + 1) : 0
                arrivals.append(Arrival(time: time + UInt64(index - first) * 5_000 + late, packet: index))
                if below(100) == 0 {
                    arrivals.append(Arrival(time: time + UInt64(index - first) * 5_000 + below(60 * MediaWalkTests.ms),
                                            packet: index))
                }
            }
            if isHit { trouble = time }
            sent.append((time, timeStamp, isDue && !isHit))
            arrivals[next...].sort { ($0.time, $0.packet) < ($1.time, $1.packet) }
        }
    }

    private func walk(_ random: SplitMix64Local, restarts: Bool, ticks: Int = 900) -> Walk {
        var random = random
        let first = random.next()
        var walk = Walk(random: random, maker: VideoMaker(
            firstSource: first % 2 == 0 ? 0xffff_fffe : 0x5000, sequence: UInt16(truncatingIfNeeded: first >> 8),
            number: UInt16(truncatingIfNeeded: first >> 24), timeStamp: UInt32(truncatingIfNeeded: first >> 32)))
        walk.isInOrder = !restarts
        // The very first packets may change places, and then their strip has
        // no beginning.
        walk.trouble = walk.time
        let jitter = [0, 10, 45][Int(walk.below(3))] * Self.ms
        let lost = [0, 5, 30][Int(walk.below(3))] as UInt64
        // Rough for a time, and then calm to the end.
        let rough = 200 + Int(walk.below(200))
        var stillUntil = 0
        var needsKey = true
        for index in 0..<ticks {
            let isRough = index < rough
            var isAnew = false
            if restarts, isRough, index > 0, index == 1 || walk.below(120) == 0 {
                // The first new beginning is right behind the first picture.
                isAnew = true
                walk.trouble = walk.time
                let number = UInt16(truncatingIfNeeded: walk.random.next())
                switch walk.below(5) {
                case 0: walk.maker.restart(number: walk.maker.number &- 20_000)
                case 1: walk.maker.restart(number: number)
                case 2: walk.maker.restart(number: number, timeStamp: UInt32(truncatingIfNeeded: walk.random.next()))
                case 3:
                    // Close to the old ones.
                    walk.maker.restart(firstSource: walk.maker.sources[0] &+ UInt32(walk.below(12)) &- 6, number: number)
                default:
                    walk.maker.restart(firstSource: UInt32(truncatingIfNeeded: walk.random.next()), number: number)
                }
                // Most of them with a key picture, and at times with two.
                needsKey = walk.below(4) != 0
                if walk.below(3) == 0 { walk.answers.append(walk.time + Self.tick) }
            }
            if let due = walk.answers.firstIndex(where: { $0 <= walk.time }) {
                walk.answers.remove(at: due)
                needsKey = true
            }
            if index > stillUntil, index < ticks - 250, walk.below(150) == 0 {
                // A still screen, of up to two seconds. A picture that was
                // lost with all its packets shows only when it is over.
                stillUntil = index + Int(walk.below(120))
            }
            if index >= stillUntil || needsKey || isAnew {
                if index == stillUntil, stillUntil > 0 { walk.trouble = max(walk.trouble, walk.time) }
                let burst = isRough && walk.below(index == 0 ? 3 : 40) == 0
                walk.send(key: needsKey, lost: isRough ? lost : 0, burst: burst, jitter: jitter,
                          isDue: walk.time > walk.trouble + Self.bound)
                needsKey = false
            }
            walk.pass(until: walk.time + Self.tick)
            if walk.problems.count > 3 { break }
        }
        walk.pass(until: walk.time + 2_000 * Self.ms)
        return walk
    }

    private func check(_ walk: Walk, exact: Bool, _ name: String) {
        XCTAssertEqual(walk.problems, [], name)
        var due = 0, missing = 0
        for (index, picture) in walk.sent.enumerated() where picture.isDue {
            // A loss or a new beginning right behind it may still break it.
            guard !walk.sent[index...].prefix(8).contains(where: { !$0.isDue }) else { continue }
            due += 1
            if !walk.whole.contains(picture.timeStamp) { missing += 1 }
        }
        XCTAssertGreaterThan(due, 0, name)
        XCTAssertEqual(missing, 0, "\(name): of \(due) pictures long after the last trouble")
        XCTAssertFalse(walk.assembler.needsKeyPicture, name)
        XCTAssertNil(walk.assembler.deadline, name)
        XCTAssertEqual(walk.assembler.bytesHeld, 0, name)
        // Whether something is missing is told of every strip, and never
        // hidden.
        XCTAssertEqual(walk.given.filter { !$0.followsLoss && !$0.isGood && $0.isInPlace }.count, 0,
                       "\(name): hidden losses")
        if exact {
            XCTAssertEqual(walk.given.filter { $0.followsLoss && $0.isGood }.count, 0, "\(name): losses that are none")
        }
    }

    func testWholePicturesComeAgainAfterLosses() {
        MediaFuzzTests.each("walk", share: 10) { random, name in
            check(walk(random, restarts: false), exact: true, name)
        }
    }

    func testWholePicturesComeAgainAfterNewBeginnings() {
        MediaFuzzTests.each("rewalk", share: 10) { random, name in
            check(walk(random, restarts: true), exact: false, name)
        }
    }
}
