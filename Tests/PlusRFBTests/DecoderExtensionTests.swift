import Foundation
import RemoteCore
import XCTest
@testable import PlusRFB

/// A dialect's units on the decoding queue: the session driver sends them
/// there, the dialect's extension turns them into a pointer shape, a place
/// and clipboard text, and the owner hears of each. And the inbox that
/// carries both kinds of item in one order.
@MainActor
final class DecoderExtensionTests: XCTestCase {
    /// Finishes at once, with a 4 by 4 desktop and records of a 2-byte
    /// length.
    private final class SeamOpening: ConnectionOpening {
        func consume(_ piece: Data) -> Result<[OpeningAction], RFBFailure> {
            let serverInit = ServerInit(width: 4, height: 4, pixelFormat: .bits32, name: "test",
                                        announcedMajor: 3, announcedMinor: 8, agreedMinor: 8)
            return .success([.finished(OpeningResult(serverInit: serverInit, records: SeamRecords()), used: 1)])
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

    private final class SeamRecords: RecordLayer {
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

    /// RFB's session, and every unit to the decoding queue.
    private final class DecodingSession: SessionDriver {
        let plain = PlainSession()
        func begin(_ context: SessionContext) -> [SessionEffect] { plain.begin(context) }
        func framed(_ item: SessionItem, _ context: SessionContext) -> [SessionEffect] {
            guard case .dialect(.extensionUnit(let unit)) = item else { return plain.framed(item, context) }
            return [.decode(unit)]
        }
        func pictureBegan(_ context: SessionContext) -> [SessionEffect] { [] }
        func timerFired(_ timer: Int, _ context: SessionContext) -> [SessionEffect] { [] }
    }

    /// Message 0x50: its byte 4 says what the unit is: 1 a place at bytes 5
    /// and 6, 2 the text "hi", 3 the empty pointer shape, 4 a failure.
    private final class TestExtension: DecoderExtension {
        func decode(_ unit: ExtensionUnit) -> Result<[ExtensionOutput], RFBFailure> {
            let bytes = unit.bytes.withBytes { Array($0) }
            guard unit.kind == .message(0x50), bytes.count == 7 else { return .failure(.internalError) }
            switch bytes[4] {
            case 1: return .success([.pointer(x: Int(bytes[5]), y: Int(bytes[6])),
                                     .note(RemoteDiagnostic(code: "test.place", detail: "1"))])
            case 2: return .success([.clipboard("hi")])
            case 3: return .success([.cursor(.empty)])
            default: return .failure(.protocolError("the test extension refused a unit"))
            }
        }
    }

    private func wait(seconds: Double = 10, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
        }
    }

    private func run(_ kinds: [UInt8]) -> (RecordingDelegate, PlusRFBBackend) {
        var dialect = FramerDialect()
        dialect.recordBoundaries = true
        dialect.messages = [0x50: .lengthInHead(head: 4, at: 2, width: 2, maximum: 3, kept: 3)]
        dialect.makeDecoderExtension = { TestExtension() }
        let records = kinds.flatMap { kind -> [UInt8] in [0, 7, 0x50, 0, 0, 3, kind, 2, 3] }
        let stream = ScriptedStream([.send([0] + records), .quiet])
        let delegate = RecordingDelegate()
        let backend = PlusRFBBackend(configuration: PlusRFBConfiguration(host: "example.invalid", port: 5999),
                                     options: .standard, factory: { stream }, opening: { _ in SeamOpening() },
                                     dialect: dialect, session: { DecodingSession() })
        backend.delegate = delegate
        backend.connect()
        return (delegate, backend)
    }

    func testTheExtensionsOutputReachesTheOwner() {
        let (delegate, backend) = run([3, 1, 2])
        wait { delegate.events.contains(.clipboard("hi")) || delegate.end != nil }
        let wanted: [RecordingDelegate.Event] = [.noCursor, .pointer(x: 2, y: 3), .clipboard("hi")]
        XCTAssertEqual(delegate.events.filter { wanted.contains($0) }, wanted)
        backend.disconnect()
        wait { delegate.end != nil }
    }

    func testAFailureOfTheExtensionEndsTheConnection() {
        let (delegate, backend) = run([4])
        wait { delegate.end != nil }
        let message = delegate.end??.message ?? ""
        XCTAssertTrue(message.contains("the test extension refused a unit"), message)
        withExtendedLifetime(backend) {}
    }

    func testTheInboxKeepsBothKindsInOneOrder() {
        let inbox = Inbox()
        _ = inbox.push(.updateBegin)
        _ = inbox.push(lane: .dialect(.fullRequestOwed))
        _ = inbox.push(.rectEnd)
        var kinds: [String] = []
        while let item = inbox.popLane() {
            switch item {
            case .framed(.updateBegin): kinds.append("begin")
            case .framed(.rectEnd): kinds.append("end")
            case .dialect(.fullRequestOwed): kinds.append("dialect")
            default: kinds.append("other")
            }
        }
        XCTAssertEqual(kinds, ["begin", "dialect", "end"])
        // A reader of framed items alone passes a dialect's item over.
        _ = inbox.push(lane: .dialect(.fullRequestOwed))
        _ = inbox.push(.rectEnd)
        guard case .rectEnd? = inbox.pop() else { return XCTFail("the framed item after the dialect's") }
        XCTAssertNil(inbox.pop())
    }
}
