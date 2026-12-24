import Foundation
import XCTest
@testable import PlusARD

/// Our reports and the Mac's (docs/protocol/ard.md 26.2) against the
/// vectors of 34.9, the counts behind them, and the limits of row 73.
final class ReportPacketsTests: XCTestCase {
    private let us: UInt32 = 0x5e1f_0a0b
    private let mac: UInt32 = 0x0bad_cafe
    private var vectors: [String: [UInt8]] = [:]

    override func setUpWithError() throws {
        vectors = try Notes.vectors(after: "### 34.9")
    }

    private func vector(_ name: String) throws -> [UInt8] {
        try XCTUnwrap(vectors[name], name)
    }

    private func read(_ bytes: [UInt8], limits: ARDLimits = .standard) -> [SenderReport]? {
        bytes.withUnsafeBytes { ReportPackets.senderReports($0, limits: limits) }
    }

    private func packet(_ sequence: UInt16, _ timeStamp: UInt32 = 0, source: UInt32 = 0x0bad_cafe) -> MediaPacket {
        VideoMaker.packet([2, 1, 0, 0, 0], marker: false, sequence: sequence, timeStamp: timeStamp, source: source)
    }

    // MARK: What we send

    func testTheReceiverReport() throws {
        XCTAssertEqual(ReportPackets.receiverReport(from: us, blocks: []), try vector("nothing heard"))
        let block = ReceptionBlock(source: mac, lostShare: 64, lost: 5, highest: 0x0002_0007, jitter: 9,
                                   lastSenderReport: 0xc3d2_4000, sinceSenderReport: 0x0002_8000)
        XCTAssertEqual(ReportPackets.receiverReport(from: us, blocks: [block]), try vector("one source"))
        let doubled = ReceptionBlock(source: mac, lostShare: 0, lost: -1, highest: 7, jitter: 0, lastSenderReport: 0,
                                     sinceSenderReport: 0)
        XCTAssertEqual(ReportPackets.receiverReport(from: us, blocks: [doubled]), try vector("one more"))
    }

    func testTheLostCountStopsAtItsLimits() {
        func lost(_ count: Int) -> [UInt8] {
            let block = ReceptionBlock(source: 1, lostShare: 0, lost: count, highest: 0, jitter: 0,
                                       lastSenderReport: 0, sinceSenderReport: 0)
            return Array(ReportPackets.receiverReport(from: 2, blocks: [block])[13..<16])
        }
        XCTAssertEqual(lost(0x7f_ffff), [0x7f, 0xff, 0xff])
        XCTAssertEqual(lost(0x80_0000), [0x7f, 0xff, 0xff])
        XCTAssertEqual(lost(-0x80_0000), [0x80, 0, 0])
        XCTAssertEqual(lost(-0x80_0001), [0x80, 0, 0])
        XCTAssertEqual(lost(.max), [0x7f, 0xff, 0xff])
        XCTAssertEqual(lost(.min), [0x80, 0, 0])
    }

    func testMoreBlocksThanTheCountCanSay() {
        let block = ReceptionBlock(source: 1, lostShare: 0, lost: 0, highest: 0, jitter: 0, lastSenderReport: 0,
                                   sinceSenderReport: 0)
        let report = ReportPackets.receiverReport(from: 2, blocks: Array(repeating: block, count: 40))
        XCTAssertEqual(report[0], 0x80 | 31)
        XCTAssertEqual(report.count, 8 + 31 * 24)
    }

    func testTheNames() throws {
        XCTAssertEqual(ReportPackets.names(from: us, name: Array("viewer-1".utf8)), try vector("name viewer-1"))
        // A name that ends on a multiple of 4 still gets its zero byte.
        XCTAssertEqual(ReportPackets.names(from: us, name: Array("viewer".utf8)), try vector("name viewer"))
        for count in [0, 1, 254, 255, 300] {
            let packet = ReportPackets.names(from: us, name: [UInt8](repeating: 0x61, count: count))
            XCTAssertEqual(packet.count % 4, 0)
            XCTAssertEqual(Int(packet[9]), min(count, 255))
            XCTAssertEqual(packet.last, 0)
        }
    }

    func testTheTwoRequestsForAKeyPicture() throws {
        XCTAssertEqual(ReportPackets.pictureLost(from: us, source: mac), try vector("picture lost"))
        XCTAssertEqual(ReportPackets.keyPicture(from: us, source: mac, request: 7), try vector("key picture"))
    }

    func testOneDatagramHasTheReportTheNamesAndThenTheRequest() throws {
        let name = Array("viewer-1".utf8)
        XCTAssertEqual(ReportPackets.datagram(from: us, name: name, blocks: []),
                       try vector("nothing heard") + vector("name viewer-1"))
        XCTAssertEqual(ReportPackets.datagram(from: us, name: name, blocks: [], asking: .pictureLost(source: mac)),
                       try vector("nothing heard") + vector("name viewer-1") + vector("picture lost"))
        XCTAssertEqual(
            ReportPackets.datagram(from: us, name: name, blocks: [], asking: .keyPicture(source: mac, request: 7)),
            try vector("nothing heard") + vector("name viewer-1") + vector("key picture"))
    }

    /// Whatever we send can be read by the rules of 26.2, and stays inside
    /// the size we allow a Mac.
    func testWhatWeSendAddsUp() {
        let block = ReceptionBlock(source: 1, lostShare: 0, lost: 0, highest: 0, jitter: 0, lastSenderReport: 0,
                                   sinceSenderReport: 0)
        let largest = ReportPackets.datagram(from: us, name: [UInt8](repeating: 0x61, count: 255),
                                             blocks: Array(repeating: block, count: 31),
                                             asking: .keyPicture(source: mac, request: 255))
        XCTAssertLessThanOrEqual(largest.count, 1_500)
        XCTAssertEqual(read(largest), [])
    }

    // MARK: What the Mac sends

    func testTheSenderReport() throws {
        let expected = SenderReport(source: mac, middleTime: 0xc3d2_4000, timeStamp: 90_000, packets: 1_000,
                                    contentBytes: 1_100_000)
        XCTAssertEqual(read(try vector("sender report")), [expected])
        // With packets of other kinds behind it, known and unknown.
        let names = try vector("name viewer")
        let unknown: [UInt8] = [0x80, 207, 0, 1, 1, 2, 3, 4]
        XCTAssertEqual(read(try vector("sender report") + names + unknown), [expected])
        XCTAssertEqual(read(names + vectors["sender report"]!), [expected])
    }

    /// The Mac's own reports have one block, which names the source it listens
    /// to: ours (26.5).
    func testTheSenderReportNamesTheOneItHears() throws {
        var report = try vector("sender report")
        XCTAssertNil(read(report)?.first?.about)
        report[0] = 0x81
        report[3] = 12
        report += [0x5e, 0x1f, 0x0a, 0x0b] + [UInt8](repeating: 0xff, count: 20)
        XCTAssertEqual(read(report)?.first?.about, us)
        XCTAssertEqual(read(report)?.first?.packets, 1_000)
        // Of two blocks the first.
        report[0] = 0x82
        report[3] = 18
        XCTAssertEqual(read(report + [UInt8](repeating: 0, count: 24))?.first?.about, us)
    }

    func testReportsThatDoNotAddUp() throws {
        let report = try vector("sender report")
        for count in 0..<report.count { XCTAssertNil(read(Array(report[..<count])), "\(count)") }
        XCTAssertNil(read(report + [0]))
        XCTAssertNil(read(report + [0x80, 201, 0, 1]))
        // Another version.
        var other = report
        other[0] = 0x40
        XCTAssertNil(read(other))
        // A block it has no room for.
        other = report
        other[0] = 0x81
        XCTAssertNil(read(other))
        // Shorter than its fixed part, although the datagram goes on.
        other = report
        other[3] = 5
        XCTAssertNil(read(other + [0, 0, 0, 0]))
        // A type outside 21.1.
        other = report
        other[1] = 199
        XCTAssertNil(read(other))
    }

    func testPaddingInAReport() throws {
        var padded = try vector("sender report") + [0, 0, 0, 4]
        padded[0] |= 0x20
        padded[3] = 7
        XCTAssertEqual(read(padded)?.count, 1)
        for count in [0, 1, 3, 5, 8, 32, 255] as [UInt8] {
            var wrong = padded
            wrong[wrong.count - 1] = count
            XCTAssertNil(read(wrong), "\(count)")
        }
        // Only the last packet may have padding.
        XCTAssertNil(read(padded + (try vector("name viewer"))))
    }

    func testAtMostThirtyTwoBlocksAndTheirRoom() {
        func report(blocks: Int) -> [UInt8] {
            var bytes: [UInt8] = [0x80 | UInt8(blocks), 200, 0, UInt8(6 + 6 * blocks)]
            bytes += [UInt8](repeating: 1, count: 24 + 24 * blocks)
            return bytes
        }
        XCTAssertEqual(read(report(blocks: 31))?.count, 1)
        XCTAssertEqual(read(report(blocks: 16) + report(blocks: 16))?.count, 2)
        XCTAssertNil(read(report(blocks: 16) + report(blocks: 17)))
        var small = ARDLimits.standard
        small.reportBytes = report(blocks: 1).count
        XCTAssertNotNil(read(report(blocks: 1), limits: small))
        XCTAssertNil(read(report(blocks: 1) + report(blocks: 0), limits: small))
    }

    // MARK: The counts

    func testNothingHeardHasNoBlock() {
        var reception = Reception()
        XCTAssertEqual(reception.blocks(at: 1_000), [])
    }

    func testLossAndTheShareSinceTheLastReport() {
        var reception = Reception()
        for sequence in [10, 11, 13, 14] as [UInt16] { reception.count(packet(sequence), at: 0) }
        var block = reception.blocks(at: 0)[0]
        XCTAssertEqual(block.source, mac)
        XCTAssertEqual(block.lost, 1)
        XCTAssertEqual(block.lostShare, 51)  // one of five in 256ths
        XCTAssertEqual(block.highest, 14)
        // Nothing since: no block, and the next one counts from here.
        XCTAssertEqual(reception.blocks(at: 0), [])
        for sequence in [15, 16] as [UInt16] { reception.count(packet(sequence), at: 0) }
        block = reception.blocks(at: 0)[0]
        XCTAssertEqual(block.lost, 1)
        XCTAssertEqual(block.lostShare, 0)
        // A late one makes up for a loss, a double one goes below it.
        reception.count(packet(12), at: 0)
        XCTAssertEqual(reception.blocks(at: 0)[0].lost, 0)
        reception.count(packet(12), at: 0)
        block = reception.blocks(at: 0)[0]
        XCTAssertEqual(block.lost, -1)
        XCTAssertEqual(block.lostShare, 0)
    }

    /// The numbers left out between those that came, all sources together:
    /// never below zero, and never less again because a source has gone.
    func testWhatIsLostInAll() {
        var reception = Reception()
        XCTAssertEqual(reception.lost, 0)
        for sequence in [10, 11, 13, 14] as [UInt16] { reception.count(packet(sequence), at: 0) }
        for sequence in [7, 9] as [UInt16] { reception.count(packet(sequence, source: 1), at: 0) }
        XCTAssertEqual(reception.lost, 2)
        reception.count(packet(12), at: 0)
        XCTAssertEqual(reception.lost, 1)
        // One from before the first that was heard opens a hole of its own.
        reception.count(packet(8), at: 0)
        XCTAssertEqual(reception.lost, 2)
        for _ in 0..<5 { reception.count(packet(8), at: 0) }
        XCTAssertEqual(reception.lost, 1)
        for source in 20..<28 as Range<UInt32> { reception.count(packet(1, source: source), at: 1) }
        XCTAssertNil(reception.numbers(of: 1))
        XCTAssertEqual(reception.lost, 1)
    }

    /// 22.5: after a long gap, further than a sequence number can say.
    func testAJumpOfMoreThanHalfARound() {
        for jump in [32_768, 65_535, 65_536, 65_537, 1_000_000] {
            var reception = Reception()
            reception.count(packet(9), at: 0)
            reception.count(PacketOrderTests.packet(9 + jump, source: mac, ahead: jump), at: 0)
            XCTAssertEqual(reception.numbers(of: mac),
                           Reception.Numbers(lowest: 0x1_0009, highest: 0x1_0009 + UInt32(jump)))
            XCTAssertEqual(reception.lost, jump - 1)
            XCTAssertEqual(reception.blocks(at: 0)[0].highest, 9 + UInt32(jump))
        }
    }

    /// One count over the end of the sequence numbers, in both directions.
    func testTheNumbersOfASource() {
        var reception = Reception()
        XCTAssertNil(reception.numbers(of: mac))
        reception.count(packet(1), at: 0)
        XCTAssertEqual(reception.numbers(of: mac), Reception.Numbers(lowest: 0x1_0001, highest: 0x1_0001))
        reception.count(packet(0xffff), at: 0)
        reception.count(packet(3), at: 0)
        reception.count(packet(2), at: 0)
        XCTAssertEqual(reception.numbers(of: mac), Reception.Numbers(lowest: 0xffff, highest: 0x1_0003))
        XCTAssertEqual(reception.lost, 1)
    }

    func testTheHighestNumberCountsItsRounds() {
        var reception = Reception()
        for sequence in [0xfffe, 0xffff, 0, 1] as [UInt16] { reception.count(packet(sequence), at: 0) }
        XCTAssertEqual(reception.blocks(at: 0)[0].highest, 0x0001_0001)
        // An old one from the round before changes nothing.
        reception.count(packet(0xffff), at: 0)
        XCTAssertEqual(reception.blocks(at: 0)[0].highest, 0x0001_0001)
    }

    /// Two packets 10 ms further apart than their time stamps: 240 units of
    /// a Mac's clock for the picture, of which a sixteenth counts.
    func testTheJitter() {
        var reception = Reception()
        reception.count(packet(1, 0xffff_fff0), at: 5_000_000)
        reception.count(packet(2, 0xffff_fff0 &+ 400), at: 5_000_000 + 16_666_667 + 10_000_000)
        XCTAssertEqual(reception.blocks(at: 0)[0].jitter, 15)
        // Steady packets, and it dies away.
        var time: UInt64 = 5_000_000 + 26_666_667
        for step in 2...200 as ClosedRange<UInt32> {
            time += 16_666_667
            reception.count(packet(UInt16(step + 1), 0xffff_fff0 &+ 400 * step), at: time)
        }
        XCTAssertEqual(reception.blocks(at: 0)[0].jitter, 0)
        // The sound has a clock of its own.
        reception = Reception(clockRate: 48_000)
        reception.count(packet(1, 0), at: 0)
        reception.count(packet(2, 480), at: 20_000_000)
        XCTAssertEqual(reception.blocks(at: 0)[0].jitter, 30)
    }

    /// Time stamps that begin anew, ahead or behind, are no lateness, and neither
    /// is what a host makes up. A packet that is late counts all the same.
    func testTheJitterBeginsAnewBehindAJump() {
        for jump in [1 << 31, 909_324_648, 24_000 * 3, UInt32(bitPattern: -24_000 * 3), 0 &- 909_324_648] as [UInt32] {
            var reception = Reception()
            var (time, stamp, sequence) = (0 as UInt64, 1_000 as UInt32, 0 as UInt16)
            /// By turns in time and 10 ms late: 20 ms from one to the next.
            func send(_ count: Int) -> UInt32 {
                for step in 0..<count {
                    sequence += 1
                    reception.count(packet(sequence, stamp), at: time + (step % 2 == 1 ? 10_000_000 : 0))
                    time += 20_000_000
                    stamp &+= 480
                }
                return reception.blocks(at: time)[0].jitter
            }
            XCTAssertEqual(Double(send(200)), 240, accuracy: 1, "10 ms")
            stamp &+= jump
            // From nothing: 15/16 of the mean's way are left after one packet.
            XCTAssertEqual(Double(send(2)), 15, accuracy: 1, "\(jump)")
            XCTAssertEqual(Double(send(200)), 240, accuracy: 1, "\(jump)")
        }
        // One that jumps with every packet.
        var reception = Reception()
        for step in 0..<100 as Range<UInt32> {
            reception.count(packet(UInt16(step), step &* 0x9e37_79b9), at: UInt64(step) * 1_000_000)
        }
        XCTAssertLessThanOrEqual(reception.blocks(at: 0)[0].jitter, 48_000, "no more than the 2 seconds of row 63")
        // A second late, as behind a silence of the line.
        reception = Reception()
        reception.count(packet(1, 0), at: 0)
        reception.count(packet(2, 480), at: 1_020_000_000)
        XCTAssertEqual(reception.blocks(at: 0)[0].jitter, 1_500)
    }

    func testTheTimeSinceTheSenderReport() throws {
        var reception = Reception()
        let report = try XCTUnwrap(read(try vector("sender report"))?.first)
        // From a source that sent no packet yet: not kept.
        reception.count(report, at: 0)
        reception.count(packet(7), at: 0)
        XCTAssertEqual(reception.blocks(at: 0)[0].lastSenderReport, 0)
        reception.count(report, at: 1_000_000_000)
        reception.count(packet(8), at: 0)
        let block = reception.blocks(at: 3_500_000_000)[0]
        XCTAssertEqual(block.lastSenderReport, 0xc3d2_4000)
        XCTAssertEqual(block.sinceSenderReport, 0x0002_8000)
        // A clock that went back, and one that ran for ever.
        reception.count(packet(9), at: 0)
        XCTAssertEqual(reception.blocks(at: 0)[0].sinceSenderReport, 0)
        reception.count(packet(10), at: .max)
        XCTAssertEqual(reception.blocks(at: .max)[0].sinceSenderReport, .max)
    }

    /// Row 58: a ninth source takes the place of the one that has been silent
    /// for longest, so a third group of four gets its reports as well.
    func testANinthSourceTakesThePlaceOfTheOneSilentForLongest() {
        var reception = Reception()
        for source in 0..<8 as Range<UInt32> { reception.count(packet(1, source: source), at: UInt64(source)) }
        XCTAssertEqual(reception.blocks(at: 0).map(\.source), Array(0..<8))
        for source in 0..<3 as Range<UInt32> { reception.count(packet(2, source: source), at: 100) }
        for source in 100..<104 as Range<UInt32> { reception.count(packet(1, source: source), at: 101) }
        XCTAssertEqual(reception.blocks(at: 200).map(\.source), [0, 1, 2, 100, 101, 102, 103])
        // The one that is left of the old ones is still counted.
        reception.count(packet(2, source: 7), at: 102)
        XCTAssertEqual(reception.blocks(at: 200).map(\.highest), [2])
        // One that had to go begins anew: nothing is missing in front of it.
        reception.count(packet(9, source: 3), at: 103)
        XCTAssertEqual(reception.blocks(at: 200).map(\.lost), [0])
    }
}
