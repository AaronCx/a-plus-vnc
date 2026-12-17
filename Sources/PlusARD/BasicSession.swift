import Foundation
import PlusRFB
import RemoteCore

/// The basic encrypted session (docs/protocol/ard.md 29.3 step 1; design
/// 3.8): the list 6, 1 and 0 sent in the clear in step 8, our pixel format,
/// one request for everything, and then the flow controller's requests, as
/// in plain RFB. No display choice, no host scale, no clipboard watch, no
/// automatic updates. It is the session of stage A1 and the way back of
/// Standard mode.
final class BasicSession: SessionDriver {
    /// The one timer: the first picture (32, row 81).
    private static let firstPicture = 1
    private let limits: ARDLimits
    private var isConnected = false

    init(limits: ARDLimits) {
        self.limits = limits
    }

    /// What the framer reads in its records (ard.md 10.3): the status
    /// notice by its length, the zlib picture, and the key change, which
    /// may not come twice (8.2). Unknown messages are skipped with their
    /// record within rows 39's bounds.
    static func dialect(_ limits: ARDLimits) -> FramerDialect {
        var dialect = FramerDialect()
        dialect.recordBoundaries = true
        dialect.messages = [
            ARDNumbers.Message.statusNotice: .lengthInHead(head: 4, at: 2, width: 2,
                                                           maximum: limits.noticeLengthMaximum, kept: 4),
        ]
        dialect.rectangles = [
            ARDNumbers.Encoding.zlibPicture: .zlibPicture,
            ARDNumbers.Encoding.keyChange: .fixed(ARDNumbers.KeyChange.dataBytes,
                                                  delivery: .unit(maximum: ARDNumbers.KeyChange.dataBytes,
                                                                  setsFramebufferSize: false)),
        ]
        dialect.unknownMessageRecordMaximum = limits.unknownMessageRecordBytes
        dialect.skippedMessageMaximum = limits.skippedMessages
        return dialect
    }

    func begin(_ context: SessionContext) -> [SessionEffect] {
        [
            .send(ClientMessage.setPixelFormat(context.format)), .flow(.started),
            .post(.framebufferSize(context.framebufferSize)),
            .post(.established([.updateStatistics], isAppleHost: true)),
            .timer(Self.firstPicture, afterNanoseconds: limits.firstPictureWait),
        ]
    }

    func framed(_ item: SessionItem, _ context: SessionContext) -> [SessionEffect] {
        switch item {
        case .framed(.resize(_, .desktopSize)):
            return [.flow(.fullRequestNext)]
        case .framed:
            return []
        case .dialect(.extensionUnit(let unit)):
            guard case .rectangle(let header) = unit.kind, header.encoding == ARDNumbers.Encoding.keyChange else {
                return []
            }
            // A second key change is not followed (8.2, row 21): the
            // connection ends, and nothing is sent to the Mac.
            let number = unit.bytes.withBytes { raw in
                raw.count >= 4 ? UInt32(raw[0]) << 24 | UInt32(raw[1]) << 16 | UInt32(raw[2]) << 8 | UInt32(raw[3]) : 0
            }
            return [
                .note(RemoteDiagnostic(code: "keychange.second", detail: "number \(number)")),
                .fail(ARDFailure(.secondKeyChange(number: number), .hostProved).rfb),
            ]
        case .dialect(.fullRequestOwed):
            return [.flow(.fullRequestNext)]
        case .dialect(.recordNote(let note)):
            return [.note(Self.diagnostic(note))]
        case .dialect(.extensionSkipped(let kind, let bytes)):
            return [.note(RemoteDiagnostic(code: "record.skipped", detail: "\(kind), \(bytes) bytes"))]
        case .dialect(.desktopSize):
            return []
        }
    }

    func pictureBegan(_ context: SessionContext) -> [SessionEffect] {
        guard !isConnected else { return [] }
        // The Mac has answered a request of ours in records: A1 is done
        // (ard.md 3.5), and input may go.
        isConnected = true
        return [.cancelTimer(Self.firstPicture), .connected]
    }

    func timerFired(_ timer: Int, _ context: SessionContext) -> [SessionEffect] {
        guard timer == Self.firstPicture, !isConnected else { return [] }
        return [.fail(ARDFailure(.noPicture, .hostProved).rfb)]
    }

    static func diagnostic(_ note: RecordNote) -> RemoteDiagnostic {
        switch note {
        case .skipped(let type, let size):
            return RemoteDiagnostic(code: "record.skipped", detail: "message \(type), \(size) bytes")
        case .misaligned(let type, let left):
            return RemoteDiagnostic(code: "record.misaligned", detail: "message \(type), \(left) bytes left")
        case .unknownEncoding(let header):
            // Every 1101 with its header, since none has been read (4.11).
            let place = "\(header.x), \(header.y), \(header.width) by \(header.height)"
            return RemoteDiagnostic(code: "record.encoding", detail: "encoding \(header.encoding) at \(place)")
        }
    }
}
