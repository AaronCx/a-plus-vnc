import Foundation
import RemoteCore
import Synchronization
import XCTest
@testable import PlusRFB

/// The link with an opening of the tests' own: pieces sent alone, an event,
/// a computation, a step limit. PlusRFB's own opening, `PlainOpening`, is
/// covered by every handshake test of the suite.
@MainActor
final class ConnectionOpeningTests: XCTestCase {
    /// A computation that doubles a number, or never ends until it is told
    /// to stop.
    private struct Doubling: OpeningComputation {
        let value: Int
        var waitsForStop = false
        /// Seconds it works first, whatever the stop flag says, as a
        /// stretching of a password does.
        var deafSeconds: Double = 0

        func run(shouldStop: @escaping @Sendable () -> Bool) -> Result<(any OpeningComputationResult)?, RFBFailure> {
            if deafSeconds > 0 { Thread.sleep(forTimeInterval: deafSeconds) }
            if waitsForStop {
                while !shouldStop() { Thread.sleep(forTimeInterval: 0.001) }
                return .success(nil)
            }
            return .success(Doubled(value: value * 2))
        }
    }

    private struct Doubled: OpeningComputationResult {
        let value: Int
    }

    /// Reads "OPEN": sends one byte, two bytes alone and one byte, posts a
    /// size and asks for a password. With the password, doubles 7 and sends
    /// the result. Then reads "INIT" and finishes with a 4 by 4 desktop.
    private final class TestOpening: ConnectionOpening {
        private var held: [UInt8] = []
        private var stage = 0
        let limit: UInt64?
        let computesForever: Bool
        let deafSeconds: Double
        let cancels: Cancels?

        init(limit: UInt64? = nil, computesForever: Bool = false, deafSeconds: Double = 0, cancels: Cancels? = nil) {
            self.limit = limit
            self.computesForever = computesForever
            self.deafSeconds = deafSeconds
            self.cancels = cancels
        }

        func consume(_ piece: Data) -> Result<[OpeningAction], RFBFailure> {
            held += piece
            guard held.count >= 4 else { return .success([]) }
            let used = 4 - (held.count - piece.count)
            let word = String(decoding: held.prefix(4), as: UTF8.self)
            held.removeFirst(4)
            switch (stage, word) {
            case (0, "OPEN"):
                stage = 1
                return .success([.send([1]), .sendAlone([2, 2]), .send([3]),
                                 .event(.framebufferSize(RemotePixelSize(width: 9, height: 9))),
                                 .askCredential(.password, used: used)])
            case (2, "INIT"):
                stage = 3
                let serverInit = ServerInit(width: 4, height: 4, pixelFormat: .bits32, name: "test",
                                            announcedMajor: 3, announcedMinor: 8, agreedMinor: 8)
                return .success([.finished(OpeningResult(serverInit: serverInit), used: used)])
            default:
                return .failure(.protocolError("the test opening read \(word) at stage \(stage)"))
            }
        }

        func credentialArrived(_ credential: CredentialBytes?) -> Result<[OpeningAction], RFBFailure> {
            credential?.wipe()
            guard stage == 1, credential != nil else { return .failure(.credentialMissing(.password)) }
            return .success([.compute(Doubling(value: 7, waitsForStop: computesForever, deafSeconds: deafSeconds), used: 0)])
        }

        func computed(_ result: any OpeningComputationResult) -> Result<[OpeningAction], RFBFailure> {
            guard let doubled = result as? Doubled else { return .failure(.internalError) }
            stage = 2
            return .success([.send([UInt8(doubled.value)])])
        }

        func streamEnded() -> RFBFailure { .closedDuringHandshake(awaiting) }
        func timeIsUp() -> RFBFailure { .protocolError("the test step waited too long") }
        var awaiting: RFBFailure.Step { stage < 2 ? .credential : .serverInit }
        var waitLimit: UInt64? { limit }
        func cancel() { cancels?.count.withLock { $0 += 1 } }
    }

    /// How often the link cancelled an opening.
    private final class Cancels: Sendable {
        let count = Mutex(0)
    }

    private func run(_ steps: [ScriptedStream.Step], answer: RecordingDelegate.Answer = .give(.password("pw")),
                     opening: @escaping RFBLink.OpeningFactory)
        -> (ScriptedStream, RecordingDelegate, PlusRFBBackend) {
        let stream = ScriptedStream(steps)
        let delegate = RecordingDelegate(answer: answer)
        let backend = PlusRFBBackend(configuration: PlusRFBConfiguration(host: "example.invalid", port: 5999),
                                     options: .standard, factory: { stream }, opening: opening)
        backend.delegate = delegate
        backend.connect()
        return (stream, delegate, backend)
    }

    private func wait(seconds: Double = 10, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
        }
    }

    func testTheLinkCarriesOutWhatTheOpeningAsks() {
        let (stream, delegate, backend) = run(
            [.send(Array("OPEN".utf8)), .expect([1, 2, 2, 3, 14]), .send(Array("INIT".utf8)), .quiet],
            opening: { _ in TestOpening() })
        wait { delegate.states.contains(.connected) || delegate.end != nil }
        XCTAssertTrue(delegate.states.contains(.connected), "\(delegate.events)")
        // The session's start is written just behind that state.
        wait { stream.writes.joined().count > 5 || delegate.end != nil }
        // The piece sent alone is a write of its own; the computed byte
        // comes after the answer; the session's start follows.
        // The last two may go in one write, when the first still waits.
        XCTAssertEqual(Array(stream.writes.prefix(2)), [[1], [2, 2]])
        let rest = Array(stream.writes.dropFirst(2).joined())
        XCTAssertEqual(Array(rest.prefix(2)), [3, 14])
        XCTAssertGreaterThan(rest.count, 2)
        // The event reached the owner before the connection was up.
        let sizeAt = delegate.events.firstIndex { if case .size(9, 9) = $0 { return true } else { return false } }
        let upAt = delegate.events.firstIndex { $0 == .state(.connected) }
        XCTAssertNotNil(sizeAt)
        if let sizeAt, let upAt { XCTAssertLessThan(sizeAt, upAt) }
        backend.disconnect()
    }

    func testAStepThatWaitsTooLongEndsTheConnection() {
        let (_, delegate, backend) = run(
            [.send(Array("OPEN".utf8)), .expect([1, 2, 2, 3, 14]), .quiet],
            opening: { _ in TestOpening(limit: 100_000_000) })
        wait { delegate.end != nil }
        let message = delegate.end??.message ?? ""
        XCTAssertTrue(message.contains("the test step waited too long"), message)
        withExtendedLifetime(backend) {}
    }

    func testNoStepLimitRunsWhileTheOwnerIsAsked() {
        let (_, delegate, backend) = run(
            [.send(Array("OPEN".utf8)), .quiet], answer: .later,
            opening: { _ in TestOpening(limit: 50_000_000) })
        wait { delegate.openRequest != nil }
        XCTAssertNotNil(delegate.openRequest)
        wait(seconds: 0.3) { delegate.end != nil }
        XCTAssertTrue(delegate.end == nil, "the limit counts the time of the host, not of the owner")
        backend.disconnect()
        wait { delegate.end != nil }
        XCTAssertEqual(delegate.end, .some(nil))
    }

    func testTheOwnersCloseCancelsTheOpeningAtOnce() {
        let cancels = Cancels()
        let (_, delegate, backend) = run(
            [.send(Array("OPEN".utf8)), .quiet], answer: .later,
            opening: { _ in TestOpening(cancels: cancels) })
        wait { delegate.openRequest != nil }
        XCTAssertEqual(cancels.count.withLock { $0 }, 0)
        backend.disconnect()
        wait { delegate.end != nil }
        XCTAssertEqual(delegate.end, .some(nil))
        // While the backend, and with it the link, is still held.
        XCTAssertEqual(cancels.count.withLock { $0 }, 1)
        withExtendedLifetime(backend) {}
    }

    func testAComputationStopsWhenTheOwnerCloses() {
        let (_, delegate, backend) = run(
            [.send(Array("OPEN".utf8)), .quiet],
            opening: { _ in TestOpening(computesForever: true) })
        // The answer is given at once and the computation begins on the
        // link's queue.
        wait(seconds: 0.3) { delegate.end != nil }
        backend.disconnect()
        wait { delegate.end != nil }
        XCTAssertEqual(delegate.end, .some(nil))
    }

    func testAComputationThatCannotBeStoppedDoesNotHoldUpTheEnd() {
        let (stream, delegate, backend) = run(
            [.send(Array("OPEN".utf8)), .expect([1, 2, 2, 3]), .quiet],
            opening: { _ in TestOpening(deafSeconds: 2) })
        // The answer is given at once, and the computation begins on the
        // login queue and works for 2 seconds without looking at the flag.
        wait(seconds: 0.3) { delegate.end != nil }
        XCTAssertTrue(delegate.end == nil, "it ended before the close")
        let writtenBefore = stream.writes.count
        let closedAt = Date()
        backend.disconnect()
        wait(seconds: 1) { delegate.end != nil }
        XCTAssertEqual(delegate.end, .some(nil))
        XCTAssertLessThan(Date().timeIntervalSince(closedAt), 1, "the end waited for the computation")
        // The result comes after the end and is dropped: nothing is written.
        wait(seconds: 2.5) { false }
        XCTAssertEqual(stream.writes.count, writtenBefore)
        XCTAssertFalse(stream.writes.contains([14]))
    }
}
