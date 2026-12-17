import CoreGraphics
import Foundation
import PlusARD
import RemoteCore
import Synchronization
import XCTest
@testable import PlusRFB

/// PlusARD's Standard mode against a real Mac, by hand, through a forward
/// to this machine's loopback address (design 10.6): two starts, with the
/// host scale (Balanced) and without it (Sharp), each watched for a few
/// seconds. It lives beside `LiveARDLoginTests` to read the same login file
/// with the same reader and the same rules for the address.
///
/// Skipped, and reported as skipped, unless `PLUSARD_LIVE_MAC` (a loopback
/// address and port) and `PLUSRFB_LIVE_MAC_LOGIN` (the login file of
/// `LiveMacLoginTests`) are both set.
///
/// It sends the login, step 8, the follow-up and Standard mode's start and
/// arms, and nothing else: it calls no key, pointer, wheel, clipboard or
/// display member, and PlusARD sends none of those by itself. It prints, in
/// lines that begin `live-ard:`, only steps, sizes and counts: the states
/// and modes, the framebuffer's sizes, the displays' count, how many
/// updates and cursor shapes came, whether the pointer's place came, and the
/// diagnostics' codes. Never the name, the password, the Mac's name, a
/// keysym or a pixel.
final class MacLiveTests: XCTestCase {
    @MainActor
    private final class Owner: RemoteDesktopBackendDelegate {
        let credential: RemoteCredential
        var lines: [String] = []
        var connected = false
        var ended = false
        var shapes = 0
        var places = 0

        init(credential: RemoteCredential) { self.credential = credential }

        func backend(_ backend: any RemoteDesktopBackend, didChangeState state: RemoteConnectionState) {
            switch state {
            case .connecting: lines.append("state connecting")
            case .connected: lines.append("state connected"); connected = true
            case .disconnecting: lines.append("state disconnecting")
            case .disconnected(let error):
                ended = true
                guard let error else { return lines.append("state disconnected, no error") }
                lines.append("state disconnected, offers unencrypted retry: \(error.offersUnencryptedRetry)")
            }
        }

        func backend(_ backend: any RemoteDesktopBackend, didRequest request: RemoteCredentialRequest,
                     completion: @escaping @MainActor (RemoteCredential?) -> Void) {
            completion(credential)
        }

        func backend(_ backend: any RemoteDesktopBackend, didChangeFramebufferSize size: CGSize) {
            lines.append("framebuffer \(Int(size.width)) by \(Int(size.height))")
        }

        func backend(_ backend: any RemoteDesktopBackend, didUpdateCursorShape shape: CGImage?, hotspot: CGPoint) {
            shapes += 1
        }

        func backend(_ backend: any RemoteDesktopBackend, didMovePointerTo position: CGPoint) {
            places += 1
        }

        func backend(_ backend: any RemoteDesktopBackend, didChangeMode mode: RemoteSessionMode) {
            lines.append("mode \(mode.name), encrypted: \(mode.isEncrypted), notice: \(mode.notice ?? "none")")
        }

        func backend(_ backend: any RemoteDesktopBackend, didUpdateDisplays displays: [RemoteDisplay],
                     current: UInt32?) {
            lines.append("displays \(displays.count), one shown: \(current != nil)")
        }
    }

    private final class Counts: RemoteStatsSink {
        let state = Mutex<(updates: Int, codes: [String])>((0, []))
        func backendDidFinishUpdate(_ stats: RemoteUpdateStats) { state.withLock { $0.updates += 1 } }
        func backendDidNote(_ diagnostic: RemoteDiagnostic) { state.withLock { $0.codes.append(diagnostic.code) } }
    }

    @MainActor
    func testStandardModesStartWithAndWithoutTheHostScale() throws {
        guard let server = try LiveServer.named(LiveARDLoginTests.variable) else {
            throw XCTSkip("\(LiveARDLoginTests.variable) is not set: no forward to a Mac.")
        }
        guard let path = ProcessInfo.processInfo.environment[MacLoginFile.variable], !path.isEmpty else {
            throw XCTSkip("\(MacLoginFile.variable) is not set: no account to sign in with.")
        }
        let credential = try MacLoginFile.read(path: path)
        for quality in [PlusARDConfiguration.Quality.balanced, .sharp] {
            let owner = Owner(credential: credential)
            let counts = Counts()
            let configuration = PlusARDConfiguration(host: server.host, port: server.port, quality: quality,
                                                     mode: .standard)
            let backend = PlusARDBackend(configuration: configuration)
            backend.delegate = owner
            backend.statsSink = counts
            let began = Date()
            backend.connect()
            // A few seconds of pictures after the first one.
            var firstPicture: Double?
            let deadline = began.addingTimeInterval(30)
            while !owner.ended, Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                if firstPicture == nil, owner.connected, counts.state.withLock({ $0.updates }) > 0 {
                    firstPicture = Date().timeIntervalSince(began)
                }
                if let firstPicture, Date().timeIntervalSince(began) > firstPicture + 6 { break }
            }
            backend.disconnect()
            let closing = Date().addingTimeInterval(5)
            while !owner.ended, Date() < closing {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
            let (updates, codes) = counts.state.withLock { ($0.updates, $0.codes) }
            print("live-ard: quality \(quality.rawValue)")
            for line in owner.lines { print("live-ard: \(line)") }
            let first = firstPicture.map { String(format: "%.2f", $0) } ?? "never"
            print("live-ard: updates \(updates), the first after \(first) s")
            print("live-ard: cursor shapes \(owner.shapes), pointer places \(owner.places)")
            let counted = Dictionary(codes.map { ($0, 1) }, uniquingKeysWith: +).sorted { $0.key < $1.key }
            print("live-ard: diagnostics \(counted.map { "\($0.key) \($0.value)" }.joined(separator: ", "))")
            XCTAssertTrue(owner.connected, "\(quality): not connected")
            XCTAssertGreaterThan(updates, 0, "\(quality): no picture came")
            XCTAssertTrue(codes.contains("layout"), "\(quality): no display layout came")
        }
    }
}
