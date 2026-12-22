import Foundation
import XCTest
@testable import PlusARD

/// Putting packets in order (docs/protocol/ard.md 23.3, item 1; 32.4, rows
/// 58 and 61 to 63).
final class PacketOrderTests: XCTestCase {
    private static let ms: UInt64 = 1_000_000

    /// A packet whose content is its own number.
    static func packet(_ sequence: Int, source: UInt32 = 1, bytes: Int = 2, ahead: Int? = nil) -> MediaPacket {
        let number = UInt16(truncatingIfNeeded: sequence)
        var raw: [UInt8] = [0x80, 100]
        ARDNumbers.append(number, to: &raw)
        ARDNumbers.append(UInt32(0), to: &raw)
        ARDNumbers.append(source, to: &raw)
        ARDNumbers.append(number, to: &raw)
        raw += [UInt8](repeating: 0, count: max(0, bytes - 2))
        guard let packet = try? MediaPacket(opened: raw, ahead: ahead) else { preconditionFailure("a packet of the test's own") }
        return packet
    }

    /// Items in words: the number of a packet, or `-n` for n lost.
    private func words(_ items: [PacketOrder.Item]) -> [String] {
        items.map { item in
            switch item {
            case .packet(let packet, _): "\(packet.header.sequence)"
            case .lost(_, let count): "-\(count)"
            }
        }
    }

    private struct Run {
        var order: PacketOrder
        var items: [PacketOrder.Item] = []
        init(_ limits: ARDLimits = .standard) { order = PacketOrder(limits: limits) }
        mutating func receive(_ sequence: Int, at time: UInt64 = 0, source: UInt32 = 1, bytes: Int = 2) {
            order.receive(PacketOrderTests.packet(sequence, source: source, bytes: bytes), at: time, into: &items)
        }
        mutating func taken() -> [PacketOrder.Item] {
            defer { items = [] }
            return items
        }
    }

    // MARK: Order

    func testPacketsInOrderGoOnAtOnce() {
        var run = Run()
        for sequence in 5...9 {
            run.receive(sequence)
            XCTAssertEqual(words(run.taken()), ["\(sequence)"])
            XCTAssertNil(run.order.deadline)
        }
    }

    func testAHoleIsWaitedForAndFilled() {
        var run = Run()
        run.receive(1)
        run.receive(4, at: 3 * Self.ms)
        run.receive(3, at: 4 * Self.ms)
        XCTAssertEqual(words(run.taken()), ["1"])
        XCTAssertEqual(run.order.deadline, 53 * Self.ms)
        XCTAssertEqual(run.order.packetsWaiting, 2)
        run.receive(2, at: 5 * Self.ms)
        XCTAssertEqual(words(run.taken()), ["2", "3", "4"])
        XCTAssertNil(run.order.deadline)
        XCTAssertEqual(run.order.packetsWaiting, 0)
        XCTAssertEqual(run.order.bytesWaiting, 0)
    }

    func testTheSecondHoleHasAWaitOfItsOwn() {
        var run = Run()
        run.receive(1)
        run.receive(3, at: 10 * Self.ms)
        run.receive(5, at: 20 * Self.ms)
        XCTAssertEqual(run.order.deadline, 60 * Self.ms)
        run.order.expire(at: 60 * Self.ms - 1, into: &run.items)
        XCTAssertEqual(words(run.taken()), ["1"])
        run.order.expire(at: 60 * Self.ms, into: &run.items)
        XCTAssertEqual(words(run.taken()), ["-1", "3"])
        XCTAssertEqual(run.order.deadline, 70 * Self.ms)
        run.receive(4, at: 65 * Self.ms)
        XCTAssertEqual(words(run.taken()), ["4", "5"])
        // The first hole's packet comes after all: too late.
        run.receive(2, at: 66 * Self.ms)
        XCTAssertEqual(run.taken(), [])
        XCTAssertEqual(run.order.dropped, 1)
    }

    /// The caller may call late: every hole whose time is over goes at
    /// once.
    func testSeveralHolesInOneCall() {
        var run = Run()
        for sequence in [1, 3, 5, 9] { run.receive(sequence) }
        run.order.expire(at: .max, into: &run.items)
        XCTAssertEqual(words(run.taken()), ["1", "-1", "3", "-1", "5", "-3", "9"])
    }

    func testDoublesAreDropped() {
        var run = Run()
        for sequence in [1, 1, 2, 4, 4, 1, 3, 3, 4] { run.receive(sequence) }
        XCTAssertEqual(words(run.taken()), ["1", "2", "3", "4"])
        XCTAssertEqual(run.order.dropped, 5)
        XCTAssertEqual(run.order.bytesWaiting, 0)
    }

    func testTheNumbersBeginAnew() {
        var run = Run()
        for sequence in [0xfffd, 0xffff, 0x1_0001, 0x1_0000, 0xfffe, 0x1_0002] { run.receive(sequence) }
        XCTAssertEqual(words(run.taken()), ["65533", "65534", "65535", "0", "1", "2"])
    }

    func testEachSourceHasItsOwnOrder() {
        var run = Run()
        run.receive(10, source: 1)
        run.receive(500, source: 2)
        run.receive(12, source: 1)
        run.receive(501, source: 2)
        XCTAssertEqual(words(run.taken()), ["10", "500", "501"])
        XCTAssertEqual(run.order.packetsWaiting, 1)
    }

    func testAHoleGivenUpByTheCaller() {
        var run = Run()
        for (sequence, timeStamp) in [(1, 7), (3, 7), (5, 8)] as [(UInt16, UInt32)] {
            run.order.receive(VideoMaker.packet([2, 1, 0, 0, 0], marker: false, sequence: sequence, timeStamp: timeStamp,
                                                source: 1), at: 0, into: &run.items)
        }
        XCTAssertEqual(words(run.taken()), ["1"])
        XCTAssertFalse(run.order.giveUp(1, for: 9, into: &run.items))
        XCTAssertFalse(run.order.giveUp(2, for: 7, into: &run.items))
        XCTAssertEqual(words(run.taken()), [])
        XCTAssertTrue(run.order.giveUp(1, for: 7, into: &run.items))
        XCTAssertEqual(words(run.taken()), ["-1", "3"])
        XCTAssertFalse(run.order.giveUp(1, for: 7, into: &run.items))
        XCTAssertTrue(run.order.giveUp(1, for: 8, into: &run.items))
        XCTAssertEqual(words(run.taken()), ["-1", "5"])
    }

    func testAForgottenSourceBeginsAnew() {
        var run = Run()
        for sequence in [100, 102] { run.receive(sequence) }
        run.order.forget(1)
        XCTAssertEqual(run.order.packetsWaiting, 0)
        XCTAssertEqual(run.order.bytesWaiting, 0)
        XCTAssertNil(run.order.deadline)
        run.receive(7)
        XCTAssertEqual(words(run.taken()), ["100", "7"])
    }

    // MARK: Limits

    /// Row 62: more than 1,024 ahead throws away what waits.
    func testAJumpAhead() {
        var run = Run()
        run.receive(0)
        run.receive(2)
        run.receive(2 + 1_024)
        XCTAssertEqual(run.order.packetsWaiting, 1, "2 went, because the packet before it is too old now")
        XCTAssertEqual(words(run.taken()), ["0", "-1", "2"])
        run.receive(2 + 1_024 + 1_025)
        // 3 to 2,050 will not come: 1,026 did, and was thrown away.
        XCTAssertEqual(words(run.taken()), ["-2048", "2051"])
        XCTAssertEqual(run.order.packetsWaiting, 0)
        XCTAssertNil(run.order.deadline)
        run.receive(2_052)
        XCTAssertEqual(words(run.taken()), ["2052"])
    }

    /// The longest jump there is, with packets waiting: the count does not
    /// go round.
    func testTheLongestJump() {
        var run = Run()
        run.receive(0)
        for sequence in 2...1_001 { run.receive(sequence) }
        run.receive(1_001 + 32_767)
        XCTAssertEqual(words(run.taken()), ["0", "-33767", "33768"])
    }

    /// 22.5: after a long gap the packets are further ahead than their
    /// sequence numbers can say. By these alone they would be old ones, or the
    /// next one.
    func testAJumpOfMoreThanHalfARound() {
        for jump in [32_768, 40_000, 65_535, 65_536, 65_537, 65_538, 98_304, 1_000_000] {
            var run = Run()
            run.receive(0)
            run.receive(2)
            run.order.receive(Self.packet(2 + jump, ahead: jump), at: 0, into: &run.items)
            let next = (3 + jump) & 0xffff
            run.order.receive(Self.packet(next, ahead: 1), at: 0, into: &run.items)
            XCTAssertEqual(words(run.taken()), ["0", "-\(jump + 1)", "\((2 + jump) & 0xffff)", "\(next)"], "\(jump)")
            XCTAssertNil(run.order.deadline)
        }
    }

    /// The opener's newest packet and the one that is known here can differ by
    /// some, for example by one that made no sense inside.
    func testADistanceFromAnotherPlace() {
        for ahead in [-1_024, -1, 1, 1_000, 32_767, 32_768, 65_536, 70_000, 4_000_000] {
            for apart in [-30_000, -3, 0, 3, 30_000] {
                let newest = 65_530
                let packet = Self.packet(newest + ahead, ahead: ahead)
                XCTAssertEqual(packet.distance(from: UInt16(truncatingIfNeeded: newest - apart)), ahead + apart)
            }
        }
        XCTAssertEqual(Self.packet(3).distance(from: 65_535), 4)
    }

    /// Row 61: what is more than 1,024 behind is not taken, so no hole is
    /// waited for longer than that.
    func testTheAgeOfAPacket() {
        var run = Run()
        run.receive(0)
        for sequence in 2...1_025 { run.receive(sequence) }
        XCTAssertEqual(words(run.taken()), ["0"])
        run.receive(1_026)
        XCTAssertEqual(run.taken().count, 1 + 1_025)
        XCTAssertEqual(run.order.packetsWaiting, 0)
    }

    func testAtMostSoManySources() {
        var run = Run()
        for source in 1...9 as ClosedRange<UInt32> { run.receive(1, source: source) }
        XCTAssertEqual(run.taken().count, 8)
        XCTAssertEqual(run.order.dropped, 1)
        run.receive(2, source: 9)
        XCTAssertEqual(run.taken(), [])
        run.order.forget(1)
        run.receive(3, source: 9)
        XCTAssertEqual(run.taken().count, 1)
    }

    /// Row 63: the oldest hole goes when too many packets wait, whichever
    /// source has it.
    func testTooManyPacketsAndTooManyBytes() {
        var few = ARDLimits.standard
        few.packetsWaiting = 3
        var run = Run(few)
        run.receive(1, at: 0, source: 1)
        run.receive(1, at: 0, source: 2)
        run.receive(3, at: 1, source: 2)
        run.receive(3, at: 2, source: 1)
        run.receive(4, at: 3, source: 1)
        XCTAssertEqual(words(run.taken()), ["1", "1"])
        run.receive(5, at: 4, source: 1)
        XCTAssertEqual(words(run.taken()), ["-1", "3"], "the hole of source 2 was first")
        XCTAssertEqual(run.order.packetsWaiting, 3)

        var small = ARDLimits.standard
        small.packetBytesWaiting = 3_000
        run = Run(small)
        run.receive(1)
        run.receive(3, bytes: 1_500)
        XCTAssertEqual(words(run.taken()), ["1"])
        run.receive(4, bytes: 1_500)
        XCTAssertEqual(words(run.taken()), ["-1", "3", "4"])
        XCTAssertEqual(run.order.bytesWaiting, 0)
    }

    func testAClockAtItsEnds() {
        var run = Run()
        run.receive(1, at: .max)
        run.receive(3, at: .max)
        XCTAssertEqual(run.order.deadline, .max)
        // A clock that goes back does not make a hole expire.
        run.order.expire(at: 0, into: &run.items)
        XCTAssertEqual(words(run.taken()), ["1"])
        run.order.expire(at: .max, into: &run.items)
        XCTAssertEqual(words(run.taken()), ["-1", "3"])
    }

    // MARK: Against a model

    /// Random packets, shuffled, doubled and dropped, beside a model that
    /// keeps every packet in a table of true numbers: the same items at the
    /// same moments, and what waits is never more than the limits allow.
    func testAgainstAModel() {
        for seed in 0..<25 as Range<UInt64> {
            var random = SplitMix64Local(seed: seed)
            var run = Run()
            var model = Model()
            let first = 60_000 + Int(random.next() % 6_000)
            var line: [(sequence: Int, time: UInt64)] = []
            var time: UInt64 = 0
            for sequence in first..<(first + 3_000) {
                time += random.next() % (Self.ms / 2)
                if sequence > first, random.next() % 20 == 0 { continue }
                let late = random.next() % 10 == 0 ? random.next() % (80 * Self.ms) : 0
                line.append((sequence, time + (sequence == first ? 0 : late)))
                if random.next() % 30 == 0 { line.append((sequence, time + random.next() % (100 * Self.ms))) }
            }
            line.sort { ($0.time, $0.sequence) < ($1.time, $1.sequence) }
            for (sequence, time) in line {
                run.order.expire(at: time, into: &run.items)
                run.receive(sequence, at: time)
                XCTAssertEqual(words(run.taken()), model.receive(sequence, at: time), "seed \(seed) at \(sequence)")
                XCTAssertEqual(run.order.deadline, model.deadline, "seed \(seed)")
                XCTAssertEqual(run.order.packetsWaiting, model.waiting.count)
            }
            run.order.expire(at: .max, into: &run.items)
            XCTAssertEqual(words(run.taken()), model.expire(at: .max), "seed \(seed)")
            XCTAssertEqual(run.order.bytesWaiting, 0)
        }
    }

    /// The rules in their plainest form: true numbers, every step a search.
    private struct Model {
        var next: Int?
        var waiting: [Int: UInt64] = [:]
        var deadline: UInt64? { waiting.values.min().map { $0 + 50 * PacketOrderTests.ms } }

        mutating func receive(_ sequence: Int, at time: UInt64) -> [String] {
            var out = expire(at: time)
            guard let next else {
                self.next = sequence + 1
                return ["\(sequence & 0xffff)"]
            }
            if sequence >= next, waiting[sequence] == nil { waiting[sequence] = time }
            out += drain()
            return out
        }

        mutating func expire(at time: UInt64) -> [String] {
            var out: [String] = []
            while let deadline, time >= deadline, let lowest = waiting.keys.min(), let expected = next {
                out.append("-\(lowest - expected)")
                next = lowest
                out += drain()
            }
            return out
        }

        private mutating func drain() -> [String] {
            var out: [String] = []
            while let expected = next, waiting.removeValue(forKey: expected) != nil {
                out.append("\(expected & 0xffff)")
                next = expected + 1
            }
            return out
        }
    }
}
