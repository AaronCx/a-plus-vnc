import CoreGraphics
import XCTest
import RemoteCore

/// The least a backend has to write: the required members and nothing else.
@MainActor
private final class MinimalBackend: RemoteDesktopBackend {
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

/// A backend that can do three optional things.
@MainActor
private final class CapableBackend: RemoteDesktopBackend {
    weak var delegate: (any RemoteDesktopBackendDelegate)?
    let capabilities: RemoteBackendCapabilities = [.clipboardSend, .displaySizeRequest, .sound]
    var frameSink: (any RemoteFrameSink)?
    var statsSink: (any RemoteStatsSink)?
    var sound: RemoteSoundBuffer?
    private(set) var clipboard: [String] = []
    private(set) var requestedSizes: [RemotePixelSize] = []

    func connect() {}
    func disconnect() {}
    func key(_ keysym: RemoteKeysym, down: Bool) {}
    func pointer(x: Int, y: Int, buttons: RemotePointerButtons) {}
    func scroll(x: Int, y: Int, dx: Int, dy: Int) {}

    func sendClipboard(_ text: String) -> Bool {
        clipboard.append(text)
        return true
    }

    func requestDisplay(size: RemotePixelSize) -> Bool {
        requestedSizes.append(size)
        return true
    }
}

/// A delegate that implements only the required events.
@MainActor
private final class RequiredEventsDelegate: RemoteDesktopBackendDelegate {
    private(set) var states: [RemoteConnectionState] = []

    func backend(_ backend: any RemoteDesktopBackend, didChangeState state: RemoteConnectionState) {
        states.append(state)
    }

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

final class RemoteDesktopBackendTests: XCTestCase {
    /// A backend that does not implement an optional request says so: the
    /// call returns false and its capabilities do not list it.
    @MainActor
    func testABackendWithoutAnOptionalRequestRefusesIt() {
        let backend: any RemoteDesktopBackend = MinimalBackend()
        XCTAssertEqual(backend.capabilities, [])
        XCTAssertFalse(backend.sendClipboard("text"))
        XCTAssertFalse(backend.requestDisplay(size: RemotePixelSize(width: 1280, height: 800)))
    }

    /// The refusals above are defaults, not the only answer: a backend's own
    /// implementation is the one that runs, also through the protocol.
    @MainActor
    func testABackendsOwnImplementationIsTheOneCalled() {
        let capable = CapableBackend()
        let backend: any RemoteDesktopBackend = capable
        XCTAssertTrue(backend.sendClipboard("text"))
        XCTAssertTrue(backend.requestDisplay(size: RemotePixelSize(width: 1280, height: 800)))
        XCTAssertEqual(capable.clipboard, ["text"])
        XCTAssertEqual(capable.requestedSizes, [RemotePixelSize(width: 1280, height: 800)])
    }

    /// A backend from before there was sound compiles unchanged and keeps no
    /// buffer it would never fill.
    @MainActor
    func testABackendThatKnowsNoSoundKeepsNoBuffer() {
        let backend: any RemoteDesktopBackend = MinimalBackend()
        XCTAssertNil(backend.sound)
        backend.sound = RemoteSoundBuffer()
        XCTAssertNil(backend.sound)
        XCTAssertFalse(backend.capabilities.contains(.sound))
    }

    /// A backend with sound is given its buffer through the protocol, and it
    /// can be taken away again.
    @MainActor
    func testABackendWithSoundKeepsTheBufferItIsGiven() {
        let backend: any RemoteDesktopBackend = CapableBackend()
        XCTAssertNil(backend.sound, "sound is off at first")
        let buffer = RemoteSoundBuffer()
        backend.sound = buffer
        XCTAssertTrue(backend.sound === buffer)
        backend.sound = nil
        XCTAssertNil(backend.sound)
    }

    /// A delegate need not handle clipboard text: the event has a default
    /// that does nothing.
    @MainActor
    func testADelegateNeedNotHandleClipboardText() {
        let backend = MinimalBackend()
        let delegate = RequiredEventsDelegate()
        backend.delegate = delegate
        backend.delegate?.backend(backend, didReceiveClipboard: "text")
        backend.delegate?.backend(backend, didChangeState: .connected)
        XCTAssertEqual(delegate.states, [.connected])
    }

    func testCapabilitiesAreSeparateBits() {
        let all: [RemoteBackendCapabilities] = [
            .clipboardSend, .clipboardReceive, .displaySizeRequest, .updateStatistics, .displayChoice, .sound,
        ]
        XCTAssertEqual(Set(all.map(\.rawValue)).count, all.count)
        for capability in all {
            XCTAssertEqual(capability.rawValue.nonzeroBitCount, 1)
        }
    }
}
