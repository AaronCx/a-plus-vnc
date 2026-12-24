import CoreGraphics
import XCTest
import RemoteCore

/// A backend written before session modes and displays existed.
@MainActor
private final class OlderBackend: RemoteDesktopBackend {
    weak var delegate: (any RemoteDesktopBackendDelegate)?
    let capabilities: RemoteBackendCapabilities = []
    var frameSink: (any RemoteFrameSink)?
    var statsSink: (any RemoteStatsSink)?

    func connect() {}
    func disconnect() {}
    func key(_ keysym: RemoteKeysym, down: Bool) {}
    func pointer(x: Int, y: Int, buttons: RemotePointerButtons) {}
    func scroll(x: Int, y: Int, dx: Int, dy: Int) {}
}

/// A delegate written before session modes and displays existed.
@MainActor
private final class OlderDelegate: RemoteDesktopBackendDelegate {
    func backend(_ backend: any RemoteDesktopBackend, didChangeState state: RemoteConnectionState) {}
    func backend(
        _ backend: any RemoteDesktopBackend,
        didRequest request: RemoteCredentialRequest,
        completion: @escaping @MainActor (RemoteCredential?) -> Void
    ) {
        completion(nil)
    }
    func backend(_ backend: any RemoteDesktopBackend, didChangeFramebufferSize size: CGSize) {}
    func backend(_ backend: any RemoteDesktopBackend, didUpdateCursorShape shape: CGImage?, hotspot: CGPoint) {}
    func backend(_ backend: any RemoteDesktopBackend, didMovePointerTo position: CGPoint) {}
}

/// A stats sink written before diagnostics existed.
private final class OlderSink: RemoteStatsSink, @unchecked Sendable {
    func backendDidFinishUpdate(_ stats: RemoteUpdateStats) {}
}

@MainActor
final class RemoteSessionTests: XCTestCase {
    func testAnErrorOffersNoUnencryptedRetryUnlessItSaysSo() {
        let plain = RemoteBackendError(.connection, message: "Closed.")
        XCTAssertFalse(plain.offersUnencryptedRetry)
        let offering = RemoteBackendError(.connection, message: "Closed.", offersUnencryptedRetry: true)
        XCTAssertTrue(offering.offersUnencryptedRetry)
        XCTAssertNotEqual(plain, offering)
        XCTAssertEqual(offering.errorDescription, "Closed.")
    }

    func testABackendWithoutDisplayChoiceRefusesAChoice() {
        let backend = OlderBackend()
        XCTAssertFalse(backend.chooseDisplay(1))
        XCTAssertFalse(backend.chooseDisplay(nil))
    }

    func testDisplayChoiceIsANewOption() {
        let earlier: RemoteBackendCapabilities = [
            .clipboardSend, .clipboardReceive, .displaySizeRequest, .updateStatistics,
        ]
        XCTAssertFalse(earlier.contains(.displayChoice))
        XCTAssertEqual(RemoteBackendCapabilities.displayChoice.rawValue, 1 << 4)
    }

    func testOlderDelegatesAndSinksIgnoreTheNewEvents() {
        let backend = OlderBackend()
        let delegate = OlderDelegate()
        let mode = RemoteSessionMode(name: "VNC", isEncrypted: false, notice: nil)
        delegate.backend(backend, didChangeMode: mode)
        let size = RemotePixelSize(width: 1_920, height: 1_080)
        let display = RemoteDisplay(id: 7, isMain: true, pixelSize: size)
        delegate.backend(backend, didUpdateDisplays: [display], current: 7)
        OlderSink().backendDidNote(RemoteDiagnostic(code: "record.skipped", detail: "type 99, 12 bytes"))
        OlderSink().backendDidMeasureVideo(RemoteVideoStats(
            packetsLost: 3, keyPicturesRequested: [.packetsMissing: 1], keyPicturesReceived: 2,
            jitterMilliseconds: 4.5, longestSilenceMilliseconds: 90))
        XCTAssertEqual(display.id, 7)
        XCTAssertEqual(mode.notice, nil)
        XCTAssertNil(mode.videoFailure, "nobody asked for video")
    }

    /// The same for an app that keeps figures.
    func testTheReasonsForAKeyPictureHaveNamesThatStay() {
        XCTAssertEqual(RemoteVideoStats.KeyPictureReason.allCases.map(\.rawValue),
                       ["packetsMissing", "pictureUnfinished", "streamEndMissing", "partLeftOut",
                        "decoderFellBehind", "decoderRefused", "unreadable", "noBeginning"])
    }

    /// An app may keep the reason, so its text is part of the interface.
    func testTheReasonsForNoVideoHaveNamesThatStay() {
        XCTAssertEqual(RemoteSessionMode.VideoFailure.allCases.map(\.rawValue),
                       ["needsDirectConnection", "cannotDecode", "unavailable", "notOffered", "portsClosed",
                        "protocolChanged", "unreadable", "stopped"])
        let mode = RemoteSessionMode(name: "Standard", isEncrypted: true, notice: "x", videoFailure: .stopped)
        XCTAssertNotEqual(mode, RemoteSessionMode(name: "Standard", isEncrypted: true, notice: "x"))
    }
}
