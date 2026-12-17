import Foundation
import RemoteCore
import XCTest
@testable import PlusRFB

/// The link with a record layer of the tests' own: a record is a 2-byte
/// big-endian length and that many bytes of content.
@MainActor
final class RecordLayerTests: XCTestCase {
    private final class LengthRecords: RecordLayer {
        private var buffer: [UInt8] = []

        func append(_ bytes: ChunkSlice) {
            buffer += bytes.bytes
        }

        func nextRecord(ledger: ChunkLedger) -> Result<Chunk?, RFBFailure> {
            guard buffer.count >= 2 else { return .success(nil) }
            let length = Int(buffer[0]) << 8 | Int(buffer[1])
            guard length > 0 else { return .failure(.protocolError("an empty test record")) }
            guard buffer.count >= 2 + length else { return .success(nil) }
            let content = Data(buffer[2..<2 + length])
            buffer.removeFirst(2 + length)
            return .success(Chunk(content, ledger: ledger))
        }

        func seal(_ message: [UInt8]) -> [UInt8]? {
            guard !message.isEmpty, message.count <= 0xffff else { return nil }
            return [UInt8(message.count >> 8), UInt8(message.count & 0xff)] + message
        }

        var bufferedBytes: Int { buffer.count }
    }

    /// Sends "HI" in the clear, then reads "OPEN" and finishes with a 4 by 4
    /// desktop and the record layer.
    private final class RecordOpening: ConnectionOpening {
        private var held: [UInt8] = []
        private var isOver = false

        func consume(_ piece: Data) -> Result<[OpeningAction], RFBFailure> {
            guard !isOver else { return .failure(.internalError) }
            let before = held.count
            held += piece
            guard held.count >= 4 else { return .success([]) }
            guard Array(held.prefix(4)) == Array("OPEN".utf8) else { return .failure(.protocolError("not OPEN")) }
            isOver = true
            let serverInit = ServerInit(width: 4, height: 4, pixelFormat: .bits32, name: "test",
                                        announcedMajor: 3, announcedMinor: 8, agreedMinor: 8)
            let result = OpeningResult(serverInit: serverInit, records: LengthRecords())
            return .success([.send(Array("HI".utf8)), .finished(result, used: 4 - before)])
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

    private static func record(_ content: [UInt8]) -> [UInt8] {
        [UInt8(content.count >> 8), UInt8(content.count & 0xff)] + content
    }

    /// The contents of the records in `bytes`, which must be whole.
    private static func contents(_ bytes: [UInt8]) -> [[UInt8]]? {
        var result: [[UInt8]] = []
        var at = 0
        while at < bytes.count {
            guard at + 2 <= bytes.count else { return nil }
            let length = Int(bytes[at]) << 8 | Int(bytes[at + 1])
            guard at + 2 + length <= bytes.count else { return nil }
            result.append(Array(bytes[at + 2..<at + 2 + length]))
            at += 2 + length
        }
        return result
    }

    private func wait(seconds: Double = 10, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
        }
    }

    private func run(_ steps: [ScriptedStream.Step], chunking: StreamChunking = .whole)
        -> (ScriptedStream, RecordingDelegate, RecordingSink, PlusRFBBackend) {
        let stream = ScriptedStream(steps, chunking: chunking)
        let delegate = RecordingDelegate()
        let sink = RecordingSink()
        let configuration = PlusRFBConfiguration(host: "example.invalid", port: 5999, quality: .sharp)
        let backend = PlusRFBBackend(configuration: configuration, options: .standard, factory: { stream },
                                     opening: { _ in RecordOpening() })
        backend.delegate = delegate
        backend.frameSink = sink
        backend.connect()
        return (stream, delegate, sink, backend)
    }

    func testEveryMessageIsSealedAndEveryRecordIsFramed() {
        let update = ServerBytes.wholeUpdate(1, width: 4, height: 4)
        let cut = update.count / 3
        // The first record begins in the piece the opening ends in, and the
        // update spans three records.
        let host = Array("OPEN".utf8) + Self.record(Array(update[..<cut]))
            + Self.record(Array(update[cut..<2 * cut])) + Self.record(Array(update[(2 * cut)...]))
        for chunking in [StreamChunking.whole, .byteByByte, .seeded(7)] {
            let (stream, delegate, sink, backend) = run([.send(host), .quiet], chunking: chunking)
            wait { sink.endCount >= 1 || delegate.end != nil }
            XCTAssertEqual(sink.endCount, 1, "\(chunking)")
            XCTAssertEqual(sink.picturesAtEnd.first, Array(repeating: ServerBytes.colour(ofUpdate: 1), count: 16))
            // The opening's bytes in the clear, then one record for each
            // message: SetPixelFormat, SetEncodings, the first request.
            let written = stream.written
            XCTAssertEqual(Array(written.prefix(2)), Array("HI".utf8))
            let messages = Self.contents(Array(written.dropFirst(2)))
            XCTAssertEqual(messages?.prefix(3).map { $0.first }, [0, 2, 3], "\(chunking)")
            XCTAssertEqual(messages?.first?.count, 20)
            XCTAssertEqual(messages?.dropFirst(2).first?.count, 10)
            backend.disconnect()
            wait { delegate.end != nil }
        }
    }

    func testAHostThatClosesInsideARecordBrokeTheConnection() {
        // A whole Bell, then half of a record.
        let host = Array("OPEN".utf8) + Self.record([2]) + [0, 4, 2]
        let (_, delegate, _, backend) = run([.send(host), .end(.closedByPeer)])
        wait { delegate.end != nil }
        let expected = RFBFailure.closedMidMessage.backendError(host: "example.invalid", port: 5999)
        XCTAssertEqual(delegate.end, .some(expected))
        withExtendedLifetime(backend) {}
    }

    func testAHostThatClosesBetweenRecordsEndedTheSession() {
        let host = Array("OPEN".utf8) + Self.record([2])
        let (_, delegate, _, backend) = run([.send(host), .end(.closedByPeer)])
        wait { delegate.end != nil }
        XCTAssertEqual(delegate.end, .some(nil))
        withExtendedLifetime(backend) {}
    }

    func testABadRecordEndsTheConnection() {
        let host = Array("OPEN".utf8) + [0, 0]
        let (_, delegate, _, backend) = run([.send(host), .quiet])
        wait { delegate.end != nil }
        XCTAssertTrue(delegate.end??.message.contains("an empty test record") == true, "\(String(describing: delegate.end))")
        withExtendedLifetime(backend) {}
    }
}
