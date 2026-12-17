import Foundation
import RemoteCore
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

    func testThePolicysEndIsTheOwnersError() {
        let policy = OneRetry()
        let first = ScriptedStream([.send([1]), .quiet])
        let second = ScriptedStream([.end(.closedByPeer)])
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
