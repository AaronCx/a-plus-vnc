import Foundation
import RemoteCore
import Synchronization
import XCTest
@testable import PlusRFB

/// The link with a session driver of the tests' own, in a session whose
/// host sends updates by itself; and the flow controller's host-driven
/// mode. PlusRFB's own driver, `PlainSession`, is covered by every session
/// test of the suite.
@MainActor
final class SessionDriverTests: XCTestCase {
    /// Finishes at once with a 4 by 4 desktop, the records of a 2-byte
    /// length when asked for, and nothing listed.
    private final class QuickOpening: ConnectionOpening {
        let withRecords: Bool
        init(withRecords: Bool) { self.withRecords = withRecords }

        func consume(_ piece: Data) -> Result<[OpeningAction], RFBFailure> {
            let serverInit = ServerInit(width: 4, height: 4, pixelFormat: .bits32, name: "test",
                                        announcedMajor: 3, announcedMinor: 8, agreedMinor: 8)
            let records: (any RecordLayer)? = withRecords ? LengthRecords() : nil
            let result = OpeningResult(serverInit: serverInit, records: records,
                                       listedEncodings: [RFBNumbers.Encoding.raw, RFBNumbers.PseudoEncoding.desktopSize])
            return .success([.finished(result, used: 1)])
        }

        func credentialArrived(_ credential: CredentialBytes?) -> Result<[OpeningAction], RFBFailure> {
            credential?.wipe()
            return .failure(.internalError)
        }

        func computed(_ result: any OpeningComputationResult) -> Result<[OpeningAction], RFBFailure> {
            .failure(.internalError)
        }

        func streamEnded() -> RFBFailure { .closedDuringHandshake(.serverInit) }
        func timeIsUp() -> RFBFailure { .handshakeTimeout(.serverInit) }
        var awaiting: RFBFailure.Step { .serverInit }
        var waitLimit: UInt64? { nil }
        func cancel() {}
    }

    private final class LengthRecords: RecordLayer {
        private var buffer: [UInt8] = []
        func append(_ bytes: ChunkSlice) { buffer += bytes.bytes }
        func nextRecord(ledger: ChunkLedger) -> Result<Chunk?, RFBFailure> {
            guard buffer.count >= 2 else { return .success(nil) }
            let length = Int(buffer[0]) << 8 | Int(buffer[1])
            guard buffer.count >= 2 + length else { return .success(nil) }
            let content = Data(buffer[2..<2 + length])
            buffer.removeFirst(2 + length)
            return .success(Chunk(content, ledger: ledger))
        }
        func seal(_ message: [UInt8]) -> [UInt8]? { [UInt8(message.count >> 8), UInt8(message.count & 0xff)] + message }
        var bufferedBytes: Int { buffer.count }
    }

    /// What the driver saw, read by the test on the main actor.
    private final class Log: Sendable {
        let lines = Mutex<[String]>([])
        func add(_ line: String) { lines.withLock { $0.append(line) } }
        var all: [String] { lines.withLock { $0 } }
    }

    /// Starts with a message of its own, has the host drive the updates,
    /// arms a timer that sends another, and notes every picture.
    private final class HostDrivenSession: SessionDriver {
        let log: Log
        init(log: Log) { self.log = log }

        func begin(_ context: SessionContext) -> [SessionEffect] {
            log.add("begin \(context.framebufferSize.width)x\(context.framebufferSize.height) \(context.encodings)")
            return [.send([0xaa]), .flow(.hostDrivesUpdates(canStop: false)),
                    .post(.framebufferSize(context.framebufferSize)),
                    .post(.established([.updateStatistics], isAppleHost: false)),
                    .timer(1, afterNanoseconds: 10_000_000), .timer(2, afterNanoseconds: 10_000_000),
                    .cancelTimer(2), .connected]
        }

        func framed(_ item: SessionItem, _ context: SessionContext) -> [SessionEffect] {
            switch item {
            case .framed(.resize(let size, let cause)):
                log.add("resize \(size.width)x\(size.height) \(cause)")
            case .framed:
                log.add("framed")
            case .dialect(.extensionUnit(let unit)):
                log.add("unit \(unit.kind) \(unit.bytes.count)")
            case .dialect(.recordNote(.skipped(let type, let size))):
                log.add("skipped \(type) \(size)")
            case .dialect(.recordNote(.misaligned(let type, let left))):
                log.add("misaligned \(type) \(left)")
            case .dialect:
                log.add("dialect")
            }
            return []
        }

        func pictureBegan(_ context: SessionContext) -> [SessionEffect] {
            log.add("picture")
            return [.note(RemoteDiagnostic(code: "test.picture", detail: "began"))]
        }

        func timerFired(_ timer: Int, _ context: SessionContext) -> [SessionEffect] {
            log.add("timer \(timer)")
            return [.send([0xbb])]
        }
    }

    /// Arms its timers again and again, one of them with every picture.
    private final class RearmingSession: SessionDriver {
        static let long: UInt64 = 600_000_000_000
        let log: Log
        private var armed: UInt64 = 0
        init(log: Log) { self.log = log }

        func begin(_ context: SessionContext) -> [SessionEffect] {
            armed = DispatchTime.now().uptimeNanoseconds
            return [.flow(.hostDrivesUpdates(canStop: false)), .connected,
                    .timer(1, afterNanoseconds: 10_000_000), .timer(1, afterNanoseconds: Self.long),
                    .timer(2, afterNanoseconds: Self.long), .timer(2, afterNanoseconds: 10_000_000),
                    .timer(3, afterNanoseconds: 10_000_000), .cancelTimer(3), .timer(3, afterNanoseconds: 60_000_000)]
        }

        func framed(_ item: SessionItem, _ context: SessionContext) -> [SessionEffect] { [] }

        func pictureBegan(_ context: SessionContext) -> [SessionEffect] {
            log.add("picture")
            return [.timer(4, afterNanoseconds: Self.long)]
        }

        func timerFired(_ timer: Int, _ context: SessionContext) -> [SessionEffect] {
            let isEarly = timer == 3 && DispatchTime.now().uptimeNanoseconds < armed + 60_000_000
            log.add(isEarly ? "timer \(timer) too early" : "timer \(timer)")
            return []
        }
    }

    private final class NoteSink: RemoteStatsSink {
        let notes = Mutex<[RemoteDiagnostic]>([])
        func backendDidFinishUpdate(_ stats: RemoteUpdateStats) {}
        func backendDidNote(_ diagnostic: RemoteDiagnostic) { notes.withLock { $0.append(diagnostic) } }
    }

    private func wait(seconds: Double = 10, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
        }
    }

    private static func update(_ rects: [UInt8], count: Int) -> [UInt8] {
        [0, 0, 0, UInt8(count)] + rects
    }

    func testTheDriverStartsTheSessionAndTheHostDrivesTheUpdates() {
        let log = Log()
        let raw = rectHeader(0, 0, 1, 1, RFBNumbers.Encoding.raw) + [1, 2, 3, 4]
        let resize = rectHeader(0, 0, 6, 5, RFBNumbers.PseudoEncoding.desktopSize)
        let host = [0] + Self.update(raw + raw, count: 2) + Self.update(resize, count: 1) + Self.update(raw, count: 1)
        let stream = ScriptedStream([.send(host), .quiet])
        let delegate = RecordingDelegate()
        let sink = RecordingSink()
        let stats = NoteSink()
        // A silence of 5 ms asks an ordinary host again (rfb.md 13.4).
        var options = RFBOptions.standard
        options.limits.silenceMilliseconds = 5
        let backend = PlusRFBBackend(configuration: PlusRFBConfiguration(host: "example.invalid", port: 5999),
                                     options: options, factory: { stream },
                                     opening: { _ in QuickOpening(withRecords: false) },
                                     session: { HostDrivenSession(log: log) })
        backend.delegate = delegate
        backend.frameSink = sink
        backend.statsSink = stats
        backend.connect()
        wait { log.all.filter { $0 == "picture" }.count >= 2 && log.all.contains("timer 1") }
        XCTAssertTrue(delegate.states.contains(.connected))
        XCTAssertGreaterThanOrEqual(sink.endCount, 2)
        XCTAssertEqual(log.all.first, "begin 4x4 [0, -223]")
        XCTAssertEqual(log.all.filter { $0 == "picture" }.count, 2, "once an update with pixels")
        XCTAssertTrue(log.all.contains("resize 6x5 desktopSize"))
        XCTAssertFalse(log.all.contains("timer 2"), "a timer called off never fires")
        XCTAssertEqual(stats.notes.withLock { $0.count }, 2)
        // The driver's two messages and nothing else: no request, since the
        // host drives the updates.
        wait(seconds: 0.1) { false }
        XCTAssertEqual(stream.written, [0xaa, 0xbb])
        backend.disconnect()
        wait { delegate.end != nil }
    }

    /// A host can have the driver arm the same timer with every message it
    /// sends: that takes one wake-up and not one each time. The timer still comes
    /// when it was asked for last, neither sooner nor later.
    func testATimerThatIsArmedAgainAndAgain() {
        let log = Log()
        let raw = rectHeader(0, 0, 1, 1, RFBNumbers.Encoding.raw) + [1, 2, 3, 4]
        let updates = [[UInt8]](repeating: Self.update(raw, count: 1), count: 500)
        let host: [UInt8] = [0] + updates.joined()
        let stream = ScriptedStream([.send(host), .quiet])
        let delegate = RecordingDelegate()
        let backend = PlusRFBBackend(configuration: PlusRFBConfiguration(host: "example.invalid", port: 5999),
                                     options: .standard, factory: { stream },
                                     opening: { _ in QuickOpening(withRecords: false) },
                                     session: { RearmingSession(log: log) })
        backend.delegate = delegate
        backend.connect()
        wait { log.all.filter { $0 == "picture" }.count == 500 && log.all.filter { $0.hasPrefix("timer") }.count == 2 }
        XCTAssertEqual(log.all.filter { $0.hasPrefix("timer") }.sorted(), ["timer 2", "timer 3"])
        let armed = backend.link.map { link in
            link.queue.sync { link.assumeIsolated { $0.sessionWakeUps.map { $0.timer } } }
        }
        // The one for timer 2 is the long one, which nobody waits for any more.
        XCTAssertEqual(armed?.sorted(), [1, 2, 4])
        backend.disconnect()
        wait { delegate.end != nil }
    }

    func testInRecordsTheDialectsItemsReachTheDriver() {
        let log = Log()
        var dialect = FramerDialect()
        dialect.recordBoundaries = true
        dialect.messages = [0x50: .lengthInHead(head: 4, at: 2, width: 2, maximum: 100, kept: 4)]
        dialect.unknownMessageRecordMaximum = 16
        dialect.skippedMessageMaximum = 4
        func record(_ content: [UInt8]) -> [UInt8] { [0, UInt8(content.count)] + content }
        let host = [0] + record([0x50, 0, 0, 2, 7, 7]) + record([0x99, 1]) + record([2, 0])
        let stream = ScriptedStream([.send(host), .quiet])
        let delegate = RecordingDelegate()
        let backend = PlusRFBBackend(configuration: PlusRFBConfiguration(host: "example.invalid", port: 5999),
                                     options: .standard, factory: { stream },
                                     opening: { _ in QuickOpening(withRecords: true) }, dialect: dialect,
                                     session: { HostDrivenSession(log: log) })
        backend.delegate = delegate
        backend.connect()
        // The driver's timer of 10 ms may fire at any time meanwhile.
        let items = { log.all.filter { !$0.hasPrefix("timer") } }
        wait { items().count >= 4 }
        XCTAssertEqual(Array(items().dropFirst()), ["unit message(80) 6", "skipped 153 2", "misaligned 2 1"])
        // The driver's message, sealed in a record of its own.
        XCTAssertEqual(Array(stream.written.prefix(3)), [0, 1, 0xaa])
        backend.disconnect()
        wait { delegate.end != nil }
    }

    func testAHostThatDrivesTheUpdatesIsNeverAskedAndNeverLeft() {
        var flow = FlowController()
        XCTAssertEqual(flow.started(area: 100, now: 0), [.request(incremental: false)])
        XCTAssertNotNil(flow.picture)
        flow.hostDrivesUpdates(canStop: false)
        XCTAssertNil(flow.picture, "the picture a request for everything awaited is forgotten")
        XCTAssertEqual(flow.mode, .continuous)
        var actions: [FlowController.Action] = []
        for step in 0..<50 {
            let now = UInt64(step) * 1_000_000_000
            actions += flow.updateHeaderArrived(now: now)
            actions += flow.rectangleArrived(area: 10, now: now)
            actions += flow.updateEnded(now: now)
            actions += flow.readerPaused(now: now)
        }
        actions += flow.resized(extended: false, area: 400, now: 0)
        XCTAssertEqual(actions, [])
        XCTAssertEqual(flow.mode, .continuous)
    }

    func testAHostThatCanBeStoppedIsLeftWhenItRunsAhead() {
        var flow = FlowController()
        _ = flow.started(area: 100, now: 0)
        flow.hostDrivesUpdates(canStop: true)
        var actions: [FlowController.Action] = []
        // 16 updates received and not yet on screen (rfb.md 19, row 26).
        for _ in 0..<RFBLimits.standard.continuousUpdatesAhead { actions += flow.updateHeaderArrived(now: 0) }
        XCTAssertEqual(actions.first, .disableContinuous)
        XCTAssertEqual(flow.mode, .requests)
    }
}
