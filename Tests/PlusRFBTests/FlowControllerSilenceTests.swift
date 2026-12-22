import XCTest
@testable import PlusRFB

/// The requests to a Mac, and the net under every request (docs/protocol/
/// rfb.md, sections 13.3 and 13.4; section 19, row 39), with a clock the
/// test moves.
final class FlowControllerSilenceTests: XCTestCase {
    private typealias Action = FlowController.Action
    private let millisecond: UInt64 = 1_000_000
    private let second: UInt64 = 1_000_000_000
    private let area = 100
    private let full = Action.request(incremental: false)
    private let changes = Action.request(incremental: true)

    private func limits(_ change: (inout RFBLimits) -> Void) -> RFBLimits {
        var limits = RFBLimits.standard
        change(&limits)
        return limits
    }

    // MARK: A Mac is asked at the end of its update

    func testAMacIsAskedAtTheEndOfItsUpdateAndNeverInsideOne() {
        var flow = FlowController()
        flow.hostLosesEarlyRequests()
        XCTAssertEqual(flow.started(area: area, now: 0), [full])
        // The rectangle that completes the picture sends nothing: its pixels
        // are still being written.
        XCTAssertEqual(flow.updateHeaderArrived(now: 20 * millisecond), [])
        XCTAssertEqual(flow.rectangleArrived(area: area, now: 21 * millisecond), [])
        XCTAssertNil(flow.picture)
        XCTAssertEqual(flow.updateEnded(now: 500 * millisecond), [changes])
        XCTAssertEqual(flow.outstanding, 1)
        // The decoder has not shown the first one yet, and the end of the
        // second has to wait for it: the brake is the one of every host.
        XCTAssertEqual(flow.updateHeaderArrived(now: 510 * millisecond), [])
        XCTAssertFalse(flow.owed)
        XCTAssertEqual(flow.updateEnded(now: 900 * millisecond), [])
        XCTAssertTrue(flow.owed)
        XCTAssertEqual(flow.updateFinished(now: 950 * millisecond), [changes])
        XCTAssertEqual(flow.updateFinished(now: 951 * millisecond), [])
        // The ceiling holds the request of an update's end back. The host
        // begins another update meanwhile, and the wake-up comes inside it.
        XCTAssertEqual(flow.updateHeaderArrived(now: 951 * millisecond), [])
        XCTAssertEqual(flow.updateEnded(now: 952 * millisecond), [.wake(afterNanoseconds: flow.minInterval - 2 * millisecond)])
        XCTAssertEqual(flow.updateHeaderArrived(now: 953 * millisecond), [])
        XCTAssertEqual(flow.updateFinished(now: 955 * millisecond), [])
        XCTAssertEqual(flow.timerFired(now: 960 * millisecond), [])
        XCTAssertEqual(flow.updateEnded(now: 970 * millisecond), [changes])
        XCTAssertEqual(flow.outstanding, 1)
    }

    func testAMacIsAskedForEverythingAtTheEndToo() {
        var flow = FlowController()
        flow.hostLosesEarlyRequests()
        _ = flow.started(area: area, now: 0)
        // The pointer alone.
        XCTAssertEqual(flow.updateHeaderArrived(now: 20 * millisecond), [])
        XCTAssertEqual(flow.updateEnded(now: 21 * millisecond), [full])
        _ = flow.updateFinished(now: 22 * millisecond)
        // The picture and a change of size in one update.
        XCTAssertEqual(flow.updateHeaderArrived(now: 40 * millisecond), [])
        XCTAssertEqual(flow.rectangleArrived(area: area, now: 41 * millisecond), [])
        XCTAssertEqual(flow.resized(extended: false, area: 120, now: 42 * millisecond), [])
        XCTAssertEqual(flow.updateEnded(now: 50 * millisecond), [full])
        XCTAssertEqual(flow.outstanding, 1)
    }

    // MARK: A link slower than the pictures

    /// A host, a link and a decoder, on a clock of whole milliseconds. The
    /// screen changes all the time, every update is the whole of it, and the
    /// host begins one as soon as it holds a request and the one before has
    /// been written, which takes as long as the link does.
    private struct SlowLink {
        /// Requests that arrive while an update is being written are lost;
        /// or they are kept, and merged.
        var losesRequests = true
        /// Half a second for each. The links that were measured took 1.8
        /// seconds and more (rfb.md 18.9).
        var writing = 488
        var oneWay = 3
        var decoding = 30

        struct Outcome {
            var updates = 0
            var requests = 0
            var lost = 0
            var wakeUps = 0
            /// The longest time without a byte, in milliseconds, once the
            /// first had come.
            var longestSilence = 0
        }

        func play(_ start: FlowController, seconds: Int) -> Outcome {
            var flow = start
            var outcome = Outcome()
            var wakes: Set<Int> = []
            var travelling: [Int] = []
            var holds = false
            var writtenAt: Int?
            var update: (begins: Int, ends: Int)?
            var shown: [Int] = []
            var lastByte: Int?
            func take(_ actions: [Action], _ now: Int) {
                for action in actions {
                    switch action {
                    case .request:
                        outcome.requests += 1
                        travelling.append(now + oneWay)
                    case .wake(let after):
                        let due = now + Int((after + 999_999) / 1_000_000)
                        // As the link does: one that comes sooner will do.
                        if !wakes.contains(where: { $0 <= due }) { wakes.insert(due) }
                    case .enableContinuous, .disableContinuous: XCTFail("\(action)")
                    }
                }
            }
            take(flow.started(area: 100, now: 0), 0)
            for now in 1...(seconds * 1_000) {
                let time = UInt64(now) * 1_000_000
                // The host.
                if let end = writtenAt, now >= end { writtenAt = nil }
                while let first = travelling.first, first <= now {
                    travelling.removeFirst()
                    if losesRequests, writtenAt != nil { outcome.lost += 1 } else { holds = true }
                }
                if holds, writtenAt == nil, update == nil {
                    holds = false
                    writtenAt = now + writing
                    update = (now + oneWay, now + oneWay + writing)
                }
                // The client.
                if let open = update, now >= open.begins {
                    if now == open.begins {
                        take(flow.updateHeaderArrived(now: time), now)
                        take(flow.rectangleArrived(area: 100, now: time), now)
                    }
                    if now >= open.ends {
                        take(flow.updateEnded(now: time), now)
                        shown.append(max(now, shown.last ?? 0) + decoding)
                        outcome.updates += 1
                        update = nil
                    }
                    take(flow.bytesArrived(now: time), now)
                    lastByte = now
                }
                while let first = shown.first, first <= now {
                    shown.removeFirst()
                    take(flow.updateFinished(now: time), now)
                }
                if wakes.remove(now) != nil {
                    outcome.wakeUps += 1
                    take(flow.timerFired(now: time), now)
                }
                if let lastByte { outcome.longestSilence = max(outcome.longestSilence, now - lastByte) }
            }
            return outcome
        }
    }

    func testBehindASlowLinkTheEarlyRequestFreezesThePictureAndTheLateOneDoesNot() {
        // The control: the request at the header and no net, as it was. The
        // model freezes as the Mac did.
        let early = SlowLink().play(FlowController(limits: limits { $0.silenceMilliseconds = 0 }), seconds: 20)
        XCTAssertEqual(early.updates, 1)
        XCTAssertGreaterThan(early.longestSilence, 19_000)

        // Asked when the update has been read: a round trip is all that is
        // lost between two updates, and none of it is the decoder's.
        for decoding in [0, 30, 400] {
            var link = SlowLink()
            link.decoding = decoding
            var mac = FlowController(limits: limits { $0.silenceMilliseconds = 0 })
            mac.hostLosesEarlyRequests()
            let late = link.play(mac, seconds: 20)
            XCTAssertEqual(late.lost, 0, "decoding \(decoding)")
            XCTAssertEqual(late.updates, 40, "decoding \(decoding)")
            XCTAssertLessThanOrEqual(late.longestSilence, 2 * link.oneWay + 1, "decoding \(decoding)")
        }
    }

    func testTheNetAloneKeepsThePictureGoing() {
        // The same host behind a greeting that says nothing of a Mac: every
        // early request is lost, and after a second of silence another one
        // brings the next update.
        let caught = SlowLink().play(FlowController(), seconds: 20)
        XCTAssertGreaterThan(caught.lost, 10)
        XCTAssertLessThanOrEqual(caught.longestSilence, 1_010)
        XCTAssertGreaterThanOrEqual(caught.updates, 13)
    }

    func testAnotherHostKeepsItsEarlyRequestAndTheRoundTripItSaves() {
        // 40 ms each way, and a host that keeps what it is asked.
        let link = SlowLink(losesRequests: false, writing: 100, oneWay: 40, decoding: 10)
        let early = link.play(FlowController(), seconds: 20)
        var mac = FlowController()
        mac.hostLosesEarlyRequests()
        let late = link.play(mac, seconds: 20)
        XCTAssertGreaterThan(early.updates, late.updates * 5 / 4)
        // One request for each update and the one that is outstanding; the
        // net adds none, and looks once a second at most.
        for outcome in [early, late] {
            XCTAssertLessThanOrEqual(outcome.requests, outcome.updates + 2)
            XCTAssertLessThanOrEqual(outcome.wakeUps, 20)
        }
        let without = link.play(FlowController(limits: limits { $0.silenceMilliseconds = 0 }), seconds: 20)
        XCTAssertEqual(without.updates, early.updates)
        XCTAssertEqual(without.requests, early.requests)
    }

    // MARK: The net

    /// The link's part: the clock, and the wake-ups that are armed.
    private struct Clock {
        var flow: FlowController
        var now: UInt64 = 0
        var wakes: [UInt64] = []
        var fired = 0
        /// When each incremental request left, and each for everything.
        var asked: [UInt64] = []
        var everything: [UInt64] = []

        init(_ flow: FlowController) { self.flow = flow }

        mutating func take(_ actions: [Action]) {
            for action in actions {
                switch action {
                case .request(incremental: true): asked.append(now)
                case .request: everything.append(now)
                case .wake(let after):
                    XCTAssertGreaterThan(after, 0)
                    if !wakes.contains(where: { $0 <= now + after }) { wakes.append(now + after) }
                case .enableContinuous, .disableContinuous: XCTFail("\(action)")
                }
            }
        }

        /// Lets the time pass until then, with every wake-up at its moment.
        mutating func pass(to end: UInt64) {
            while let next = wakes.min(), next <= end {
                wakes.removeAll { $0 == next }
                now = next
                fired += 1
                take(flow.timerFired(now: now))
            }
            now = end
        }

        /// One update that is the whole picture, read and shown at once.
        mutating func update(area: Int = 100) {
            take(flow.updateHeaderArrived(now: now))
            take(flow.rectangleArrived(area: area, now: now))
            take(flow.updateEnded(now: now))
            take(flow.bytesArrived(now: now))
            take(flow.updateFinished(now: now))
        }
    }

    /// A session whose first picture has come at one second, and whose
    /// screen is still from then on. `asked` begins empty.
    private func still(mac: Bool = true, _ limits: RFBLimits = .standard) -> Clock {
        var flow = FlowController(limits: limits)
        if mac { flow.hostLosesEarlyRequests() }
        var clock = Clock(flow)
        clock.take(clock.flow.started(area: area, now: 0))
        clock.take(clock.flow.bytesArrived(now: 0))
        clock.pass(to: second)
        clock.update()
        XCTAssertEqual(clock.asked, [second])
        clock.asked = []
        clock.everything = []
        clock.fired = 0
        return clock
    }

    /// The same, and a tenth of a second later an update has changed the
    /// size. The request for everything that left at its end is in
    /// `everything`.
    private func sized(mac: Bool = true, _ limits: RFBLimits = .standard) -> Clock {
        var clock = still(mac: mac, limits)
        clock.pass(to: clock.now + 90 * millisecond)
        clock.take(clock.flow.updateHeaderArrived(now: clock.now))
        clock.pass(to: clock.now + 10 * millisecond)
        clock.take(clock.flow.resized(extended: false, area: 120, now: clock.now))
        clock.take(clock.flow.updateEnded(now: clock.now))
        clock.take(clock.flow.bytesArrived(now: clock.now))
        clock.take(clock.flow.updateFinished(now: clock.now))
        XCTAssertEqual(clock.everything, [clock.now])
        clock.asked = []
        clock.fired = 0
        return clock
    }

    func testAStillScreenIsAskedFiveTimesInAMinuteAndThenTwice() {
        for mac in [true, false] {
            var clock = still(mac: mac)
            let since = clock.now
            clock.pass(to: since + 60 * second)
            // After 1, 2, 4, 8 and 16 seconds of waiting.
            XCTAssertEqual(clock.asked.map { ($0 - since) / second }, [1, 3, 7, 15, 31])
            // A wake-up for each, and one that was armed before the last
            // byte came.
            XCTAssertLessThanOrEqual(clock.fired, 6)
            XCTAssertEqual(clock.flow.outstanding, 1, "one that goes out again is not one more")
            // From then on one every 30 seconds: 2 a minute, for an hour.
            clock.asked = []
            clock.fired = 0
            clock.pass(to: since + 3_661 * second)
            XCTAssertEqual(clock.asked.count, 121)
            XCTAssertEqual(clock.fired, 121)
        }
    }

    func testAByteMakesTheWaitShortAgain() {
        var clock = still()
        clock.pass(to: 40 * second)
        clock.asked = []
        // One change after a long silence; a wake-up is armed for much
        // later.
        clock.update()
        XCTAssertEqual(clock.asked, [40 * second])
        clock.pass(to: 48 * second)
        XCTAssertEqual(clock.asked, [40, 41, 43, 47].map { $0 * second })
        // A byte that is no picture does too.
        clock.take(clock.flow.bytesArrived(now: clock.now))
        clock.pass(to: 50 * second)
        XCTAssertEqual(clock.asked.last, 49 * second)
    }

    func testThePersonsInputAsksAtOnce() {
        var clock = still()
        clock.pass(to: 40 * second)
        clock.asked = []
        clock.take(clock.flow.inputSent(now: clock.now))
        XCTAssertEqual(clock.asked, [40 * second])
        // A pointer that moves 100 times a second over a screen that stays
        // still: once a second, and the wait is short when it stops.
        for step in UInt64(1)...300 {
            clock.pass(to: 40 * second + step * 10 * millisecond)
            clock.take(clock.flow.inputSent(now: clock.now))
        }
        XCTAssertEqual(clock.asked, [40, 41, 42, 43].map { $0 * second })
        clock.fired = 0
        clock.pass(to: 50 * second)
        XCTAssertEqual(clock.asked.dropFirst(4).map { $0 / second }, [44, 46, 50])

        // Right after a byte the request is on its way, and nothing more
        // goes out until the host has had its second.
        var fresh = still()
        fresh.pass(to: second + 300 * millisecond)
        fresh.take(fresh.flow.inputSent(now: fresh.now))
        XCTAssertEqual(fresh.asked, [])
        fresh.pass(to: 2 * second)
        XCTAssertEqual(fresh.asked, [2 * second])
    }

    func testNoRequestForChangesGoesOutWhileThePictureOfARequestForEverythingIsOnItsWay() {
        // rfb.md 13.3: a Mac would answer the second request in place of
        // the one for everything.
        var clock = Clock(FlowController())
        clock.take(clock.flow.started(area: area, now: 0))
        clock.take(clock.flow.bytesArrived(now: 0))
        clock.pass(to: 60 * second)
        clock.take(clock.flow.inputSent(now: clock.now))
        XCTAssertEqual(clock.asked, [])
        // Nor when a part has come and the request went out again.
        clock.pass(to: clock.now + 10 * millisecond)
        clock.take(clock.flow.updateHeaderArrived(now: clock.now))
        clock.take(clock.flow.rectangleArrived(area: 40, now: clock.now))
        XCTAssertEqual(clock.flow.updateEnded(now: clock.now).first, full)
        clock.take(clock.flow.bytesArrived(now: clock.now))
        clock.pass(to: 120 * second)
        XCTAssertEqual(clock.asked, [])
        XCTAssertLessThanOrEqual(clock.fired, 14)
        // Nor after a change of size.
        for mac in [true, false] {
            var changed = sized(mac: mac)
            changed.pass(to: 60 * second)
            changed.take(changed.flow.inputSent(now: changed.now))
            XCTAssertEqual(changed.asked, [])
        }
    }

    func testARequestForEverythingThatIsLostGoesOutAgain() {
        for mac in [true, false] {
            // The first one of the session: again after 5 seconds, and after
            // 10, 20 and 30 more.
            var flow = FlowController()
            if mac { flow.hostLosesEarlyRequests() }
            var clock = Clock(flow)
            clock.take(clock.flow.started(area: area, now: 0))
            clock.take(clock.flow.bytesArrived(now: 0))
            clock.pass(to: 100 * second)
            XCTAssertEqual(clock.everything, [0, 5, 15, 35, 65, 95].map { $0 * second }, "mac \(mac)")
            XCTAssertEqual(clock.asked, [], "mac \(mac)")
            XCTAssertEqual(clock.flow.outstanding, 1, "one that goes out again is not one more")
            // Its answer comes after all, and the net is the ordinary one
            // again.
            clock.update()
            let since = clock.now
            clock.pass(to: since + 8 * second)
            XCTAssertEqual(clock.asked.map { ($0 - since) / second }, [0, 1, 3, 7], "mac \(mac)")

            // The one of a change of size, and the person does something.
            var changed = sized(mac: mac)
            let left = changed.now
            changed.pass(to: left + 6 * second)
            XCTAssertEqual(changed.everything, [left, left + 5 * second], "mac \(mac)")
            changed.pass(to: left + 11 * second)
            changed.take(changed.flow.inputSent(now: changed.now))
            XCTAssertEqual(changed.everything, [0, 5, 11].map { left + $0 * second }, "mac \(mac)")
            XCTAssertEqual(changed.asked, [], "mac \(mac)")
        }
    }

    func testAPictureThatIsSlowToBeginIsNotAskedForTwice() {
        // A Mac took 0.85 to 1.12 seconds from the request for everything to
        // the first byte of its answer (rfb.md 18.8). The person moves the
        // pointer meanwhile.
        for mac in [true, false] {
            var clock = sized(mac: mac)
            let left = clock.now
            for step in UInt64(1)...49 {
                clock.pass(to: left + step * 100 * millisecond)
                clock.take(clock.flow.inputSent(now: clock.now))
            }
            // The picture takes its time to arrive too: a byte now and then.
            clock.take(clock.flow.updateHeaderArrived(now: clock.now))
            clock.take(clock.flow.bytesArrived(now: clock.now))
            clock.pass(to: left + 60 * second)
            clock.take(clock.flow.rectangleArrived(area: 120, now: clock.now))
            clock.take(clock.flow.updateEnded(now: clock.now))
            XCTAssertEqual(clock.everything, [left], "mac \(mac)")
            XCTAssertEqual(clock.asked, [left + 60 * second], "mac \(mac)")
        }
    }

    func testARequestForEverythingThatHasNotLeftIsTheOneTheNetSends() {
        // A session driver asks for everything between two updates (a record
        // it could not read): that request leaves when the next update ends.
        // On a screen that is still no update comes.
        var clock = still()
        clock.take(clock.flow.resized(extended: false, area: 120, now: clock.now))
        XCTAssertTrue(clock.flow.fullRequestOwed)
        clock.pass(to: second + 999 * millisecond)
        XCTAssertEqual(clock.everything, [])
        clock.pass(to: 6 * second)
        // From then on it is one that has left.
        XCTAssertEqual(clock.everything, [2 * second])
        XCTAssertFalse(clock.flow.fullRequestOwed)
        clock.pass(to: 7 * second)
        XCTAssertEqual(clock.everything, [2 * second, 7 * second])
        XCTAssertEqual(clock.asked, [])
        // As the link tells it: the bytes that held the record come last.
        // The wait is the short one, since nothing has been asked yet.
        clock = still()
        clock.take(clock.flow.resized(extended: false, area: 120, now: clock.now))
        clock.take(clock.flow.bytesArrived(now: clock.now))
        clock.pass(to: 3 * second)
        XCTAssertEqual(clock.everything, [2 * second])
    }

    func testAnUnreadableRectangleWhileABrakeHoldsTheRequestDoesNotEndTheAsking() {
        // The update ends while the ceiling, or the decoder, holds its
        // request back. Then, between two updates, the session driver asks
        // for everything. Nothing is outstanding.
        for decoderIsBehind in [false, true] {
            var clock = still()
            if decoderIsBehind {
                clock.pass(to: second + 20 * millisecond)
                clock.take(clock.flow.updateHeaderArrived(now: clock.now))
                clock.take(clock.flow.updateEnded(now: clock.now))
                clock.pass(to: second + 40 * millisecond)
            }
            clock.asked = []
            clock.take(clock.flow.updateHeaderArrived(now: clock.now))
            clock.take(clock.flow.updateEnded(now: clock.now))
            XCTAssertTrue(clock.flow.owed)
            XCTAssertEqual(clock.flow.outstanding, 0)
            clock.take(clock.flow.resized(extended: false, area: 120, now: clock.now))
            clock.take(clock.flow.bytesArrived(now: clock.now))
            clock.pass(to: clock.now + 9 * millisecond)
            // The brake ends, and the request leaves with it.
            clock.take(clock.flow.updateFinished(now: clock.now))
            clock.pass(to: clock.now + 3 * second)
            XCTAssertEqual(clock.everything.count, 1, "decoder is behind: \(decoderIsBehind)")
            XCTAssertLessThan(clock.everything.first ?? .max, second + 50 * millisecond, "decoder is behind: \(decoderIsBehind)")
            XCTAssertEqual(clock.asked, [], "decoder is behind: \(decoderIsBehind)")
        }
    }

    func testARequestForEverythingThatLeavesAtAHeaderAndIsLostGoesOutAgain() {
        // A host that greets as no Mac and loses what comes while it writes:
        // none was seen. The second change of size finds two requests
        // counted, so its request for everything waits for the next header
        // and is lost there.
        var clock = still(mac: false)
        clock.pass(to: 2 * second - millisecond)
        clock.take(clock.flow.updateHeaderArrived(now: clock.now))
        clock.take(clock.flow.resized(extended: false, area: 120, now: clock.now))
        clock.take(clock.flow.updateEnded(now: clock.now))
        clock.take(clock.flow.updateFinished(now: clock.now))
        clock.pass(to: clock.now + 100 * millisecond)
        clock.take(clock.flow.updateHeaderArrived(now: clock.now))
        clock.take(clock.flow.rectangleArrived(area: 120, now: clock.now))
        clock.take(clock.flow.resized(extended: false, area: 130, now: clock.now))
        clock.take(clock.flow.updateEnded(now: clock.now))
        clock.take(clock.flow.updateFinished(now: clock.now))
        XCTAssertEqual(clock.flow.outstanding, 2)
        XCTAssertTrue(clock.flow.fullRequestOwed)
        clock.pass(to: clock.now + 100 * millisecond)
        clock.everything = []
        clock.asked = []
        clock.take(clock.flow.updateHeaderArrived(now: clock.now))
        let atTheHeader = clock.now
        XCTAssertEqual(clock.everything, [atTheHeader])
        clock.pass(to: clock.now + 50 * millisecond)
        clock.take(clock.flow.updateEnded(now: clock.now))
        clock.take(clock.flow.bytesArrived(now: clock.now))
        clock.take(clock.flow.updateFinished(now: clock.now))
        let lastByte = clock.now
        clock.pass(to: lastByte + 20 * second)
        XCTAssertEqual(clock.everything, [atTheHeader, lastByte + 5 * second, lastByte + 15 * second])
        XCTAssertEqual(clock.asked, [])
    }

    func testTheNetIsThereAgainAfterContinuousUpdates() {
        // The wake-up that was armed comes while they are on. Afterwards
        // the client asks again, and that request can be lost like any
        // other.
        var clock = still(mac: false)
        _ = clock.flow.serverFenceSeen()
        XCTAssertEqual(clock.flow.endOfContinuousUpdates(now: clock.now), [.enableContinuous])
        clock.pass(to: 10 * second)
        XCTAssertEqual(clock.asked, [])
        clock.take(clock.flow.endOfContinuousUpdates(now: clock.now))
        XCTAssertEqual(clock.flow.mode, .requests)
        clock.pass(to: 18 * second)
        XCTAssertEqual(clock.asked, [10, 11, 13, 17].map { $0 * second })
        XCTAssertEqual(clock.wakes.count, 1)
        // A wake-up that comes before anything was asked for again looks for
        // nothing.
        var waiting = still(mac: false)
        _ = waiting.flow.serverFenceSeen()
        _ = waiting.flow.endOfContinuousUpdates(now: waiting.now)
        for _ in 1...16 { waiting.take(waiting.flow.updateHeaderArrived(now: waiting.now).filter { $0 != .disableContinuous }) }
        XCTAssertTrue(waiting.flow.owed)
        XCTAssertEqual(waiting.flow.timerFired(now: 2 * second), [])
    }

    func testNothingGoesOutInsideAnUpdateOrWhileTheDecoderIsBehind() {
        for mac in [true, false] {
            // The network stops in the middle of an update.
            var clock = still(mac: mac)
            clock.pass(to: second + 100 * millisecond)
            clock.take(clock.flow.updateHeaderArrived(now: clock.now))
            clock.take(clock.flow.bytesArrived(now: clock.now))
            clock.asked = []
            clock.pass(to: 60 * second)
            clock.take(clock.flow.inputSent(now: clock.now))
            XCTAssertEqual(clock.asked, [])
            // Two updates wait for the screen: the brake holds the request,
            // and it leaves when the first has been shown.
            clock.take(clock.flow.updateEnded(now: clock.now))
            clock.asked = []
            clock.take(clock.flow.updateHeaderArrived(now: clock.now))
            clock.take(clock.flow.updateEnded(now: clock.now))
            clock.take(clock.flow.bytesArrived(now: clock.now))
            XCTAssertTrue(clock.flow.owed)
            clock.pass(to: 120 * second)
            XCTAssertEqual(clock.asked, [])
            clock.take(clock.flow.updateFinished(now: clock.now))
            XCTAssertEqual(clock.asked, [120 * second])
            // Its answer has a second, though the silence was long before.
            clock.pass(to: 121 * second)
            XCTAssertEqual(clock.asked, [120 * second, 121 * second])
        }
    }

    func testNothingGoesOutWhenTheHostDrivesTheUpdates() {
        // Said at the start, and said later with a wake-up armed.
        var early = FlowController()
        early.hostDrivesUpdates(canStop: false)
        XCTAssertEqual(early.bytesArrived(now: 0), [])
        XCTAssertEqual(early.inputSent(now: 90 * second), [])
        XCTAssertEqual(early.timerFired(now: 90 * second), [])
        var late = still()
        late.flow.hostDrivesUpdates(canStop: false)
        late.pass(to: 300 * second)
        late.take(late.flow.bytesArrived(now: late.now))
        late.take(late.flow.inputSent(now: late.now + 90 * second))
        XCTAssertEqual(late.asked, [])
        XCTAssertLessThanOrEqual(late.fired, 2)
        XCTAssertEqual(late.wakes, [])
        // Nor with continuous updates on.
        var continuous = still()
        _ = continuous.flow.serverFenceSeen()
        _ = continuous.flow.endOfContinuousUpdates(now: continuous.now)
        XCTAssertEqual(continuous.flow.mode, .continuous)
        continuous.pass(to: 300 * second)
        continuous.take(continuous.flow.inputSent(now: continuous.now))
        XCTAssertEqual(continuous.asked, [])
    }

    func testTheNetsNumbersComeFromTheTable() {
        var quick = still(limits { $0.silenceMilliseconds = 100; $0.silenceMillisecondsMaximum = 300 })
        quick.pass(to: 2 * second)
        XCTAssertEqual(quick.asked.map { $0 / millisecond }, [1_100, 1_300, 1_600, 1_900])
        // None; and a longest wait below the first is the first.
        var none = still(limits { $0.silenceMilliseconds = 0 })
        none.pass(to: 60 * second)
        none.take(none.flow.inputSent(now: none.now))
        XCTAssertEqual(none.asked, [])
        XCTAssertEqual(none.fired, 0)
        var flat = still(limits { $0.silenceMilliseconds = 400; $0.silenceMillisecondsMaximum = -1 })
        flat.pass(to: 3 * second)
        XCTAssertEqual(flat.asked.count, 5)
        // The first wait for a picture, never shorter than the ordinary one
        // and never longer than the longest.
        for (picture, waits) in [(200, [200, 600, 1_300, 2_000]), (-1, [100, 300, 700, 1_400]), (9_000, [700, 1_400])] {
            var waiting = sized(limits {
                $0.silenceMilliseconds = 100
                $0.pictureSilenceMilliseconds = picture
                $0.silenceMillisecondsMaximum = 700
            })
            let left = waiting.now
            waiting.pass(to: left + UInt64(waits.last ?? 0) * millisecond)
            XCTAssertEqual(waiting.everything.dropFirst().map { Int(($0 - left) / millisecond) }, waits, "\(picture)")
        }
    }
}
