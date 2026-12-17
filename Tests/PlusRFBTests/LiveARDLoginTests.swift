import CoreGraphics
import Foundation
import PlusARD
import RemoteCore
import Synchronization
import XCTest
@testable import PlusRFB

/// PlusARD's login of type 33 against a real Mac, by hand, through a
/// forward to this machine's loopback address. It lives beside PlusRFB's
/// own live test of a Mac to read the same login file with the same reader
/// and the same rules for the address.
///
/// Skipped, and reported as skipped, unless both of these are set:
///
/// - `PLUSARD_LIVE_MAC`: the loopback address and port of the forward, such
///   as `127.0.0.1:5999`. Any other host is refused before anything is
///   connected.
/// - `PLUSRFB_LIVE_MAC_LOGIN`: the login file of `LiveMacLoginTests` (two
///   lines, name and password, mode 600, the runner's own).
///
/// It connects with the basic encrypted session pinned, so that one login is
/// made and no step to plain VNC is taken, waits for the first picture, and
/// closes. It sends no key, no pointer event and no clipboard text, and
/// prints, in lines that begin `live-ard:`, only steps and sizes: the
/// states and modes in order, whether the Mac proved itself, the
/// framebuffer's size, how many updates came, the diagnostics' codes, and
/// the end's category and offer. Never the name, the password, a key, the
/// Mac's name or a pixel.
final class LiveARDLoginTests: XCTestCase {
    static let variable = "PLUSARD_LIVE_MAC"

    @MainActor
    private final class Owner: RemoteDesktopBackendDelegate {
        let credential: RemoteCredential
        var lines: [String] = []
        var connected = false
        var ended = false

        init(credential: RemoteCredential) { self.credential = credential }

        func backend(_ backend: any RemoteDesktopBackend, didChangeState state: RemoteConnectionState) {
            switch state {
            case .connecting: lines.append("state connecting")
            case .connected: lines.append("state connected"); connected = true
            case .disconnecting: lines.append("state disconnecting")
            case .disconnected(let error):
                ended = true
                guard let error else { return lines.append("state disconnected, no error") }
                let category = error.category == .authentication ? "authentication" : "connection"
                lines.append("state disconnected, \(category), offers unencrypted retry: \(error.offersUnencryptedRetry)")
            }
        }

        func backend(_ backend: any RemoteDesktopBackend, didRequest request: RemoteCredentialRequest,
                     completion: @escaping @MainActor (RemoteCredential?) -> Void) {
            lines.append("credential asked: \(request.form == .usernameAndPassword ? "name and password" : "password")")
            completion(credential)
        }

        func backend(_ backend: any RemoteDesktopBackend, didChangeFramebufferSize size: CGSize) {
            lines.append("framebuffer \(Int(size.width)) by \(Int(size.height))")
        }

        func backend(_ backend: any RemoteDesktopBackend, didUpdateCursorShape shape: CGImage?, hotspot: CGPoint) {}

        func backend(_ backend: any RemoteDesktopBackend, didMovePointerTo position: CGPoint) {}

        func backend(_ backend: any RemoteDesktopBackend, didChangeMode mode: RemoteSessionMode) {
            lines.append("mode \(mode.name), encrypted: \(mode.isEncrypted)")
        }
    }

    private final class Counts: RemoteStatsSink {
        let state = Mutex<(updates: Int, codes: [String])>((0, []))
        func backendDidFinishUpdate(_ stats: RemoteUpdateStats) { state.withLock { $0.updates += 1 } }
        func backendDidNote(_ diagnostic: RemoteDiagnostic) { state.withLock { $0.codes.append(diagnostic.code) } }
    }

    @MainActor
    func testALoginOfType33ThroughALoopbackForward() throws {
        guard let server = try LiveServer.named(Self.variable) else {
            throw XCTSkip("\(Self.variable) is not set: no forward to a Mac.")
        }
        guard let path = ProcessInfo.processInfo.environment[MacLoginFile.variable], !path.isEmpty else {
            throw XCTSkip("\(MacLoginFile.variable) is not set: no account to sign in with.")
        }
        let owner = Owner(credential: try MacLoginFile.read(path: path))
        let counts = Counts()
        let configuration = PlusARDConfiguration(host: server.host, port: server.port, mode: .standardBasic)
        let backend = PlusARDBackend(configuration: configuration)
        backend.delegate = owner
        backend.statsSink = counts
        var proved = false
        backend.onHostRecordChange = { record in proved = record.hasProvedAccount }
        let began = Date()
        backend.connect()
        let deadline = began.addingTimeInterval(30)
        while !(owner.connected && counts.state.withLock { $0.updates } > 0), !owner.ended, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        let seconds = Date().timeIntervalSince(began)
        backend.disconnect()
        let closing = Date().addingTimeInterval(5)
        while !owner.ended, Date() < closing {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        for line in owner.lines { print("live-ard: \(line)") }
        let (updates, codes) = counts.state.withLock { ($0.updates, $0.codes) }
        print("live-ard: the Mac proved itself: \(proved)")
        print("live-ard: updates \(updates), first picture or end after \(String(format: "%.2f", seconds)) s")
        print("live-ard: diagnostics \(codes.isEmpty ? "none" : codes.joined(separator: ", "))")
        XCTAssertTrue(proved, "the Mac's proof was not right, or never came")
        XCTAssertTrue(owner.connected, "not connected")
        XCTAssertGreaterThan(updates, 0, "no picture came")
    }
}
