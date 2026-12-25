import XCTest
@testable import PlusARD

/// When a key picture is asked for, in which form, and how the loss of a last
/// picture shows (docs/protocol/ard.md 23.3 and 26.3). Times are in
/// milliseconds here.
final class KeyPictureRequestsTests: XCTestCase {
    private static let ms: UInt64 = 1_000_000
    private let source: UInt32 = 5

    private func due(_ requests: KeyPictureRequests, _ source: UInt32 = 5) -> UInt64 {
        requests.due(for: source) / Self.ms
    }

    private func ask(_ requests: inout KeyPictureRequests, at time: UInt64, _ source: UInt32 = 5) -> ReportPackets.Request {
        requests.next(for: source, at: time * Self.ms)
    }

    // MARK: The pace

    func testTheFirstRequestGoesAtOnceAndIsRepeatedLater() {
        var requests = KeyPictureRequests(limits: .standard)
        XCTAssertEqual(due(requests), 0)
        XCTAssertEqual(ask(&requests, at: 1_000), .pictureLost(source: source))
        // Longer than an answer has ever taken.
        XCTAssertEqual(due(requests), 1_700)
        // Another source has not been asked yet.
        XCTAssertEqual(due(requests, 6), 1_250)
        // Behind a key picture any loss is a new one.
        requests.keyPictureCame()
        XCTAssertEqual(due(requests), 1_250)
    }

    /// While the answer comes in, it is waited for: as long as packets come,
    /// and 200 ms more. When a part of it is lost, the wait is over.
    func testAnAnswerThatIsComingIn() {
        var requests = KeyPictureRequests(limits: .standard)
        _ = ask(&requests, at: 1_000)
        requests.partCame(at: 1_650 * Self.ms)
        XCTAssertEqual(due(requests), 1_850)
        requests.partCame(at: 1_640 * Self.ms)
        XCTAssertEqual(due(requests), 1_850)
        requests.lossCame(.noKeyPicture)
        XCTAssertEqual(due(requests), 1_850)
        requests.lossCame(.packets(1))
        XCTAssertEqual(due(requests), 1_250)
        // The next one begins from the start.
        _ = ask(&requests, at: 1_700)
        XCTAssertEqual(due(requests), 2_400)
    }

    /// A loss without a request on the way damages no answer.
    func testALossBeforeTheAnswer() {
        var requests = KeyPictureRequests(limits: .standard)
        _ = ask(&requests, at: 1_000)
        requests.lossCame(.packets(3))
        XCTAssertEqual(due(requests), 1_700)
    }

    /// The sound comes every 10 ms, but for the time of a silence, and a request
    /// goes out. When the next one is due, by what is known a second behind both.
    private func due(asked: UInt64, silent: ClosedRange<UInt64>) -> UInt64 {
        var requests = KeyPictureRequests(limits: .standard)
        var isAsked = false
        for time in stride(from: 500, through: max(asked, silent.upperBound) + 1_000, by: 10) as StrideThrough<UInt64> {
            if time > asked, !isAsked {
                _ = ask(&requests, at: asked)
                isAsked = true
            }
            guard time <= silent.lowerBound || time >= silent.upperBound else { continue }
            requests.line.heard(isSound: true, at: time * Self.ms)
        }
        return due(requests)
    }

    /// The silence holds back a request that goes out in it, so the 700 ms begin
    /// at its end. One in front of the silence or behind it went at once.
    func testARequestInASilenceOfTheLine() {
        XCTAssertEqual(due(asked: 1_050, silent: 1_000...1_300), 2_000)
        XCTAssertEqual(due(asked: 1_050, silent: 1_050...1_150), 1_850)
        XCTAssertEqual(due(asked: 1_050, silent: 1_060...1_300), 1_750)
        XCTAssertEqual(due(asked: 1_050, silent: 900...1_040), 1_750)
        XCTAssertEqual(due(asked: 1_050, silent: 1_020...1_070), 1_750, "no silence, only a late packet")
    }

    /// Two seconds behind the request its wait is over in any case; and in a
    /// silence longer than that the network was gone, with all that went out.
    func testARequestInALongSilence() {
        XCTAssertEqual(due(asked: 1_050, silent: 1_000...2_900), 3_050)
        XCTAssertEqual(due(asked: 2_500, silent: 1_000...3_000), 3_700)
        XCTAssertEqual(due(asked: 2_500, silent: 1_000...3_010), 3_200)
    }

    /// Another silence begins with the packet that ended the first one. The
    /// request has left by then.
    func testASilenceRightBehindTheOneOfTheRequest() {
        var requests = KeyPictureRequests(limits: .standard)
        for time in [900, 950, 1_000] as [UInt64] { requests.line.heard(isSound: true, at: time * Self.ms) }
        _ = ask(&requests, at: 1_050)
        for time in [1_300, 1_400, 1_500, 1_600] as [UInt64] { requests.line.heard(isSound: true, at: time * Self.ms) }
        for time in stride(from: 1_610, through: 2_000, by: 10) as StrideThrough<UInt64> {
            requests.line.heard(isSound: true, at: time * Self.ms)
        }
        XCTAssertEqual(due(requests), 2_000)
    }

    /// What the end of the silence has changed stays, also when there is another
    /// one behind it.
    func testTheSilenceBehindTheOneOfTheRequest() {
        var requests = KeyPictureRequests(limits: .standard)
        for time in [900, 950, 1_000] as [UInt64] { requests.line.heard(isSound: true, at: time * Self.ms) }
        _ = ask(&requests, at: 1_050)
        for time in [1_300, 1_310, 1_410, 1_420] as [UInt64] { requests.line.heard(isSound: true, at: time * Self.ms) }
        XCTAssertEqual(due(requests), 3_050, "silent again since 1,420")
        for time in stride(from: 1_430, through: 2_000, by: 10) as StrideThrough<UInt64> {
            requests.line.heard(isSound: true, at: time * Self.ms)
        }
        XCTAssertEqual(due(requests), 2_000)
    }

    // MARK: The form

    /// The second form after a second without a key picture. Its number stays
    /// for a request that is repeated, and is another one behind an answer
    /// (RFC 5104, 4.3.1.1).
    func testTheSecondFormAndItsNumber() {
        var requests = KeyPictureRequests(limits: .standard)
        XCTAssertEqual(ask(&requests, at: 1_000), .pictureLost(source: source))
        XCTAssertEqual(ask(&requests, at: 1_999), .pictureLost(source: source))
        XCTAssertEqual(ask(&requests, at: 2_000), .keyPicture(source: source, request: 0))
        XCTAssertEqual(ask(&requests, at: 2_700), .keyPicture(source: source, request: 0))
        // An answer that came damaged is an answer.
        requests.partCame(at: 2_800 * Self.ms)
        requests.lossCame(.unfinished)
        XCTAssertEqual(ask(&requests, at: 2_950), .keyPicture(source: source, request: 1))
        requests.keyPictureCame()
        XCTAssertEqual(ask(&requests, at: 3_300), .pictureLost(source: source))
        XCTAssertEqual(ask(&requests, at: 4_300), .keyPicture(source: source, request: 2))
    }

    /// 256 answers later the number is the first one again.
    func testTheNumberBeginsAnew() {
        var requests = KeyPictureRequests(limits: .standard)
        var time: UInt64 = 0
        for round in 0..<300 {
            _ = ask(&requests, at: time)
            XCTAssertEqual(ask(&requests, at: time + 1_000),
                           .keyPicture(source: source, request: UInt8(truncatingIfNeeded: round)))
            requests.keyPictureCame()
            time += 2_000
        }
    }

    // MARK: The last picture before a still screen

    /// `packets` is the Mac's count, and the source's numbers begin at 100. For
    /// so long nothing of the source had come when the report did.
    private func take(_ tail: inout TailLoss, packets: UInt32, lowest: UInt32 = 100, highest: UInt32?,
                      silent: UInt64 = 500, at time: UInt64) {
        let report = SenderReport(source: source, middleTime: 0, timeStamp: 0, packets: packets, contentBytes: 0)
        let last = (max(time, silent) - silent) * Self.ms
        tail.take(report, highest.map { Reception.Numbers(lowest: lowest, highest: $0) }, lastArrival: last,
                  at: time * Self.ms)
    }

    /// The next packet of the source.
    private func hear(_ tail: inout TailLoss, lowest: UInt32 = 100, highest: UInt32) {
        tail.heard(source, Reception.Numbers(lowest: lowest, highest: highest))
    }

    func testNothingIsMissing() {
        var tail = TailLoss(limits: .standard)
        take(&tail, packets: 10, highest: 109, at: 0)
        XCTAssertNil(tail.deadline)
        // The report was overtaken by two packets.
        take(&tail, packets: 20, highest: 121, at: 1_000)
        XCTAssertNil(tail.deadline)
        // A report of a flow that has sent nothing says nothing.
        take(&tail, packets: 0, highest: nil, at: 2_000)
        XCTAssertNil(tail.deadline)
    }

    /// It is told once, 200 ms after the report, and each further loss again.
    func testTheLastPacketsAreMissing() {
        var tail = TailLoss(limits: .standard)
        take(&tail, packets: 14, highest: 109, at: 1_000)
        XCTAssertEqual(tail.deadline, 1_200 * Self.ms)
        XCTAssertFalse(tail.expire(at: 1_199 * Self.ms))
        XCTAssertTrue(tail.expire(at: 1_200 * Self.ms))
        XCTAssertFalse(tail.expire(at: 1_300 * Self.ms))
        take(&tail, packets: 14, highest: 109, at: 2_000)
        XCTAssertNil(tail.deadline)
        // The key picture that was asked for is lost as well.
        take(&tail, packets: 18, highest: 109, at: 3_000)
        XCTAssertEqual(tail.deadline, 3_200 * Self.ms)
        // Once more has come, the numbers say what is missing before it.
        take(&tail, packets: 19, highest: 118, at: 4_000)
        XCTAssertNil(tail.deadline)
    }

    func testAPacketThatWasOnlyLate() {
        var tail = TailLoss(limits: .standard)
        take(&tail, packets: 14, highest: 109, at: 1_000)
        tail.heard(source &+ 1, Reception.Numbers(lowest: 1, highest: 9))
        XCTAssertNotNil(tail.deadline)
        // One from further back does not say that the last ones will come.
        tail.heard(source, Reception.Numbers(lowest: 100, highest: 109))
        XCTAssertNotNil(tail.deadline)
        tail.heard(source, Reception.Numbers(lowest: 100, highest: 110))
        XCTAssertNil(tail.deadline)
    }

    /// The first packets of all were lost. That looks like a loss at the end,
    /// until the very next packet shows that there was none.
    func testPacketsFromBeforeTheFirstOneHeard() {
        var tail = TailLoss(limits: .standard)
        take(&tail, packets: 13, highest: 109, at: 1_000)
        XCTAssertTrue(tail.expire(at: 1_200 * Self.ms), "at first nobody can tell")
        // The next one is lost as well, so nobody can tell yet.
        hear(&tail, highest: 111)
        take(&tail, packets: 23, highest: 119, at: 2_000)
        XCTAssertTrue(tail.expire(at: 2_200 * Self.ms))
        tail.heard(source &+ 1, Reception.Numbers(lowest: 100, highest: 121))
        hear(&tail, highest: 120)
        hear(&tail, highest: 121)
        take(&tail, packets: 33, highest: 129, at: 3_000)
        XCTAssertNil(tail.deadline)
        take(&tail, packets: 34, highest: 129, at: 4_000)
        XCTAssertTrue(tail.expire(at: 4_200 * Self.ms))
    }

    /// A report that comes in front of packets it has counted says too much,
    /// and the next packet proves nothing about it: nobody has waited yet.
    func testAReportThatOvertookPackets() {
        var tail = TailLoss(limits: .standard)
        take(&tail, packets: 13, highest: 109, at: 1_000)
        hear(&tail, highest: 110)
        XCTAssertNil(tail.deadline)
        take(&tail, packets: 23, highest: 119, at: 2_000)
        XCTAssertTrue(tail.expire(at: 2_200 * Self.ms))
    }

    /// The packets come more than 200 ms behind the report that has counted
    /// them. The first of them has the very next number, and proves nothing: a
    /// report in a silence has said less. The next loss of as many is told, with
    /// a right report between the two and without.
    func testAReportThatIsFarAheadOfItsPackets() {
        for isRightBetween in [false, true] {
            var tail = TailLoss(limits: .standard)
            take(&tail, packets: 10, highest: 109, at: 500)
            take(&tail, packets: 14, highest: 109, at: 1_000)
            XCTAssertTrue(tail.expire(at: 1_200 * Self.ms))
            hear(&tail, highest: 110)
            // One from further back, or one that came twice.
            hear(&tail, highest: 110)
            for number in 111...113 as ClosedRange<UInt32> { hear(&tail, highest: number) }
            if isRightBetween {
                take(&tail, packets: 14, highest: 113, at: 2_000)
                XCTAssertNil(tail.deadline)
            }
            take(&tail, packets: 18, highest: 113, at: 3_000)
            XCTAssertTrue(tail.expire(at: 3_200 * Self.ms), "\(isRightBetween)")
        }
    }

    /// The same before any report was right: then the difference is believed,
    /// and falls with the next report in a silence.
    func testTheDifferenceFallsAgain() {
        var tail = TailLoss(limits: .standard)
        take(&tail, packets: 14, highest: 109, at: 1_000)
        XCTAssertTrue(tail.expire(at: 1_200 * Self.ms))
        for number in 110...113 as ClosedRange<UInt32> { hear(&tail, highest: number) }
        take(&tail, packets: 14, highest: 113, at: 2_000)
        XCTAssertNil(tail.deadline)
        take(&tail, packets: 18, highest: 113, at: 3_000)
        XCTAssertTrue(tail.expire(at: 3_200 * Self.ms))

        // And when nothing had come of the source.
        tail = TailLoss(limits: .standard)
        take(&tail, packets: 4, highest: nil, at: 1_000)
        XCTAssertTrue(tail.expire(at: 1_200 * Self.ms))
        for number in 100...103 as ClosedRange<UInt32> { hear(&tail, highest: number) }
        take(&tail, packets: 4, highest: 103, at: 2_000)
        XCTAssertNil(tail.deadline)
        take(&tail, packets: 8, highest: 103, at: 3_000)
        XCTAssertTrue(tail.expire(at: 3_200 * Self.ms))
    }

    /// The first packets of all were lost, and that is known. A report between
    /// packets says less than it should when some of them overtook it, and
    /// that is not believed. When one in a silence says less all the same, what
    /// is right is learned again.
    func testAReportThatSaysTooLittle() {
        var tail = TailLoss(limits: .standard)
        take(&tail, packets: 13, highest: 109, at: 1_000)
        XCTAssertTrue(tail.expire(at: 1_200 * Self.ms))
        hear(&tail, highest: 110)
        take(&tail, packets: 20, highest: 119, silent: 10, at: 2_000)
        take(&tail, packets: 23, highest: 119, at: 3_000)
        XCTAssertNil(tail.deadline, "a report among packets")

        take(&tail, packets: 30, highest: 129, at: 4_000)
        XCTAssertNil(tail.deadline)
        var told = 0
        for round in 0..<6 as Range<UInt32> {
            let time = 5_000 + UInt64(round) * 1_000
            hear(&tail, highest: 130 + 10 * round)
            take(&tail, packets: 34 + 10 * round, highest: 130 + 10 * round, at: time)
            if tail.expire(at: (time + 200) * Self.ms) { told += 1 }
            hear(&tail, highest: 131 + 10 * round)
        }
        XCTAssertEqual(told, 2)
    }

    /// Two reports in a row that lack as many packets at the end say the same
    /// as each other. That is no rule: each loss is told.
    func testTheSameLossTwiceInARow() {
        for lost in 1...3 as ClosedRange<UInt32> {
            var tail = TailLoss(limits: .standard)
            take(&tail, packets: 10, highest: 109, at: 1_000)
            XCTAssertNil(tail.deadline)
            take(&tail, packets: 14 + lost, highest: 113, at: 2_000)
            XCTAssertTrue(tail.expire(at: 2_200 * Self.ms), "\(lost)")
            hear(&tail, highest: 114 + lost)
            // The answer came, and then the last ones were lost again.
            take(&tail, packets: 24 + lost, highest: 123, at: 3_000)
            XCTAssertTrue(tail.expire(at: 3_200 * Self.ms), "\(lost)")
        }
    }

    /// Only the report knows of the source.
    func testNothingOfTheSourceHasCome() {
        var tail = TailLoss(limits: .standard)
        take(&tail, packets: 4, highest: nil, at: 1_000)
        XCTAssertTrue(tail.expire(at: 1_200 * Self.ms))
        // Then it begins, and what was before is known.
        take(&tail, packets: 9, lowest: 104, highest: 108, at: 2_000)
        XCTAssertNil(tail.deadline)
    }
}
