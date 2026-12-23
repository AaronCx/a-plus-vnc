import Foundation
import RemoteCore
import Synchronization
import XCTest
@testable import PlusRFB

/// The backend core with hooks PlusRFB leaves empty: a policy that makes a
/// second attempt, and a mask on what the backend may grant.
@MainActor
final class BackendCoreTests: XCTestCase {
    /// A backend the way a client other than PlusRFB wraps a core.
    private final class WrappedBackend: RemoteDesktopBackend {
        let core: BackendCore
        var delegate: (any RemoteDesktopBackendDelegate)? {
            get { core.delegate }
            set { core.delegate = newValue }
        }
        var capabilities: RemoteBackendCapabilities { core.capabilities }
        var frameSink: (any RemoteFrameSink)? {
            get { core.frameSink }
            set { core.frameSink = newValue }
        }
        var statsSink: (any RemoteStatsSink)? {
            get { core.statsSink }
            set { core.statsSink = newValue }
        }

        init(core: BackendCore) {
            self.core = core
            core.owner = self
        }

        func connect() { core.connect() }
        func disconnect() { core.disconnect() }
        func key(_ keysym: RemoteKeysym, down: Bool) { core.key(keysym, down: down) }
        func pointer(x: Int, y: Int, buttons: RemotePointerButtons) { core.pointer(x: x, y: y, buttons: buttons) }
        func scroll(x: Int, y: Int, dx: Int, dy: Int) { core.scroll(x: x, y: y, dx: dx, dy: dy) }
    }

    /// Fails at once with a protocol error.
    private final class FailingOpening: ConnectionOpening {
        func consume(_ piece: Data) -> Result<[OpeningAction], RFBFailure> { .failure(.protocolError("first try")) }
        func credentialArrived(_ credential: CredentialBytes?) -> Result<[OpeningAction], RFBFailure> {
            credential?.wipe()
            return .failure(.internalError)
        }
        func computed(_ result: any OpeningComputationResult) -> Result<[OpeningAction], RFBFailure> {
            .failure(.internalError)
        }
        func streamEnded() -> RFBFailure { .closedDuringHandshake(.version) }
        func timeIsUp() -> RFBFailure { .handshakeTimeout(.version) }
        var awaiting: RFBFailure.Step { .version }
        var waitLimit: UInt64? { nil }
        func cancel() {}
    }

    /// One retry with RFB's parts, then the end with its own sentence.
    private final class OneRetry: AttemptPolicy {
        private(set) var failures: [RFBFailure] = []
        func next(after failure: RFBFailure, wasConnected: Bool) -> AttemptDecision {
            failures.append(failure)
            if failures.count == 1 {
                return .attempt(.plain, mode: RemoteSessionMode(name: "VNC", isEncrypted: false, notice: "retried"))
            }
            return .end(RemoteBackendError(.connection, message: "No more attempts.", offersUnencryptedRetry: true))
        }
    }

    /// Records states and modes in one order.
    private final class Recorder: RemoteDesktopBackendDelegate {
        private(set) var lines: [String] = []
        /// Called inside the owner's call, after the line was noted.
        var onMode: (() -> Void)?
        func backend(_ backend: any RemoteDesktopBackend, didChangeState state: RemoteConnectionState) {
            lines.append("state \(state)")
        }
        func backend(_ backend: any RemoteDesktopBackend, didRequest request: RemoteCredentialRequest,
                     completion: @escaping @MainActor (RemoteCredential?) -> Void) {
            completion(nil)
        }
        func backend(_ backend: any RemoteDesktopBackend, didChangeFramebufferSize size: CGSize) {}
        func backend(_ backend: any RemoteDesktopBackend, didUpdateCursorShape shape: CGImage?, hotspot: CGPoint) {}
        func backend(_ backend: any RemoteDesktopBackend, didMovePointerTo position: CGPoint) {}
        func backend(_ backend: any RemoteDesktopBackend, didChangeMode mode: RemoteSessionMode) {
            lines.append("mode \(mode.name) \(mode.notice ?? "")")
            onMode?()
        }
    }

    private func wait(seconds: Double = 10, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
        }
    }

    private func backend(streams: [ScriptedStream], policy: OneRetry, allowed: RemoteBackendCapabilities)
        -> (WrappedBackend, RecordingDelegate, RecordingSink) {
        let next = StreamQueue(streams)
        var first = LinkParts()
        first.makeOpening = { _ in FailingOpening() }
        let core = BackendCore(configuration: PlusRFBConfiguration(host: "example.invalid", port: 5999),
                               options: .standard, makeStream: { () throws(RFBFailure) in next.take() },
                               parts: first, policy: policy, allowed: allowed)
        let backend = WrappedBackend(core: core)
        let delegate = RecordingDelegate()
        let sink = RecordingSink()
        backend.delegate = delegate
        backend.frameSink = sink
        return (backend, delegate, sink)
    }

    /// Hands out one stream for each attempt, in order.
    private final class StreamQueue: @unchecked Sendable {
        private let lock = NSLock()
        private var streams: [ScriptedStream]
        init(_ streams: [ScriptedStream]) { self.streams = streams }
        func take() -> ScriptedStream {
            lock.lock()
            defer { lock.unlock() }
            return streams.removeFirst()
        }
    }

    func testAFailedAttemptIsFollowedByTheNextWithoutADisconnect() {
        let policy = OneRetry()
        let first = ScriptedStream([.send([1]), .quiet])
        let second = ScriptedStream([.send(ServerBytes.handshake(width: 4, height: 4)), .quiet])
        let (backend, delegate, _) = backend(streams: [first, second], policy: policy,
                                             allowed: [.updateStatistics, .clipboardReceive])
        let recorder = Recorder()
        backend.delegate = recorder
        backend.connect()
        wait { recorder.lines.contains("state connected") || recorder.lines.contains { $0.hasPrefix("state disconnected") } }
        XCTAssertEqual(recorder.lines, ["state connecting", "mode VNC retried", "state connected"])
        XCTAssertEqual(policy.failures, [.protocolError("first try")])
        // The grant is masked: RFB's session grants both clipboard
        // capabilities, this backend allows one.
        XCTAssertEqual(backend.capabilities, [.updateStatistics, .clipboardReceive])
        backend.disconnect()
        wait { recorder.lines.last?.hasPrefix("state disconnected") == true }
        XCTAssertEqual(recorder.lines.last, "state disconnected(nil)")
        withExtendedLifetime(delegate) {}
    }

    /// A drag under way when the attempt ends: the next attempt's host never
    /// saw the press, so its wheel steps carry no button.
    func testTheNextAttemptForgetsTheButtonsHeldInTheLast() {
        let policy = OneRetry()
        let handshake = ServerBytes.handshake(width: 4, height: 4)
        let first = ScriptedStream([.send(handshake), .held, .end(.failed("gone"))])
        let second = ScriptedStream([.send(handshake), .quiet])
        let next = StreamQueue([first, second])
        let core = BackendCore(configuration: PlusRFBConfiguration(host: "example.invalid", port: 5999),
                               options: .standard, makeStream: { () throws(RFBFailure) in next.take() },
                               policy: policy, allowed: [.updateStatistics])
        let backend = WrappedBackend(core: core)
        let recorder = Recorder()
        backend.delegate = recorder
        backend.connect()
        wait { recorder.lines.contains("state connected") }
        let press = ClientMessage.pointerEvent(mask: RFBNumbers.PointerMask.left, x: 1, y: 1)
        backend.pointer(x: 1, y: 1, buttons: [.left])
        wait { first.written.suffix(press.count).elementsEqual(press) }
        XCTAssertEqual(Array(first.written.suffix(press.count)), press)
        first.release()
        wait { recorder.lines.filter { $0 == "state connected" }.count == 2 }
        XCTAssertEqual(policy.failures, [.transport(.failed("gone"))])
        backend.scroll(x: 1, y: 1, dx: 0, dy: 1)
        let wheel = ClientMessage.pointerEvent(mask: RFBNumbers.PointerMask.wheelDown, x: 1, y: 1)
        let still = ClientMessage.pointerEvent(mask: 0, x: 1, y: 1)
        // Two PointerEvents at the end, whatever their masks.
        let pair = wheel.count + still.count
        wait { second.written.count >= pair && second.written.suffix(pair).first == wheel[0]
            && second.written.suffix(still.count).first == still[0] }
        XCTAssertEqual(Array(second.written.suffix(wheel.count + still.count)), wheel + still)
        backend.disconnect()
        wait { recorder.lines.last?.hasPrefix("state disconnected") == true }
    }

    /// A drag that goes on while the next attempt is under way: its moves
    /// are dropped, and so is the press they carry.
    func testAPressMadeBetweenAttemptsIsNotHeldAfterIt() {
        let policy = OneRetry()
        let handshake = ServerBytes.handshake(width: 4, height: 4)
        let first = ScriptedStream([.send(handshake), .held, .end(.failed("gone"))])
        let second = ScriptedStream([.held, .send(handshake), .quiet])
        let next = StreamQueue([first, second])
        let core = BackendCore(configuration: PlusRFBConfiguration(host: "example.invalid", port: 5999),
                               options: .standard, makeStream: { () throws(RFBFailure) in next.take() },
                               policy: policy, allowed: [.updateStatistics])
        let backend = WrappedBackend(core: core)
        let recorder = Recorder()
        backend.delegate = recorder
        backend.connect()
        wait { recorder.lines.contains("state connected") }
        first.release()
        wait { recorder.lines.filter { $0 == "state connecting" }.count == 2 }
        backend.pointer(x: 1, y: 1, buttons: [.left])
        second.release()
        wait { recorder.lines.filter { $0 == "state connected" }.count == 2 }
        backend.scroll(x: 1, y: 1, dx: 0, dy: 1)
        let wheel = ClientMessage.pointerEvent(mask: RFBNumbers.PointerMask.wheelDown, x: 1, y: 1)
        let still = ClientMessage.pointerEvent(mask: 0, x: 1, y: 1)
        let pair = wheel.count + still.count
        // The two PointerEvents at the end, whatever their masks.
        wait { second.written.count >= pair && second.written.suffix(pair).first == wheel[0]
            && second.written.suffix(still.count).first == still[0] }
        XCTAssertEqual(Array(second.written.suffix(pair)), wheel + still)
        backend.disconnect()
        wait { recorder.lines.last?.hasPrefix("state disconnected") == true }
    }

    // MARK: A host that closes before it answers (rfb.md 19, row 37)

    /// Every stream asked for, with the time it was asked for.
    private final class CountingQueue: @unchecked Sendable {
        private let lock = NSLock()
        private var streams: [ScriptedStream]
        private var times: [Date] = []
        /// The first of them, for a test that lets it go on.
        let first: ScriptedStream?
        init(_ streams: [ScriptedStream]) {
            self.streams = streams
            first = streams.first
        }
        var asked: [Date] {
            lock.lock()
            defer { lock.unlock() }
            return times
        }
        func take() throws(RFBFailure) -> ScriptedStream {
            lock.lock()
            defer { lock.unlock() }
            times.append(Date())
            guard !streams.isEmpty else { throw .internalError }
            return streams.removeFirst()
        }
    }

    private func plainBackend(_ streams: [ScriptedStream], waits: [Int], policy: OneRetry? = nil,
                              options: RFBOptions = .standard)
        -> (WrappedBackend, Recorder, CountingQueue, RecordingSink) {
        let queue = CountingQueue(streams)
        var options = options
        options.limits.greetingWaits = waits
        let core = BackendCore(configuration: PlusRFBConfiguration(host: "example.invalid", port: 5999), options: options,
                               makeStream: { () throws(RFBFailure) in try queue.take() }, policy: policy,
                               allowed: RemoteBackendCapabilities(rawValue: .max))
        let backend = WrappedBackend(core: core)
        let recorder = Recorder()
        let sink = RecordingSink()
        backend.delegate = recorder
        backend.frameSink = sink
        return (backend, recorder, queue, sink)
    }

    private static let closed = ScriptedStream.Step.end(.closedByPeer)
    private static let reset = ScriptedStream.Step.end(.reset("Connection reset by peer"))
    private let tryingAgain = "mode VNC VNC: the host closed the connection before it answered; trying again"

    func testAHostThatClosesBeforeItsFirstByteIsTriedAgain() {
        let last = ScriptedStream([.send(ServerBytes.handshake(width: 4, height: 4)), .quiet])
        let policy = OneRetry()
        let (backend, recorder, queue, _) = plainBackend(
            [ScriptedStream([Self.closed]), ScriptedStream([Self.reset]),
             // A busy system can report the reset before it says that the
             // stream was ready.
             ScriptedStream([], opening: .ended(.reset("Connection reset by peer"))), last],
            waits: [30, 60, 90], policy: policy)
        backend.connect()
        wait { recorder.lines.contains("state connected") || recorder.lines.contains { $0.hasPrefix("state disconnected") } }
        // Said while it waits, and taken back before the session is up.
        XCTAssertEqual(recorder.lines, ["state connecting", tryingAgain, tryingAgain, tryingAgain, "mode VNC ",
                                        "state connected"])
        XCTAssertEqual(policy.failures, [], "the policy does not hear of it")
        let asked = queue.asked
        XCTAssertEqual(asked.count, 4)
        XCTAssertGreaterThanOrEqual(asked[1].timeIntervalSince(asked[0]), 0.030)
        XCTAssertGreaterThanOrEqual(asked[2].timeIntervalSince(asked[1]), 0.060)
        backend.disconnect()
        wait { recorder.lines.last == "state disconnected(nil)" }
        XCTAssertEqual(recorder.lines.suffix(2), ["state disconnecting", "state disconnected(nil)"])
    }

    func testTheTriesEndWithASentenceOfTheirOwn() {
        let (backend, recorder, queue, sink) = plainBackend((0..<4).map { _ in ScriptedStream([Self.closed]) },
                                                            waits: [1, 1, 1])
        backend.connect()
        wait { recorder.lines.contains { $0.hasPrefix("state disconnected") } }
        XCTAssertEqual(queue.asked.count, 4)
        let error = RemoteBackendError(.connection, message: "example.invalid closed the connection each time before "
                                       + "it answered. Try again in a moment.")
        XCTAssertEqual(recorder.lines, ["state connecting", tryingAgain, tryingAgain, tryingAgain,
                                        "state \(RemoteConnectionState.disconnected(error))"])
        XCTAssertNil(backend.core.link)
        backend.disconnect()
        XCTAssertEqual(sink.recorded, [.attach, .detach, .attach, .detach, .attach, .detach, .attach, .detach])
    }

    /// A clock that stands still until the test moves it.
    private final class HandClock: Sendable {
        private let time = Mutex<UInt64>(1)
        var now: UInt64 { time.withLock { $0 } }
        func advance(seconds: UInt64) { time.withLock { $0 += seconds * 1_000_000_000 } }
    }

    /// A host that takes its time to close: the tries are bounded by the
    /// time since the first one, not by their number alone. Each attempt of
    /// the policy's has that time to itself.
    func testNoTryBeginsAfterTheTimeForThemIsOver() {
        for (seconds, tries) in [(0, 5), (4, 5), (5, 4), (6, 4), (7, 3), (19, 2), (20, 1)] as [(UInt64, Int)] {
            let clock = HandClock()
            var options = RFBOptions.standard
            options.clock = { clock.now }
            let policy = OneRetry()
            let hosts = (0..<10).map { _ in ScriptedStream([.held, Self.closed]) }
            let (backend, recorder, queue, _) = plainBackend(hosts, waits: [1, 1, 1, 1], policy: policy, options: options)
            backend.connect()
            for host in hosts {
                wait { host.hasOutstandingReceive || recorder.lines.last?.hasPrefix("state disconnected") == true }
                guard host.hasOutstandingReceive else { break }
                clock.advance(seconds: seconds)
                host.release()
            }
            wait { recorder.lines.last?.hasPrefix("state disconnected") == true }
            XCTAssertEqual(queue.asked.count, 2 * tries, "a host that closes after \(seconds) s")
            XCTAssertEqual(policy.failures, [.closedUnanswered, .closedUnanswered])
        }
    }

    /// The app sleeps during a wait and wakes long after it: the wait's end
    /// is late, and no try follows it.
    func testNoTryBeginsWhenTheWaitEndsTooLate() {
        for (seconds, tries) in [(0, 2), (19, 2), (21, 1), (600, 1)] as [(UInt64, Int)] {
            let clock = HandClock()
            var options = RFBOptions.standard
            options.clock = { clock.now }
            let (backend, recorder, queue, sink) = plainBackend((0..<2).map { _ in ScriptedStream([Self.closed]) },
                                                                waits: [1], options: options)
            recorder.onMode = { clock.advance(seconds: seconds) }
            backend.connect()
            wait { recorder.lines.last?.hasPrefix("state disconnected") == true }
            let error = RemoteBackendError(.connection, message: "example.invalid closed the connection each time before "
                                           + "it answered. Try again in a moment.")
            XCTAssertEqual(recorder.lines, ["state connecting", tryingAgain,
                                            "state \(RemoteConnectionState.disconnected(error))"], "\(seconds) s")
            XCTAssertEqual(queue.asked.count, tries, "\(seconds) s")
            // The sink keeps the last attempt's picture until the owner closes.
            backend.disconnect()
            XCTAssertEqual(sink.recorded, Array(repeating: [.attach, .detach], count: tries).flatMap { $0 })
        }
    }

    /// A Mac's service that is about to end after a session still greets, and
    /// closes in place of its list (ard.md 33.10). It was sent our version
    /// and no more.
    func testAHostThatOnlyGreetsIsTriedAgain() {
        for (greeting, ours) in [("RFB 003.889\n", "RFB 003.008\n"), ("RFB 003.008\n", "RFB 003.008\n"),
                                 ("RFB 003.003\n", "RFB 003.003\n")] {
            for end in [Self.closed, Self.reset] {
                let policy = OneRetry()
                let only = ScriptedStream([.send(Array(greeting.utf8)), end])
                let last = ScriptedStream([.send(ServerBytes.handshake(width: 4, height: 4)), .quiet])
                let (backend, recorder, queue, _) = plainBackend([only, last], waits: [1, 1], policy: policy)
                backend.connect()
                wait { recorder.lines.contains("state connected")
                    || recorder.lines.contains { $0.hasPrefix("state disconnected") } }
                XCTAssertEqual(recorder.lines, ["state connecting", tryingAgain, "mode VNC ", "state connected"], greeting)
                XCTAssertEqual(queue.asked.count, 2, greeting)
                XCTAssertEqual(policy.failures, [], greeting)
                // The answer may still be on its way when the end comes.
                XCTAssertTrue(only.written.isEmpty || only.written == Array(ours.utf8), greeting)
                backend.disconnect()
                wait { recorder.lines.last == "state disconnected(nil)" }
            }
        }
    }

    /// Part of a greeting, or the first byte after it, is an answer, and so
    /// is any other end.
    func testOnlyAHostThatDidNotAnswerIsTriedAgain() {
        for steps: [ScriptedStream.Step] in [[.send(Array("RFB 0".utf8)), Self.closed], [.end(.refused("Connection refused"))],
                                             [.end(.failed("Network is down"))],
                                             [.send(Array("RFB 0".utf8)), Self.reset],
                                             [.send(Array("RFB 003.008\n".utf8)), .end(.failed("Network is down"))],
                                             [.send(Array("RFB 003.008\n".utf8) + [2]), Self.closed],
                                             [.send(Array("RFB 003.008\n".utf8) + [0]), Self.reset],
                                             [.send(Array("RFB 003.003\n".utf8) + [0]), Self.closed],
                                             [.send(Array("SSH-2.0-Open".utf8)), Self.closed]] {
            let (backend, recorder, queue, _) = plainBackend([ScriptedStream(steps)], waits: [1, 1])
            backend.connect()
            wait { recorder.lines.contains { $0.hasPrefix("state disconnected") } }
            XCTAssertEqual(queue.asked.count, 1, "\(steps)")
            XCTAssertEqual(recorder.lines.filter { $0.hasPrefix("mode") }, [])
        }
    }

    // MARK: The rest a Mac gets after a session (rfb.md 19, row 38)

    /// A session with a host that greets as a Mac or not, at a port of its
    /// own for each test: the ends are remembered for the whole process.
    private func session(port: Int, greeting: String = "RFB 003.889\n", then streams: [ScriptedStream] = [],
                         rest: Int, clock: HandClock? = nil, policy: OneRetry? = nil, end: ScriptedStream.Step = .quiet)
        -> (WrappedBackend, Recorder, CountingQueue) {
        let bytes = Array(greeting.utf8) + ServerBytes.handshake(width: 4, height: 4).dropFirst(12)
        let queue = CountingQueue([ScriptedStream([.send(bytes), .held, end])] + streams)
        var options = RFBOptions.standard
        options.limits.macRestMilliseconds = rest
        if let clock { options.clock = { clock.now } }
        let core = BackendCore(configuration: PlusRFBConfiguration(host: "example.invalid", port: port), options: options,
                               makeStream: { () throws(RFBFailure) in try queue.take() }, policy: policy,
                               allowed: RemoteBackendCapabilities(rawValue: .max))
        let backend = WrappedBackend(core: core)
        let recorder = Recorder()
        backend.delegate = recorder
        return (backend, recorder, queue)
    }

    /// Turns the main loop for a while in which nothing is to happen.
    private func letTimePass() {
        let deadline = Date().addingTimeInterval(0.2)
        wait { Date() > deadline }
    }

    /// The clock stands still until the test moves it, so however slow the
    /// machine is, the rest is over when the test says so.
    func testTheNextConnectionToAMacWaitsAMoment() {
        for letsGo in [false, true] {
            let port = letsGo ? 6001 : 6002
            let clock = HandClock()
            var (first, heard, _): (WrappedBackend?, Recorder, CountingQueue) = session(port: port, rest: 20, clock: clock)
            first?.connect()
            wait { heard.lines.contains("state connected") }
            if letsGo { first = nil } else { first?.disconnect() }
            let (second, recorder, queue) = session(port: port, rest: 20, clock: clock)
            second.connect()
            XCTAssertEqual(recorder.lines, [], "never inside the call")
            letTimePass()
            XCTAssertEqual(recorder.lines, ["state connecting"])
            XCTAssertEqual(queue.asked, [], "the owner hears of it, the Mac does not; lets go: \(letsGo)")
            clock.advance(seconds: 1)
            wait { recorder.lines.contains("state connected") }
            XCTAssertEqual(recorder.lines, ["state connecting", "state connected"])
            second.disconnect()
            wait { recorder.lines.last == "state disconnected(nil)" }
        }
    }

    /// By the real clock, with what a session has as its limit.
    func testTheRestByTheRealClock() {
        let rest = RFBOptions.standard.limits.macRestMilliseconds
        let (first, heard, _) = session(port: 6010, rest: rest)
        first.connect()
        wait { heard.lines.contains("state connected") }
        let ended = Date()
        first.disconnect()
        let (second, recorder, queue) = session(port: 6010, rest: rest)
        second.connect()
        wait { recorder.lines.contains("state connected") }
        XCTAssertGreaterThanOrEqual(queue.asked.first?.timeIntervalSince(ended) ?? 0, 1.199)
        second.disconnect()
    }

    /// Two sessions with one Mac: the second ends while a third connection
    /// already waits for the first one's rest.
    func testASessionThatEndsMeanwhileMakesTheRestLonger() {
        let clock = HandClock()
        let (one, heardOne, _) = session(port: 6011, rest: 500, clock: clock)
        let (other, heardOther, _) = session(port: 6011, rest: 500, clock: clock)
        one.connect()
        other.connect()
        wait { heardOne.lines.contains("state connected") && heardOther.lines.contains("state connected") }
        one.disconnect()
        let (third, recorder, queue) = session(port: 6011, rest: 500, clock: clock)
        third.connect()
        clock.advance(seconds: 1)
        other.disconnect()
        let deadline = Date().addingTimeInterval(0.8)
        wait { Date() > deadline }
        XCTAssertEqual(queue.asked, [])
        clock.advance(seconds: 1)
        wait { recorder.lines.contains("state connected") }
        XCTAssertEqual(queue.asked.count, 1)
        third.disconnect()
    }

    /// The owner closes while the session comes up: the Mac has had one.
    func testASessionTheOwnerNeverHeardOfCountsToo() {
        let clock = HandClock()
        let (first, heard, streams) = session(port: 6012, rest: 20, clock: clock)
        first.connect()
        // Without turning the main loop, so the owner has heard nothing.
        let deadline = Date().addingTimeInterval(10)
        // Our version, the type, ClientInit and the pixel format: it is up.
        while streams.first.map({ $0.written.count < 12 + 1 + 1 + 20 }) == true, Date() < deadline { usleep(1_000) }
        usleep(20_000)
        first.disconnect()
        wait { heard.lines.last == "state disconnected(nil)" }
        XCTAssertFalse(heard.lines.contains("state connected"))
        let (second, recorder, queue) = session(port: 6012, rest: 20, clock: clock)
        second.connect()
        letTimePass()
        XCTAssertEqual(queue.asked, [])
        clock.advance(seconds: 1)
        wait { recorder.lines.contains("state connected") }
        second.disconnect()
    }

    /// Another host, another port of the same one, a Mac that has had its
    /// rest, and one that nobody signed in to.
    func testNobodyElseIsMadeToWait() {
        let hour = 3_600_000
        for (greeting, port, next, rest) in [("RFB 003.008\n", 6003, 6003, hour), ("RFB 003.889\n", 6004, 6005, hour),
                                             ("RFB 003.889\n", 6006, 6006, 0)] {
            let (first, heard, _) = session(port: port, greeting: greeting, rest: hour)
            first.connect()
            wait { heard.lines.contains("state connected") }
            first.disconnect()
            let (second, recorder, queue) = session(port: next, greeting: greeting, rest: rest)
            second.connect()
            wait(seconds: 5) { queue.asked.count == 1 }
            XCTAssertEqual(queue.asked.count, 1, "\(greeting) \(port) \(next)")
            wait { recorder.lines.contains("state connected") }
            second.disconnect()
        }
        let closed = CountingQueue([ScriptedStream([.send(Array("RFB 003.889\n".utf8) + [1]), Self.closed])])
        let core = BackendCore(configuration: PlusRFBConfiguration(host: "example.invalid", port: 6007), options: .standard,
                               makeStream: { () throws(RFBFailure) in try closed.take() }, allowed: [])
        let backend = WrappedBackend(core: core)
        let heard = Recorder()
        backend.delegate = heard
        backend.connect()
        wait { heard.lines.last?.hasPrefix("state disconnected") == true }
        let (second, _, queue) = session(port: 6007, rest: hour)
        second.connect()
        wait(seconds: 5) { queue.asked.count == 1 }
        XCTAssertEqual(queue.asked.count, 1)
        second.disconnect()
    }

    func testTheOwnerEndsTheRestAtOnce() {
        let clock = HandClock()
        let (first, heard, _) = session(port: 6008, rest: 20, clock: clock)
        first.connect()
        wait { heard.lines.contains("state connected") }
        first.disconnect()
        let (second, recorder, queue) = session(port: 6008, rest: 20, clock: clock)
        second.connect()
        letTimePass()
        second.disconnect()
        wait { recorder.lines.last == "state disconnected(nil)" }
        clock.advance(seconds: 1)
        letTimePass()
        XCTAssertEqual(recorder.lines, ["state connecting", "state disconnecting", "state disconnected(nil)"])
        XCTAssertEqual(queue.asked, [])
    }

    /// The way back after a session that broke is a new connection as well.
    func testAnAttemptAfterASessionWaitsToo() {
        let clock = HandClock()
        let bytes = Array("RFB 003.889\n".utf8) + ServerBytes.handshake(width: 4, height: 4).dropFirst(12)
        let (backend, recorder, queue) = session(port: 6009, then: [ScriptedStream([.send(bytes), .quiet])], rest: 20,
                                                 clock: clock, policy: OneRetry(), end: .end(.failed("gone")))
        backend.connect()
        wait { recorder.lines.contains("state connected") }
        queue.first?.release()
        wait { recorder.lines.filter { $0 == "state connecting" }.count == 2 }
        letTimePass()
        XCTAssertEqual(queue.asked.count, 1)
        clock.advance(seconds: 1)
        wait { recorder.lines.filter { $0 == "state connected" }.count == 2 }
        XCTAssertEqual(queue.asked.count, 2)
        backend.disconnect()
        wait { recorder.lines.last == "state disconnected(nil)" }
    }

    func testTheOwnerEndsTheWaitAtOnce() {
        let (backend, recorder, queue, sink) = plainBackend([ScriptedStream([Self.closed])], waits: [15_000])
        backend.connect()
        wait { recorder.lines.contains(tryingAgain) }
        let began = Date()
        backend.disconnect()
        // Never inside the call.
        XCTAssertEqual(recorder.lines, ["state connecting", tryingAgain])
        backend.disconnect()
        wait { recorder.lines.last == "state disconnected(nil)" }
        XCTAssertLessThan(Date().timeIntervalSince(began), 5)
        XCTAssertEqual(recorder.lines, ["state connecting", tryingAgain, "state disconnecting", "state disconnected(nil)"])
        XCTAssertEqual(queue.asked.count, 1)
        XCTAssertEqual(sink.recorded, [.attach, .detach])
    }

    /// Neither an owner that closes nor one that lets go is followed by
    /// another connection.
    func testNoTryFollowsTheOwnersEnd() {
        for letsGo in [false, true] {
            var (backend, recorder, queue, _): (WrappedBackend?, Recorder, CountingQueue, RecordingSink) = plainBackend(
                [ScriptedStream([Self.closed])], waits: [40])
            backend?.connect()
            wait { recorder.lines.contains(tryingAgain) }
            if letsGo { backend = nil } else { backend?.disconnect() }
            let deadline = Date().addingTimeInterval(0.2)
            wait { Date() > deadline }
            XCTAssertEqual(queue.asked.count, 1, "lets go: \(letsGo)")
            XCTAssertEqual(recorder.lines.last, letsGo ? tryingAgain : "state disconnected(nil)")
        }
    }

    /// An attempt of the policy's meets the same closed door, as the way
    /// back after a session does, and has the waits to itself.
    func testEachAttemptOfThePolicyHasItsOwnTries() {
        let handshake = ServerBytes.handshake(width: 4, height: 4)
        let first = ScriptedStream([.send(handshake), .held, .end(.failed("gone"))])
        let last = ScriptedStream([.send(handshake), .quiet])
        let policy = OneRetry()
        let (backend, recorder, _, _) = plainBackend(
            [ScriptedStream([Self.closed]), first, ScriptedStream([Self.closed]), last], waits: [1], policy: policy)
        backend.connect()
        wait { recorder.lines.contains("state connected") }
        first.release()
        wait { recorder.lines.filter { $0 == "state connected" }.count == 2 }
        // The attempt's own notice comes back once the host has answered.
        XCTAssertEqual(recorder.lines, ["state connecting", tryingAgain, "mode VNC ", "state connected",
                                        "mode VNC retried", "state connecting", tryingAgain, "mode VNC retried",
                                        "state connected"])
        XCTAssertEqual(policy.failures, [.transport(.failed("gone"))])
        backend.disconnect()
        wait { recorder.lines.last == "state disconnected(nil)" }
    }

    // MARK: The way back after a session (ard.md 29.5)

    /// Answers each failure with the next of these.
    private final class Decisions: AttemptPolicy {
        private var decisions: [AttemptDecision]
        private(set) var failures: [RFBFailure] = []
        init(_ decisions: [AttemptDecision]) { self.decisions = decisions }
        func next(after failure: RFBFailure, wasConnected: Bool) -> AttemptDecision {
            failures.append(failure)
            guard !decisions.isEmpty else { return .end(RemoteBackendError(.connection, message: "No more.")) }
            return decisions.removeFirst()
        }
    }

    /// A backend with a session up whose stream then fails.
    private func brokenSession(then streams: [ScriptedStream], _ decisions: [AttemptDecision], waits: [Int] = [])
        -> (WrappedBackend, Recorder, CountingQueue, RecordingSink, Decisions) {
        let first = ScriptedStream([.send(ServerBytes.handshake(width: 4, height: 4)), .held, .end(.failed("gone"))])
        let queue = CountingQueue([first] + streams)
        let policy = Decisions(decisions)
        var options = RFBOptions.standard
        options.limits.greetingWaits = waits
        let core = BackendCore(configuration: PlusRFBConfiguration(host: "example.invalid", port: 5999), options: options,
                               makeStream: { () throws(RFBFailure) in try queue.take() }, policy: policy,
                               allowed: RemoteBackendCapabilities(rawValue: .max))
        let backend = WrappedBackend(core: core)
        let (recorder, sink) = (Recorder(), RecordingSink())
        backend.delegate = recorder
        backend.frameSink = sink
        backend.connect()
        wait { recorder.lines.contains("state connected") }
        first.release()
        return (backend, recorder, queue, sink, policy)
    }

    private static let unreachable = ScriptedStream.Step.end(.unreachable("No route to host"))

    /// Three attempts that reach nobody, each after its pause, a host that
    /// closes twice before it answers, and the session: the owner hears of one
    /// new connection, and the sink never has to let go of its picture.
    func testAttemptsWithAPauseKeepThePictureAndAreToldOnce() {
        let mode = RemoteSessionMode(name: "VNC", isEncrypted: false, notice: "back")
        let (backend, recorder, queue, sink, policy) = brokenSession(
            then: [ScriptedStream([Self.unreachable]), ScriptedStream([Self.unreachable]), ScriptedStream([Self.closed]),
                   ScriptedStream([Self.closed]), ScriptedStream([.send(ServerBytes.handshake(width: 4, height: 4)), .quiet])],
            [.attempt(.plain, mode: mode, keepsPicture: true),
             .attempt(.plain, mode: nil, keepsPicture: true, afterMilliseconds: 40),
             // What the first one was given to keep is still there.
             .attempt(.plain, mode: nil, afterMilliseconds: 60)], waits: [1, 1])
        wait { recorder.lines.filter { $0 == "state connected" }.count == 2 }
        XCTAssertEqual(recorder.lines, ["state connecting", "state connected", "mode VNC back", "state connecting",
                                        tryingAgain, tryingAgain, "mode VNC back", "state connected"])
        XCTAssertEqual(policy.failures.count, 3)
        let asked = queue.asked
        XCTAssertEqual(asked.count, 6)
        XCTAssertGreaterThanOrEqual(asked[2].timeIntervalSince(asked[1]), 0.040)
        XCTAssertGreaterThanOrEqual(asked[3].timeIntervalSince(asked[2]), 0.060)
        XCTAssertFalse(sink.recorded.contains(.detach))
        backend.disconnect()
        wait { recorder.lines.last == "state disconnected(nil)" }
        XCTAssertEqual(sink.recorded.filter { $0 == .detach }.count, 1)
    }

    /// The surface of a new connection is black until an update has drawn on it.
    /// A sink that was left a picture is not told of an update's end before
    /// that, and one that was left none hears of every end.
    func testAKeptPictureStaysUntilTheNextConnectionHasDrawn() {
        let stream = ServerBytes.handshake(width: 4, height: 4) + update([]) + update([])
            + update([ServerBytes.painted(1, 1, 2, 1, 0x00ff_0000)]) + update([])
        for keeps in [true, false] {
            let (backend, recorder, _, sink, _) = brokenSession(
                then: [ScriptedStream([.send(stream), .quiet])], [.attempt(.plain, mode: nil, keepsPicture: keeps)])
            let before: [RecordingSink.Call] = keeps ? [] : [.end, .end]
            let expected = [.attach, .change(width: 4, height: 4)] + before
                + [.update(x: 1, y: 1, width: 2, height: 1), .end, .end]
            wait { sink.recorded.suffix(2) == [.end, .end] && sink.recorded.contains(expected[expected.count - 3]) }
            let again = sink.recorded.lastIndex(of: .attach) ?? 0
            XCTAssertEqual(Array(sink.recorded[again...]), expected, "keeps: \(keeps)")
            backend.disconnect()
            wait { recorder.lines.last == "state disconnected(nil)" }
        }
    }

    /// An attempt that is not to keep it takes it away, and one that keeps it
    /// has nothing to do with the next session's end.
    func testAPictureIsKeptOnlyUntilTheNextSession() {
        let second = ScriptedStream([.send(ServerBytes.handshake(width: 4, height: 4)), .held, .end(.failed("gone"))])
        let (backend, recorder, _, sink, _) = brokenSession(
            then: [second, ScriptedStream([.send(ServerBytes.handshake(width: 4, height: 4)), .quiet])],
            [.attempt(.plain, mode: nil, keepsPicture: true), .attempt(.plain, mode: nil)])
        wait { recorder.lines.filter { $0 == "state connected" }.count == 2 }
        XCTAssertFalse(sink.recorded.contains(.detach))
        second.release()
        wait { recorder.lines.filter { $0 == "state connected" }.count == 3 }
        XCTAssertEqual(sink.recorded.filter { $0 == .detach }.count, 1)
        XCTAssertEqual(recorder.lines.filter { $0 == "state connecting" }.count, 3)
        backend.disconnect()
        wait { recorder.lines.last == "state disconnected(nil)" }
    }

    /// The owner ends an attempt in its pause, and one that lets go of the
    /// backend then is followed by none either.
    func testTheOwnerEndsThePauseAtOnce() {
        for letsGo in [false, true] {
            var (backend, recorder, queue, sink, _): (WrappedBackend?, Recorder, CountingQueue, RecordingSink, Decisions)
                = brokenSession(then: [], [.attempt(.plain, mode: nil, keepsPicture: true,
                                                    afterMilliseconds: letsGo ? 40 : 15_000)])
            wait { recorder.lines.filter { $0 == "state connecting" }.count == 2 }
            XCTAssertFalse(sink.recorded.contains(.detach))
            let began = Date()
            if letsGo { backend = nil } else { backend?.disconnect() }
            letTimePass()
            if !letsGo {
                wait { recorder.lines.last == "state disconnected(nil)" }
                XCTAssertLessThan(Date().timeIntervalSince(began), 10)
                XCTAssertEqual(sink.recorded.last, .detach)
            }
            XCTAssertEqual(queue.asked.count, 1, "lets go: \(letsGo)")
        }
    }

    /// The connection fails, and the owner closes before it has heard of that:
    /// what it asked for is no error (`RemoteConnectionState`), and the policy
    /// is not asked.
    func testAFailureThatMeetsTheOwnersEndIsNoError() {
        let host = ScriptedStream([.send(ServerBytes.handshake(width: 4, height: 4)), .held, .end(.failed("gone"))])
        let policy = OneRetry()
        let (backend, recorder, queue, _) = plainBackend([host], waits: [], policy: policy)
        backend.connect()
        wait { recorder.lines.contains("state connected") && host.hasOutstandingReceive }
        host.release()
        // The main queue does not run meanwhile, so the news waits there.
        let deadline = Date().addingTimeInterval(10)
        while host.cancelCalls == 0, Date() < deadline { usleep(1_000) }
        usleep(50_000)
        backend.disconnect()
        wait { recorder.lines.last?.hasPrefix("state disconnected") == true }
        XCTAssertEqual(recorder.lines.last, "state disconnected(nil)")
        XCTAssertEqual(policy.failures, [])
        XCTAssertEqual(queue.asked.count, 1)
    }

    func testThePolicysEndIsTheOwnersError() {
        let policy = OneRetry()
        let first = ScriptedStream([.send([1]), .quiet])
        let second = ScriptedStream([.send([1]), .end(.closedByPeer)])
        let (backend, delegate, _) = backend(streams: [first, second], policy: policy, allowed: [.updateStatistics])
        backend.connect()
        wait { delegate.end != nil }
        XCTAssertEqual(delegate.states.first, .connecting)
        XCTAssertEqual(delegate.states.filter { $0 == .connecting }.count, 1, "no state between attempts")
        XCTAssertEqual(delegate.end, .some(RemoteBackendError(.connection, message: "No more attempts.",
                                                                offersUnencryptedRetry: true)))
        XCTAssertEqual(policy.failures.count, 2)
        XCTAssertEqual(backend.capabilities, [.updateStatistics])
    }
}
