import Foundation
import Synchronization
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// `MediaFlow` over real sockets on the loopback (docs/protocol/ard.md 21.5
/// and 32.4, rows 56 and 89 to 91). No port of a real session is used: every
/// socket takes one that the system has free.
///
/// What depends on how fast this machine is at the moment is measured and
/// printed; asserted is only what holds on a machine of any speed.
final class MediaFlowTests: XCTestCase {
    // MARK: Opening, and packets both ways

    func testPacketsGoBothWays() throws {
        for kind in LoopbackKind.allCases {
            let mac = try XCTUnwrap(LoopbackSocket(kind), "\(kind)")
            let recorder = FlowRecorder()
            let before = DispatchTime.now().uptimeNanoseconds
            let flow = try recorder.open(to: mac, kind)
            XCTAssertNil(mac.receive(seconds: 0.05), "opening sends nothing")
            XCTAssertGreaterThanOrEqual(flow.receiveBufferBytes, 4 << 20)

            let sent = [[1, 2, 3], [UInt8](repeating: 7, count: 1_389), [9]]
            for packet in sent { XCTAssertTrue(mac.send(packet, to: flow.localPort)) }
            XCTAssertTrue(recorder.wait { $0.packets.count == 3 }, "\(kind)")
            let after = DispatchTime.now().uptimeNanoseconds
            XCTAssertEqual(recorder.bytes, sent)
            for packet in recorder.record.packets {
                XCTAssertTrue((before...after).contains(packet.arrival), "\(kind): the clock is DispatchTime's")
            }

            XCTAssertTrue(flow.send([4, 5, 6]))
            let received = try XCTUnwrap(mac.receive())
            XCTAssertEqual(received.bytes, [4, 5, 6])
            XCTAssertEqual(received.port, flow.localPort)

            var expected = MediaFlowCounts()
            expected.packets = 3
            expected.bytes = 1_393
            expected.sent = 1
            XCTAssertEqual(flow.counts, expected)
            flow.cancel()
            XCTAssertTrue(recorder.waitForEnd())
            XCTAssertEqual(recorder.record.ends, [.cancelled])
            XCTAssertEqual(recorder.record.eventsOffQueue, 0)
        }
    }

    func testTheWantedPort() throws {
        let mac = try XCTUnwrap(LoopbackSocket())
        // A port nobody has. Another program of this machine may take it
        // between the two calls, so there are several tries.
        for attempt in 1... {
            let free = try XCTUnwrap(LoopbackSocket()).port
            let recorder = FlowRecorder()
            let flow = try recorder.open(to: mac, wantedPort: free)
            XCTAssertEqual(flow.hasWantedPort, flow.localPort == free)
            guard flow.hasWantedPort else {
                XCTAssertLessThan(attempt, 20)
                if attempt < 20 { continue } else { return }
            }

            // A second flow does not share it, and gets it once the first
            // has said that it is over.
            let second = FlowRecorder()
            XCTAssertFalse(try second.open(to: mac, wantedPort: free).hasWantedPort)
            flow.cancel()
            XCTAssertTrue(recorder.waitForEnd())
            let third = FlowRecorder()
            let again = try third.open(to: mac, wantedPort: free)
            XCTAssertTrue(again.hasWantedPort)
            XCTAssertEqual(again.localPort, free)
            return
        }
    }

    func testAPortThatSomebodyHasIsNotShared() throws {
        let holders: [(LoopbackKind, LoopbackKind, anyAddress: Bool, option: Int32?)] = [
            (.ipv4, .ipv4, false, nil), (.ipv4, .ipv4, true, nil), (.ipv4, .ipv4, false, SO_REUSEPORT),
            (.ipv4, .ipv4, true, SO_REUSEPORT), (.ipv4, .ipv4, true, SO_REUSEADDR),
            // An IPv6 socket that takes IPv4 too.
            (.ipv4, .ipv6, true, nil), (.ipv4, .ipv6, true, SO_REUSEPORT),
            (.ipv6, .ipv6, false, nil), (.ipv6, .ipv6, true, SO_REUSEPORT),
        ]
        for (kind, holding, anyAddress, option) in holders {
            let what = "\(kind), held by \(holding), any address \(anyAddress), option \(option ?? 0)"
            let mac = try XCTUnwrap(LoopbackSocket(kind))
            // The system gives an IPv6 socket for every address a port at which
            // some other program has an IPv4 one, and what is sent there goes
            // to that one. So a holder has to show that it gets something.
            var holders: [LoopbackSocket] = []
            var having: LoopbackSocket?
            while having == nil, holders.count < 50 {
                let next = try XCTUnwrap(LoopbackSocket(holding, anyAddress: anyAddress, option: option), what)
                holders.append(next)
                mac.send([0], to: next.port)
                if next.receive(seconds: holders.count < 50 ? 0.2 : 20)?.bytes == [0] { having = next }
            }
            let holder = try XCTUnwrap(having, what)
            let recorder = FlowRecorder()
            let flow = try recorder.open(to: mac, kind, wantedPort: holder.port)
            XCTAssertFalse(flow.hasWantedPort, what)
            XCTAssertNotEqual(flow.localPort, holder.port, what)
            // It works all the same, and the other program keeps its own.
            mac.send([1], to: holder.port)
            mac.send([2], to: flow.localPort)
            XCTAssertTrue(recorder.wait { !$0.packets.isEmpty }, what)
            XCTAssertEqual(recorder.bytes, [[2]], what)
            XCTAssertEqual(holder.receive()?.bytes, [1], what)
        }
    }

    /// Whoever joins us at our port gets nothing of the Mac's.
    func testAProgramThatTakesOurPortLaterGetsNothing() throws {
        let mac = try XCTUnwrap(LoopbackSocket())
        let recorder = FlowRecorder()
        let flow = try recorder.open(to: mac)
        XCTAssertNil(LoopbackSocket(port: flow.localPort), "without an option it is refused")
        for option in [SO_REUSEPORT, SO_REUSEADDR] {
            for anyAddress in [false, true] {
                guard let other = LoopbackSocket(port: flow.localPort, anyAddress: anyAddress, option: option) else {
                    continue
                }
                let already = recorder.record.packets.count
                for number in 0..<10 { mac.send([UInt8(number)], to: flow.localPort) }
                XCTAssertTrue(recorder.wait { $0.packets.count == already + 10 })
                XCTAssertNil(other.receive(seconds: 0.02))
            }
        }
    }

    // MARK: What is dropped

    func testAStrangerIsNotHeard() throws {
        let mac = try XCTUnwrap(LoopbackSocket())
        let stranger = try XCTUnwrap(LoopbackSocket())
        // What comes before the socket is connected waits in it. How soon a
        // packet gets there is the system's business, so there are several
        // tries, each with more time.
        for attempt in 1... {
            let recorder = FlowRecorder()
            let flow = try recorder.open(to: mac, beforeConnect: { port in
                for _ in 0..<5 { stranger.send([66], to: port) }
                usleep(UInt32(attempt) * 1_000)
            })
            for _ in 0..<5 { stranger.send([66], to: flow.localPort) }
            mac.send([1], to: flow.localPort)
            XCTAssertTrue(recorder.wait { !$0.packets.isEmpty })
            recorder.queue.sync {}
            XCTAssertEqual(recorder.bytes, [[1]])
            let foreign = flow.counts.foreign
            XCTAssertLessThanOrEqual(foreign, 5, "a connected socket takes nothing from a stranger")
            if foreign > 0 { return }
            guard attempt < 50 else { return XCTFail("nothing ever waited in the socket") }
        }
    }

    /// The same port at another address is somebody else too.
    func testAStrangerAtTheMacsPortIsNotHeard() throws {
        let mac = try XCTUnwrap(LoopbackSocket(.ipv6))
        guard let stranger = LoopbackSocket(.linkLocal, port: mac.port) else {
            return XCTFail("the port is taken at the other address")
        }
        for attempt in 1... {
            let recorder = FlowRecorder()
            let flow = try recorder.open(to: mac, .ipv6, beforeConnect: { port in
                XCTAssertTrue(stranger.send([66], to: port, at: .ipv6))
                usleep(UInt32(attempt) * 1_000)
            })
            mac.send([1], to: flow.localPort)
            XCTAssertTrue(recorder.wait { !$0.packets.isEmpty })
            XCTAssertEqual(recorder.bytes, [[1]])
            if flow.counts.foreign > 0 { return }
            guard attempt < 50 else { return XCTFail("nothing ever waited in the socket") }
        }
    }

    /// Row 56.
    func testLengths() throws {
        let mac = try XCTUnwrap(LoopbackSocket())
        let recorder = FlowRecorder()
        let flow = try recorder.open(to: mac)
        func filled(_ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7) } }
        for count in [1, 9_216, 9_217, 0, 20_000, 9_215] {
            XCTAssertTrue(mac.send(filled(count), to: flow.localPort), "\(count)")
        }
        XCTAssertTrue(recorder.wait { $0.packets.count == 3 })
        XCTAssertEqual(recorder.bytes, [filled(1), filled(9_216), filled(9_215)])
        XCTAssertEqual(flow.counts.tooLong, 2)
        XCTAssertEqual(flow.counts.empty, 1)
        XCTAssertEqual(flow.counts.packets, 3)
        XCTAssertEqual(flow.counts.bytes, 1 + 9_216 + 9_215)
    }

    // MARK: Turns

    /// Row 90: a turn stops at its bound, and what waits for the queue has
    /// its turn before the next one.
    func testATurnHasABound() throws {
        for (count, size) in [(1_000, 100), (200, 9_216)] {
            let mac = try XCTUnwrap(LoopbackSocket())
            let recorder = FlowRecorder()
            let flow = try recorder.open(to: mac)
            let goOn = recorder.block()
            for number in 0..<count { XCTAssertTrue(mac.send(NumberedPackets.packet(number, size: size), to: flow.localPort)) }
            let seen = Mutex<Int?>(nil)
            recorder.queue.async { seen.withLock { $0 = recorder.record.packets.count } }
            goOn()
            XCTAssertTrue(recorder.wait { $0.packets.count == count })
            XCTAssertLessThan(try XCTUnwrap(seen.withLock { $0 }), count, "the queue was held until all was read")
            for turn in recorder.record.turns {
                XCTAssertLessThanOrEqual(turn.packets, 256)
                XCTAssertLessThan(turn.bytes, 512 * 1_024 + size)
            }
            XCTAssertEqual(recorder.bytes.map { NumberedPackets.number(of: $0, size: size) }, Array(0..<count))
        }
    }

    /// What waits can be asked for from the queue, before the flow's own turn
    /// comes: once, in order, and with the bound of a turn.
    func testWhatWaitsCanBeRead() throws {
        let mac = try XCTUnwrap(LoopbackSocket())
        let recorder = FlowRecorder()
        let flow = try recorder.open(to: mac)
        let goOn = recorder.block()
        XCTAssertTrue(flow.read().packets.isEmpty)
        XCTAssertTrue(flow.read().isEmptied)
        for number in 0..<300 { XCTAssertTrue(mac.send(NumberedPackets.packet(number, size: 100), to: flow.localPort)) }
        // The system delivers them after `send` has returned, one behind the
        // other: once a later one has come, all of them are there.
        let other = try XCTUnwrap(LoopbackSocket())
        XCTAssertTrue(mac.send([1], to: other.port))
        XCTAssertNotNil(other.receive())
        let first = flow.read()
        XCTAssertEqual(first.packets.count, 256)
        XCTAssertFalse(first.isEmptied)
        let rest = flow.read()
        XCTAssertTrue(rest.isEmptied)
        XCTAssertEqual((first.packets + rest.packets).map { NumberedPackets.number(of: $0.bytes, size: 100) }, Array(0..<300))
        goOn()
        recorder.queue.sync {}
        XCTAssertEqual(recorder.record.packets.count, 0)
        XCTAssertEqual(flow.counts.packets, 300)
        XCTAssertTrue(mac.send([1], to: flow.localPort))
        XCTAssertTrue(recorder.wait { $0.packets.count == 1 })

        // Over: nothing is there any more, and the end comes as ever.
        flow.cancel()
        XCTAssertTrue(flow.read().isEmptied)
        XCTAssertTrue(recorder.waitForEnd())
        XCTAssertEqual(recorder.record.ends, [.cancelled])
    }

    /// Two senders as fast as they can, and a consumer that takes its time:
    /// work, a timer and a send on the same queue all come through, and so
    /// does the end.
    func testAFloodLeavesTheQueueToOthers() throws {
        let mac = try XCTUnwrap(LoopbackSocket())
        let recorder = FlowRecorder(keepsPackets: false, react: { event in
            if case .packets(let packets) = event { usleep(UInt32(packets.count)) }
        })
        let flow = try recorder.open(to: mac)
        let isOver = Mutex(false)
        let port = flow.localPort
        let senders = DispatchGroup()
        for _ in 0..<2 {
            senders.enter()
            Thread.detachNewThread {
                let packet = NumberedPackets.packet(1)
                while !isOver.withLock({ $0 }) { mac.send(packet, to: port) }
                senders.leave()
            }
        }
        XCTAssertTrue(recorder.wait { $0.turns.count > 5 })
        let done = DispatchSemaphore(value: 0)
        @Sendable func step(_ left: Int) {
            guard left > 0 else {
                done.signal()
                return
            }
            if left % 2 == 0 {
                recorder.queue.async { step(left - 1) }
            } else {
                recorder.queue.asyncAfter(deadline: .now() + .milliseconds(1)) { step(left - 1) }
            }
        }
        recorder.queue.async { step(100) }
        XCTAssertEqual(done.wait(timeout: .now() + 60), .success, "the queue belongs to the flood")
        recorder.queue.async { flow.send([1, 2, 3]) }
        XCTAssertEqual(mac.receive(seconds: 60)?.bytes, [1, 2, 3])
        recorder.queue.async { flow.cancel() }
        XCTAssertTrue(recorder.waitForEnd())
        isOver.withLock { $0 = true }
        senders.wait()
        recorder.queue.sync {}
        let record = recorder.record
        XCTAssertEqual(record.ends, [.cancelled])
        XCTAssertEqual(record.eventsAfterTheEnd, 0)
        XCTAssertLessThanOrEqual(record.turns.map(\.packets).max() ?? 0, 256)
    }

    // MARK: A consumer that is busy

    /// What a Mac sends in 10, 50 and 200 milliseconds, a key picture among
    /// it, has room in the socket: a consumer that is away for so long finds
    /// all of it, in order, each packet with the time it came and not the
    /// time it was read. What was sent counts here and not the clock, so the
    /// speed of the machine does not matter.
    func testWhatWaitsWhileTheConsumerIsAway() throws {
        for kind in [LoopbackKind.ipv4, .ipv6] {
            let mac = try XCTUnwrap(LoopbackSocket(kind))
            let recorder = FlowRecorder()
            let flow = try recorder.open(to: mac, kind)
            var number = 0
            for milliseconds in [10, 50, 200] {
                let goOn = recorder.block()
                let first = number
                for burst in 0..<max(4, NumberedPackets.burstsPerSecond * milliseconds / 1_000) {
                    for _ in 0..<NumberedPackets.packets(inBurst: burst) {
                        XCTAssertTrue(mac.send(NumberedPackets.packet(number), to: flow.localPort))
                        number += 1
                    }
                    // The system takes a burst off the loopback's own short
                    // queue in the meantime.
                    usleep(1_000)
                }
                usleep(20_000)
                let back = DispatchTime.now().uptimeNanoseconds
                goOn()
                XCTAssertTrue(recorder.wait(seconds: 20) { $0.packets.count == number },
                              "\(kind), \(milliseconds) ms: \(recorder.record.packets.count) of \(number)")
                let arrivals = recorder.record.packets.dropFirst(first).map(\.arrival).sorted()
                XCTAssertLessThan(arrivals.isEmpty ? .max : arrivals[arrivals.count / 2], back)
            }
            XCTAssertEqual(recorder.bytes.map { NumberedPackets.number(of: $0) }, Array(0..<number))
        }
    }

    /// Three times what the socket holds: some is lost, nothing is damaged,
    /// repeated or out of order, and the flow goes on.
    func testMoreThanTheSocketHolds() throws {
        let mac = try XCTUnwrap(LoopbackSocket())
        let recorder = FlowRecorder()
        let flow = try recorder.open(to: mac)
        let goOn = recorder.block()
        let count = 3 * flow.receiveBufferBytes / NumberedPackets.size
        for number in 0..<count { mac.send(NumberedPackets.packet(number), to: flow.localPort) }
        goOn()
        // Alive behind it: numbers from `count` on come through.
        var next = count
        XCTAssertTrue(recorder.wait { record in
            mac.send(NumberedPackets.packet(next), to: flow.localPort)
            next += 1
            return NumberedPackets.number(of: record.packets.last?.bytes ?? []) ?? 0 >= count
        })
        let numbers = recorder.bytes.map { NumberedPackets.number(of: $0) }
        XCTAssertFalse(numbers.contains(nil))
        let whole = numbers.compactMap(\.self)
        XCTAssertTrue(zip(whole, whole.dropFirst()).allSatisfy { $0 < $1 })
        let held = whole.filter { $0 < count }.count
        XCTAssertLessThan(held, count)
        print("media-flow: \(held) packets of \(NumberedPackets.size) bytes waited in \(flow.receiveBufferBytes) bytes")
    }

    /// 240 bursts a second for two seconds to a consumer that has nothing
    /// else to do: nothing is lost. A machine that is too busy to run this
    /// process for a while fills the socket and loses some, so a run with a
    /// loss is played again, twice at most.
    func testTheRateOfAMac() throws {
        for kind in [LoopbackKind.ipv4, .ipv6] {
            for attempt in 1... {
                let run = try play(kind, seconds: 2, away: 0)
                print("media-flow: \(kind), \(run.sent) packets in 2 s: \(run.lost) lost, longest wait \(run.longestWait / 1_000) µs")
                XCTAssertTrue(run.isInOrder)
                if run.lost == 0 { break }
                guard attempt < 3 else { return XCTFail("every run lost packets") }
            }
        }
    }

    private struct Run {
        var sent = 0
        var lost = 0
        var longestWait: UInt64 = 0
        var isInOrder = false
    }

    /// Plays a Mac's rate. `away`: how long, in milliseconds, the consumer
    /// does not come back; it goes at the start of a key picture, each
    /// second or, when it stays for longer than a tenth of the run, once.
    private func play(_ kind: LoopbackKind, seconds: Int, away: Int) throws -> Run {
        let mac = try XCTUnwrap(LoopbackSocket(kind))
        let recorder = FlowRecorder()
        let flow = try recorder.open(to: mac, kind)
        var number = 0
        let start = DispatchTime.now().uptimeNanoseconds
        for burst in 0..<seconds * NumberedPackets.burstsPerSecond {
            let due = start + UInt64(burst) * 1_000_000_000 / UInt64(NumberedPackets.burstsPerSecond)
            let now = DispatchTime.now().uptimeNanoseconds
            if due > now { usleep(UInt32((due - now) / 1_000)) }
            let isKeyPicture = burst % NumberedPackets.burstsPerSecond == 0
            if away > 0, isKeyPicture, away * 10 < seconds * 1_000 || burst == NumberedPackets.burstsPerSecond {
                recorder.queue.async {
                    // Busy and not asleep: a sleep can last far longer than
                    // it was asked to.
                    let back = DispatchTime.now().uptimeNanoseconds + UInt64(away) * 1_000_000
                    while DispatchTime.now().uptimeNanoseconds < back {}
                }
            }
            for _ in 0..<NumberedPackets.packets(inBurst: burst) {
                XCTAssertTrue(mac.send(NumberedPackets.packet(number), to: flow.localPort))
                number += 1
            }
        }
        // Until all is there or nothing more comes.
        var last = -1
        while recorder.record.packets.count < number, recorder.record.packets.count > last {
            last = recorder.record.packets.count
            usleep(500_000)
        }
        let numbers = recorder.bytes.map { NumberedPackets.number(of: $0) ?? -1 }
        return Run(sent: number, lost: number - numbers.count, longestWait: recorder.record.longestWait,
                   isInOrder: !numbers.contains(-1) && zip(numbers, numbers.dropFirst()).allSatisfy { $0 < $1 })
    }

    // MARK: Errors

    /// A port at which nobody listens yet is no end, and the first packet
    /// after somebody does arrives there, although the system answers the
    /// call that sends it with what the one before has met.
    func testAMacThatIsNotThereYet() throws {
        for isBusy in [false, true] {
            var mac = LoopbackSocket()
            let port = try XCTUnwrap(mac?.port)
            let recorder = FlowRecorder()
            let flow = try recorder.open(to: XCTUnwrap(mac))
            mac = nil
            // With the queue blocked, the flow cannot read the error, and
            // the next send is the one to get it.
            let goOn = isBusy ? recorder.block() : {}
            for _ in 0..<3 {
                flow.send([1])
                usleep(20_000)
            }
            guard let again = LoopbackSocket(port: port) else { return XCTFail("somebody took the port") }
            XCTAssertTrue(flow.send([2]))
            XCTAssertEqual(again.receive()?.bytes, [2])
            XCTAssertNil(again.receive(seconds: 0.05), "the try that failed did not send it")
            goOn()
            again.send([3], to: flow.localPort)
            XCTAssertTrue(recorder.wait { !$0.packets.isEmpty })
            XCTAssertEqual(recorder.bytes, [[3]])
            XCTAssertEqual(recorder.record.ends, [])
            print("media-flow: \(flow.counts.passingErrors) errors in passing")
        }
    }

    /// What iOS does to a socket in the background, as far as a Mac can play
    /// it: the socket is dead, the descriptor is not.
    func testASocketThatIsTakenAway() throws {
        // Found by reading.
        let mac = try XCTUnwrap(LoopbackSocket())
        let recorder = FlowRecorder()
        let flow = try recorder.open(to: mac)
        let descriptor = try XCTUnwrap(LoopbackSocket.descriptors(port: flow.localPort).first)
        XCTAssertEqual(shutdown(descriptor, SHUT_RDWR), 0)
        XCTAssertTrue(recorder.waitForEnd())
        XCTAssertEqual(recorder.record.ends, [.socketTaken(0)])
        XCTAssertFalse(flow.send([1]))
        flow.cancel()
        recorder.queue.sync {}
        XCTAssertEqual(recorder.record.ends, [.socketTaken(0)])
        XCTAssertEqual(LoopbackSocket.descriptors(port: flow.localPort), [])

        // Found by sending, which would end the program if the socket were
        // not told otherwise (SIGPIPE).
        let second = FlowRecorder()
        let other = try second.open(to: mac)
        let goOn = second.block()
        let its = try XCTUnwrap(LoopbackSocket.descriptors(port: other.localPort).first)
        XCTAssertEqual(shutdown(its, SHUT_RDWR), 0)
        XCTAssertFalse(other.send([1]))
        goOn()
        XCTAssertTrue(second.waitForEnd())
        XCTAssertEqual(second.record.ends, [.socketTaken(EPIPE)])
    }

    /// Row 91, with a packet that is too long to leave as the refusal.
    func testSendsThatAreRefusedForLong() throws {
        let mac = try XCTUnwrap(LoopbackSocket())
        let recorder = FlowRecorder()
        // Any time at all between two refusals is too long.
        var limits = ARDLimits.standard
        limits.flowRefusedWait = 1
        let flow = try recorder.open(to: mac, limits: limits)
        let tooLong = [UInt8](repeating: 0, count: 100_000)
        XCTAssertFalse(flow.send(tooLong))
        // One of ours that leaves begins anew.
        XCTAssertTrue(flow.send([2]))
        XCTAssertFalse(flow.send(tooLong))
        recorder.queue.sync {}
        XCTAssertEqual(recorder.record.ends, [])
        XCTAssertFalse(flow.send(tooLong))
        XCTAssertTrue(recorder.waitForEnd())
        XCTAssertEqual(recorder.record.ends, [.refused(EMSGSIZE)])
        XCTAssertEqual(flow.counts.unsent, 3)

        // A flow on which the Mac was heard once is one the system lets us
        // have. That there is no way out now is a gap in the network, and what
        // that means is the receiver's to say (29.4).
        let heard = FlowRecorder()
        let known = try heard.open(to: mac, limits: limits)
        mac.send([1], to: known.localPort)
        XCTAssertTrue(heard.wait { $0.packets.count == 1 })
        for _ in 0..<100 { XCTAssertFalse(known.send(tooLong)) }
        heard.queue.sync {}
        XCTAssertEqual(heard.record.ends, [])
        XCTAssertEqual(known.counts.unsent, 100)

        let patient = FlowRecorder()
        let other = try patient.open(to: mac)
        for _ in 0..<100 { XCTAssertFalse(other.send(tooLong)) }
        patient.queue.sync {}
        XCTAssertEqual(patient.record.ends, [], "five seconds have not gone by")
    }

    /// Of the time between two refusals only so much counts as the program ran
    /// for sure (row 93): the network of a phone that wakes up is not there
    /// yet.
    func testRefusalsOnBothSidesOfAPause() throws {
        let mac = try XCTUnwrap(LoopbackSocket())
        let recorder = FlowRecorder()
        var limits = ARDLimits.standard
        limits.flowRefusedWait = 60_000_000
        limits.unattendedGap = 20_000_000
        let flow = try recorder.open(to: mac, limits: limits)
        let tooLong = [UInt8](repeating: 0, count: 100_000)
        XCTAssertFalse(flow.send(tooLong))
        for pause in 1...3 {
            recorder.queue.sync {}
            XCTAssertEqual(recorder.record.ends, [], "\(pause)")
            usleep(80_000)
            XCTAssertFalse(flow.send(tooLong))
        }
        XCTAssertTrue(recorder.waitForEnd())
        XCTAssertEqual(recorder.record.ends, [.refused(EMSGSIZE)])
    }

    func testAFlowThatCannotBeOpened() throws {
        let mac = try XCTUnwrap(LoopbackSocket())
        let before = LoopbackSocket.descriptors().count
        // An address for documentation, which this device does not have.
        let path = RemoteStreamPath(address: LoopbackKind.ipv4.address,
                                    ownAddress: try XCTUnwrap(RemoteAddress(bytes: [192, 0, 2, 1])))
        for _ in 0..<20 {
            XCTAssertThrowsError(try MediaFlow(path: path, port: mac.port, wantedPort: 0,
                                               queue: DispatchSerialQueue(label: "plusard.tests.none"),
                                               handler: { _ in })) {
                XCTAssertEqual($0 as? MediaFlowFailure, MediaFlowFailure(step: .bind, code: EADDRNOTAVAIL))
            }
        }
        // Not equal: a flow of the test before this one may close meanwhile.
        XCTAssertLessThanOrEqual(LoopbackSocket.descriptors().count, before, "the sockets are left open")
    }

    // MARK: The end

    /// What the handler holds is let go of with the end, so a receiver that
    /// holds its flow and is held by the flow's handler does not live on.
    func testTheHandlerIsLetGoOf() throws {
        final class Receiver: Sendable {}
        let mac = try XCTUnwrap(LoopbackSocket())
        var receiver: Receiver? = Receiver()
        weak let held = receiver
        let ended = DispatchSemaphore(value: 0)
        let queue = DispatchSerialQueue(label: "plusard.tests.held")
        let flow = try MediaFlow(path: LoopbackKind.ipv4.path, port: mac.port, wantedPort: 0,
                                 queue: queue) { [receiver] event in
            _ = receiver
            if case .ended = event { ended.signal() }
        }
        receiver = nil
        XCTAssertNotNil(held)
        flow.cancel()
        XCTAssertEqual(ended.wait(timeout: .now() + 60), .success)
        let deadline = Date().addingTimeInterval(60)
        while held != nil, Date() < deadline { usleep(500) }
        XCTAssertNil(held)
    }

    /// The classic fault of such code: a descriptor's number that is used
    /// after its close belongs to somebody else by then. A thousand flows,
    /// four at a time, end under a flood, in every way there is and at any
    /// moment, while others open and close descriptors of their own all the
    /// time and look whether anybody has read, written or closed them.
    func testClosingAThousandTimes() throws {
        let before = LoopbackSocket.descriptors().count
        let ports = Mutex<[UInt16]>([0, 0, 0, 0])
        let isOver = Mutex(false)
        let helpers = DispatchGroup()
        let macs = try (0..<4).map { _ in try XCTUnwrap(LoopbackSocket()) }
        for mac in macs {
            helpers.enter()
            let lane = macs.firstIndex { $0 === mac }!
            Thread.detachNewThread {
                while !isOver.withLock({ $0 }) {
                    let port = ports.withLock { $0[lane] }
                    if port == 0 { usleep(20) } else { mac.send([1, 2, 3, 4], to: port) }
                }
                helpers.leave()
            }
        }
        let neighbours = Mutex((rounds: 0, faults: [String]()))
        for id in 0..<2 {
            helpers.enter()
            Thread.detachNewThread {
                while !isOver.withLock({ $0 }) {
                    let fault = Self.useDescriptors(token: UInt8(id + 100))
                    neighbours.withLock {
                        $0.rounds += 1
                        if let fault { $0.faults.append(fault) }
                    }
                }
                helpers.leave()
            }
        }

        let lanes = DispatchGroup()
        let faults = Mutex<[String]>([])
        let read = Mutex(0)
        for lane in 0..<4 {
            lanes.enter()
            Thread.detachNewThread {
                for round in 0..<250 {
                    let outcome = Self.openAndClose(macs[lane], way: round % 6, moment: UInt32((round * 7_919) % 300),
                                                    waits: round % 50 == 0) {
                        port in ports.withLock { $0[lane] = port }
                    }
                    read.withLock { $0 += outcome.packets }
                    if let fault = outcome.fault {
                        faults.withLock { $0.append("\(lane), \(round): \(fault)") }
                        break
                    }
                }
                lanes.leave()
            }
        }
        XCTAssertEqual(lanes.wait(timeout: .now() + 300), .success)
        isOver.withLock { $0 = true }
        helpers.wait()
        XCTAssertEqual(faults.withLock { $0 }, [])
        let (rounds, strange) = neighbours.withLock { $0 }
        XCTAssertEqual(strange, [])
        XCTAssertGreaterThan(rounds, 0)
        XCTAssertGreaterThan(read.withLock { $0 }, 0)
        // Not equal: a flow of the test before this one may close meanwhile.
        XCTAssertLessThanOrEqual(LoopbackSocket.descriptors().count, before + macs.count, "sockets are left open")
        print("media-flow: 1000 flows closed, \(read.withLock { $0 }) packets read, \(rounds) pairs of others beside them")
    }

    private static func openAndClose(_ mac: LoopbackSocket, way: Int, moment: UInt32, waits: Bool,
                                     target: (UInt16) -> Void) -> (packets: Int, fault: String?) {
        // The only place that holds the flow, so that it can be let go.
        let flow = Mutex<MediaFlow?>(nil)
        let recorder = FlowRecorder(react: { event in
            if way == 2, case .packets = event { flow.withLock { $0 }?.cancel() }
        })
        flow.withLock { $0 = try? recorder.open(to: mac) }
        guard let port = flow.withLock({ $0?.localPort }) else { return (0, "not opened") }
        target(port)
        // One round in fifty waits for a packet: on a busy machine the others
        // are over before the first one comes. Not in way 2, which ends with
        // that packet.
        if waits, way != 2 {
            guard recorder.wait(until: { !$0.packets.isEmpty }) else { return (0, "no packet") }
        }
        usleep(moment)
        switch way {
        case 0:
            recorder.queue.async { flow.withLock { $0 }?.cancel() }
        case 1, 2:
            // The second of them also from within the handler, whichever
            // comes first.
            flow.withLock { $0 }?.cancel()
        case 3:
            flow.withLock { $0 = nil }
        case 4:
            // Sends and cancels from several threads at once.
            let group = DispatchGroup()
            for _ in 0..<3 {
                group.enter()
                Thread.detachNewThread {
                    let flow = flow.withLock { $0 }
                    flow?.send([5])
                    flow?.cancel()
                    flow?.send([6])
                    group.leave()
                }
            }
            group.wait()
        default:
            for descriptor in LoopbackSocket.descriptors(port: port) { shutdown(descriptor, SHUT_RDWR) }
        }
        guard recorder.waitForEnd() else { return (0, "no end") }
        // In every way but one the flow outlives its end, and is asked for
        // more.
        if let flow = flow.withLock({ $0 }) {
            if flow.send([7]) { return (0, "a send after the end") }
            flow.cancel()
        }
        recorder.queue.sync {}
        let record = recorder.record
        let expected: MediaFlowEnd = way == 5 ? .socketTaken(0) : .cancelled
        guard record.ends == [expected], record.eventsAfterTheEnd == 0, record.eventsOffQueue == 0 else {
            return (record.packets.count, "ends \(record.ends), \(record.eventsAfterTheEnd) events after them")
        }
        guard record.packets.allSatisfy({ $0.bytes == [1, 2, 3, 4] }) else { return (0, "somebody else's bytes") }
        return (record.packets.count, nil)
    }

    /// Opens a pair of sockets, sends a word through it and closes it. A
    /// stranger who reads, writes or closes one of them is found out.
    private static func useDescriptors(token: UInt8) -> String? {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0 else { return "no pair: \(errno)" }
        for descriptor in pair { _ = fcntl(descriptor, F_SETFL, O_NONBLOCK) }
        let word = [UInt8](repeating: token, count: 8)
        var read = [UInt8](repeating: 0, count: 64)
        var fault: String?
        if Darwin.send(pair[0], word, word.count, 0) != word.count { fault = "send: \(errno)" }
        sched_yield()
        let count = recv(pair[1], &read, read.count, 0)
        if count != word.count || Array(read[..<max(0, count)]) != word { fault = fault ?? "read \(count): \(errno)" }
        if recv(pair[1], &read, read.count, 0) >= 0 { fault = fault ?? "somebody wrote here" }
        for descriptor in pair where close(descriptor) != 0 { fault = fault ?? "close: \(errno)" }
        return fault
    }

    // MARK: Timed, by hand

    /// What is lost while the consumer is away, and what reading costs, for
    /// docs/benchmarks.md. Runs only with `PLUSRFB_BENCH=1`.
    func testTheFlowTimed() throws {
        guard ProcessInfo.processInfo.environment["PLUSRFB_BENCH"] == "1" else { return }
        for kind in [LoopbackKind.ipv4, .ipv6] {
            for away in [0, 10, 50, 200, 1_000, 2_000] {
                let run = try play(kind, seconds: 5, away: away)
                let often = away == 0 ? "never away" : "away for \(away) ms, once" + (away < 500 ? " a second" : "")
                print("bench-row: | \(kind), \(often) | \(run.sent) | \(run.lost) | "
                    + String(format: "%.1f ms |", Double(run.longestWait) / 1_000_000))
            }
        }
        // Packets that already wait, read by nobody but the flow: the time
        // from the first event to the last.
        let mac = try XCTUnwrap(LoopbackSocket())
        var rounds: [Double] = []
        for _ in 0..<15 {
            let times = Mutex((first: UInt64(0), last: UInt64(0), packets: 0))
            let queue = DispatchSerialQueue(label: "plusard.tests.timed")
            let flow = try MediaFlow(path: LoopbackKind.ipv4.path, port: mac.port, wantedPort: 0, queue: queue) { event in
                guard case .packets(let packets) = event else { return }
                let now = DispatchTime.now().uptimeNanoseconds
                times.withLock {
                    // The first event's own packets were read before it.
                    if $0.first == 0 { $0.first = now } else { $0.packets += packets.count }
                    $0.last = now
                }
            }
            queue.suspend()
            for number in 0..<2_560 { mac.send(NumberedPackets.packet(number), to: flow.localPort) }
            usleep(50_000)
            queue.resume()
            usleep(200_000)
            let (first, last, packets) = times.withLock { $0 }
            XCTAssertGreaterThan(packets, 0)
            rounds.append(Double(last - first) / Double(max(1, packets)) / 1_000)
        }
        print("bench-row: | reading a packet of 1,368 bytes that waits | " + String(format: "%.2f µs |", rounds.sorted()[7]))
    }
}
