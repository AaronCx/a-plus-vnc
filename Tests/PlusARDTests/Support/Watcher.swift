import CoreGraphics
import Foundation
import RemoteCore
import Synchronization
import XCTest

/// The owner of a backend in a test: answers the credential request at once
/// with its credential, and writes down every state, mode and size.
@MainActor
final class Watcher: RemoteDesktopBackendDelegate {
    var credential: RemoteCredential? = .usernamePassword(username: "ann", password: "xyz")
    private(set) var states: [RemoteConnectionState] = []
    private(set) var modes: [RemoteSessionMode] = []
    /// What the backend could do at the moment it told each mode.
    private(set) var capabilities: [RemoteBackendCapabilities] = []
    private(set) var requests = 0
    private(set) var sizes: [CGSize] = []
    let stats = UpdateCounter()

    /// The error of `.disconnected`, once it came: `.some(nil)` for an end
    /// without one.
    var end: RemoteBackendError?? {
        for state in states.reversed() { if case .disconnected(let error) = state { return .some(error) } }
        return nil
    }

    var isConnected: Bool { states.contains(.connected) }

    func backend(_ backend: any RemoteDesktopBackend, didChangeState state: RemoteConnectionState) {
        states.append(state)
    }

    func backend(_ backend: any RemoteDesktopBackend, didRequest request: RemoteCredentialRequest,
                 completion: @escaping @MainActor (RemoteCredential?) -> Void) {
        requests += 1
        completion(credential)
    }

    func backend(_ backend: any RemoteDesktopBackend, didChangeFramebufferSize size: CGSize) {
        sizes.append(size)
    }

    /// Each shape's size and hot spot, (0, 0, 0, 0) for the hidden pointer.
    private(set) var cursors: [[Int]] = []
    private(set) var pointers: [CGPoint] = []

    func backend(_ backend: any RemoteDesktopBackend, didUpdateCursorShape shape: CGImage?, hotspot: CGPoint) {
        cursors.append([shape?.width ?? 0, shape?.height ?? 0, Int(hotspot.x), Int(hotspot.y)])
    }

    private(set) var clipboard: [String] = []
    /// Each list of displays and the one shown.
    private(set) var displays: [([RemoteDisplay], UInt32?)] = []

    func backend(_ backend: any RemoteDesktopBackend, didUpdateDisplays displays: [RemoteDisplay], current: UInt32?) {
        self.displays.append((displays, current))
    }

    func backend(_ backend: any RemoteDesktopBackend, didReceiveClipboard text: String) {
        clipboard.append(text)
    }

    func backend(_ backend: any RemoteDesktopBackend, didMovePointerTo position: CGPoint) {
        pointers.append(position)
    }

    func backend(_ backend: any RemoteDesktopBackend, didChangeMode mode: RemoteSessionMode) {
        modes.append(mode)
        capabilities.append(backend.capabilities)
    }

    /// Runs the main run loop until `condition` holds or the time is up. The
    /// time is only what a test that is going to fail may take: a minute,
    /// so that a slow run is not taken for a failure.
    func wait(seconds: Double = 60, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
        }
    }
}

/// Counts the updates a backend decoded, and keeps its diagnostics.
final class UpdateCounter: RemoteStatsSink {
    private let state = Mutex<(updates: Int, notes: [RemoteDiagnostic], video: [RemoteVideoStats])>((0, [], []))

    var updates: Int { state.withLock { $0.updates } }
    var notes: [RemoteDiagnostic] { state.withLock { $0.notes } }
    var video: [RemoteVideoStats] { state.withLock { $0.video } }

    func backendDidFinishUpdate(_ stats: RemoteUpdateStats) {
        state.withLock { $0.updates += 1 }
    }

    func backendDidNote(_ diagnostic: RemoteDiagnostic) {
        state.withLock { $0.notes.append(diagnostic) }
    }

    func backendDidMeasureVideo(_ stats: RemoteVideoStats) {
        state.withLock { $0.video.append(stats) }
    }
}
