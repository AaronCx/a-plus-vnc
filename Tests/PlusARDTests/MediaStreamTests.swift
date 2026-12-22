import Foundation
import XCTest
@testable import PlusARD

/// Whole streams over a made-up network, compared with what was sent
/// (docs/protocol/ard.md 23.3 and 26). Every stream is made from a seed, and
/// a failure names it. All counters begin close to their end.
final class MediaStreamTests: XCTestCase {
    private static let ms: UInt64 = 1_000_000
    private static let interval = 16 * ms

    private struct Network {
        /// The longest a packet may take more than another, in milliseconds.
        var jitter: UInt64
        /// Of a thousand packets, so many.
        var doubled: UInt64 = 0
        var lost: UInt64 = 0
        /// Of a hundred pictures, so many lose twelve packets in a row.
        var bursts: UInt64 = 0
    }

    private struct Arrival {
        var time: UInt64
        /// Its place in all that were made.
        var packet: Int
    }

    private struct Given {
        var strip: VideoStrip
        var time: UInt64
    }

    private struct Outcome {
        var maker: VideoMaker
        var arrivals: [Arrival] = []
        var strips: [Given] = []
        var ends: [(end: VideoPictureEnd, time: UInt64)] = []
        var losses: [VideoLoss] = []
        var assembler: PictureAssembler
    }

    private func run(_ seed: UInt64, _ network: Network, pictures: Int = 60) -> Outcome {
        var random = SplitMix64Local(seed: seed)
        func below(_ count: UInt64) -> UInt64 { random.next() % count }
        var maker = VideoMaker(firstSource: 0xffff_fffd, sequence: UInt16(65_400 + below(130)),
                               number: UInt16(65_300 + below(230)), timeStamp: .max - UInt32(below(60_000)))
        var arrivals: [Arrival] = []
        let start = 1_000 * Self.ms
        // The very first packets have none before them that could show
        // their order.
        let safe = network.lost == 0 ? 3 : 1
        for picture in 0..<pictures {
            let isKey = picture == 0 || below(12) == 0
            // One unit in a strip, as a Mac has it, and at times more.
            let sizes = (0..<4).map { _ in
                (0...(below(4) == 0 ? below(3) : 0)).map { _ in 6 + Int(below(3_000)) }
            }
            let first = maker.packets.count
            maker.picture(key: isKey, sizes: sizes)
            let sent = start + UInt64(picture) * Self.interval
            let hasBurst = picture > 0 && below(100) < network.bursts
            let burst = hasBurst ? first + Int(below(20)) : 0
            for index in first..<maker.packets.count {
                let isSafe = picture < safe
                let isInBurst = hasBurst && (burst..<(burst + 12)).contains(index)
                if !isSafe, below(1_000) < network.lost || isInBurst { continue }
                let time = sent + UInt64(index - first) * 10_000
                arrivals.append(Arrival(time: time + (isSafe ? 0 : below(network.jitter * Self.ms + 1)), packet: index))
                if !isSafe, below(1_000) < network.doubled {
                    arrivals.append(Arrival(time: time + below(2 * Self.interval), packet: index))
                }
            }
        }
        arrivals.sort { ($0.time, $0.packet) < ($1.time, $1.packet) }

        var out = Outcome(maker: maker, arrivals: arrivals, assembler: PictureAssembler())
        func take(_ events: [VideoEvent], _ time: UInt64) {
            for event in events {
                switch event {
                case .strip(let strip): out.strips.append(Given(strip: strip, time: time))
                case .pictureEnd(let end): out.ends.append((end, time))
                case .keyPictureNeeded(let loss): out.losses.append(loss)
                }
            }
        }
        for arrival in arrivals {
            while let due = out.assembler.deadline, due < arrival.time { take(out.assembler.expire(at: due), due) }
            take(out.assembler.receive(maker.packets[arrival.packet].packet, at: arrival.time), arrival.time)
        }
        while let due = out.assembler.deadline { take(out.assembler.expire(at: due), due) }
        return out
    }

    /// Finds the sent strip of each given one and checks that they are the
    /// same byte for byte, and come in the order they were sent in.
    private func places(_ out: Outcome, _ name: String) -> [Int]? {
        var found: [Int] = []
        for given in out.strips {
            let units = given.strip.units.map(\.bytes)
            guard let at = out.maker.strips.firstIndex(where: {
                $0.timeStamp == given.strip.timeStamp && $0.place == given.strip.place
            }) else {
                XCTFail("\(name): a strip that nobody sent")
                return nil
            }
            let sent = out.maker.strips[at]
            // Behind a hole the parameter sets may be missing, but not in the
            // key strip.
            let withoutSets = Array(sent.units.drop { (32...34).contains($0[0] >> 1) })
            guard units == sent.units || units == withoutSets && !sent.isKey, given.strip.isKey == sent.isKey else {
                XCTFail("\(name): strip \(at) is not what was sent")
                return nil
            }
            guard found.last.map({ $0 < at }) ?? true else {
                XCTFail("\(name): strip \(at) after \(found.last ?? 0)")
                return nil
            }
            found.append(at)
        }
        return found
    }

    /// Late packets that come in time, and packets that come twice, leave no
    /// trace: every strip, in order, and every picture whole.
    func testLateAndDoubledPacketsLeaveNoTrace() {
        for seed in 0..<40 as Range<UInt64> {
            let name = "\(seed)"
            let out = run(seed, Network(jitter: 45, doubled: 100))
            XCTAssertEqual(out.losses, [], name)
            guard places(out, name) == Array(out.maker.strips.indices) else {
                XCTFail("\(name): strips")
                continue
            }
            XCTAssertTrue(out.strips.allSatisfy { !$0.strip.followsLoss }, name)
            XCTAssertTrue(out.ends.allSatisfy(\.end.isWhole), name)
            // One end for each picture.
            XCTAssertEqual(out.ends.map(\.end.timeStamp), out.maker.strips.filter { $0.place == 0 }.map(\.timeStamp), name)
            XCTAssertFalse(out.assembler.needsKeyPicture, name)
            XCTAssertEqual(out.assembler.bytesHeld, 0, name)
        }
    }

    /// With losses: nothing is given out that was not sent like that, a
    /// strip that is said to be good is good, and no wait is too long.
    func testLossesAreNeverHidden() {
        var given = 0, sent = 0, flagged = 0
        for seed in 0..<150 as Range<UInt64> {
            let network = Network(jitter: seed % 3 * 20, doubled: 50, lost: [5, 20, 100][Int(seed % 5) % 3],
                                  bursts: seed % 2 * 10)
            let out = run(seed, network, pictures: 100)
            let name = "\(seed)"
            guard let places = places(out, name) else { return }
            given += places.count
            sent += out.maker.strips.count
            flagged += out.strips.filter(\.strip.followsLoss).count
            checkCompleteness(out, places, name)
            checkWaits(out, places, name)
            XCTAssertNil(out.assembler.deadline, name)
            XCTAssertEqual(out.assembler.bytesHeld, 0, name)
        }
        XCTAssertGreaterThan(given, sent / 2)
        XCTAssertGreaterThan(flagged, 0)
    }

    /// What is told of each strip and each picture is what is so.
    private func checkCompleteness(_ out: Outcome, _ places: [Int], _ name: String) {
        let strips = out.maker.strips
        let isGiven = Set(places)
        func firstMissing(upTo last: Int) -> Int? {
            guard let key = strips[...last].lastIndex(where: \.isKey) else { return 0 }
            return (key...last).first { !isGiven.contains($0) }
        }
        for (given, at) in zip(out.strips, places) {
            let missing = firstMissing(upTo: at)
            if !given.strip.followsLoss, let missing {
                return XCTFail("\(name): strip \(at) is said to follow no loss, but \(missing) is missing")
            }
        }
        for (end, _) in out.ends {
            guard let last = strips.lastIndex(where: { $0.timeStamp == end.timeStamp }) else { return XCTFail(name) }
            let missing = firstMissing(upTo: last)
            if end.isWhole, let missing {
                return XCTFail("\(name): picture \(strips[last].picture) is said to be whole, but \(missing) is missing")
            }
        }
        // A key picture all of whose first strip came is given out, or a
        // later one in its place.
        let arrived = Set(out.arrivals.map(\.packet))
        let keys = places.filter { strips[$0].isKey }
        for at in strips.indices where strips[at].isKey && strips[at].packets.allSatisfy(arrived.contains) {
            XCTAssertTrue(keys.contains { $0 >= at }, "\(name): key strip \(at) is not given out")
        }
    }

    /// Row 63: no strip waits longer than 50 ms from the time it was whole
    /// or, if it was whole before that, from the first packet of a later
    /// picture. At the end of the stream the silent line counts.
    private func checkWaits(_ out: Outcome, _ places: [Int], _ name: String) {
        var firstLater = [UInt64](repeating: .max, count: 101)
        for arrival in out.arrivals {
            let picture = out.maker.packets[arrival.packet].picture
            for earlier in 0..<picture { firstLater[earlier] = min(firstLater[earlier], arrival.time) }
        }
        let silent = (out.arrivals.last?.time ?? 0) + 200 * Self.ms
        for (given, at) in zip(out.strips, places) {
            let overtaken = firstLater[out.maker.strips[at].picture]
            let last = max(given.strip.lastArrival, overtaken == .max ? 0 : overtaken)
            XCTAssertLessThanOrEqual(given.time, overtaken == .max ? silent : last + 50 * Self.ms, "\(name): strip \(at)")
        }
    }

    /// The same packets at the same times give the same, also when the
    /// caller's timer is late.
    func testTheSameTwice() {
        for seed in 0..<10 as Range<UInt64> {
            let network = Network(jitter: 40, doubled: 50, lost: 30, bursts: 10)
            let one = run(seed, network), two = run(seed, network)
            XCTAssertEqual(one.strips.map(\.strip), two.strips.map(\.strip))
            XCTAssertEqual(one.ends.map(\.end), two.ends.map(\.end))
            XCTAssertEqual(one.losses, two.losses)
        }
    }
}
