import Foundation
import RemoteCore
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// Keys, the pointer and the wheel in Standard mode against the fake Mac
/// (docs/protocol/ard.md 14.1, 14.2, 15; design 4.7, 4.8): one message a
/// record, Apple's modifier keysyms, positions in the pointer space, and
/// nothing before `.connected`.
@MainActor
final class StandardInputTests: XCTestCase {
    private func connect(_ mac: FakeMac, quality: PlusARDConfiguration.Quality = .balanced,
                         limits: ARDLimits = .patient) -> (PlusARDBackend, Watcher) {
        let configuration = PlusARDConfiguration(host: "example.invalid", quality: quality)
        let backend = PlusARDBackend(configuration: configuration, options: .patient, limits: limits) { mac }
        let watcher = Watcher()
        backend.delegate = watcher
        backend.connect()
        return (backend, watcher)
    }

    private func finish(_ backend: PlusARDBackend, _ watcher: Watcher) {
        backend.disconnect()
        watcher.wait { watcher.end != nil }
    }

    /// The key and pointer events the Mac got, once `count` of them have
    /// come.
    private func input(_ mac: FakeMac, _ watcher: Watcher, count: Int) -> [[UInt8]] {
        var events: [[UInt8]] = []
        watcher.wait {
            events = mac.seen.filter { $0.first == 4 || $0.first == 5 }
            return events.count >= count
        }
        return events
    }

    func testAKeyIsOneEventARecordWithApplesKeysymForOption() {
        let mac = FakeMac()
        let (backend, watcher) = connect(mac)
        watcher.wait { watcher.isConnected || watcher.end != nil }
        XCTAssertTrue(watcher.isConnected)
        backend.key(RemoteKeysym(0xffe9), down: true)
        backend.key(RemoteKeysym(0x61), down: true)
        backend.key(RemoteKeysym(0x61), down: false)
        let sent = input(mac, watcher, count: 3)
        XCTAssertEqual(sent, [hex("04 01 0000 0000ffe7"), hex("04 01 0000 00000061"), hex("04 00 0000 00000061")])
        finish(backend, watcher)
    }

    func testThePointerCountsInThePointerSpace() {
        let mac = FakeMac()
        // Sharp: 64 by 48 pixels, 32 by 24 points (17.1, 15.2).
        let (backend, watcher) = connect(mac, quality: .sharp)
        watcher.wait { watcher.isConnected || watcher.end != nil }
        backend.pointer(x: 10, y: 8, buttons: .left)
        let sent = input(mac, watcher, count: 1)
        XCTAssertEqual(sent.first, hex("05 01 0005 0004"))
        finish(backend, watcher)
    }

    func testEachWheelStepIsAPressAndAReleaseEachInItsOwnRecord() {
        let mac = FakeMac()
        let (backend, watcher) = connect(mac)
        watcher.wait { watcher.isConnected || watcher.end != nil }
        backend.scroll(x: 3, y: 4, dx: 0, dy: -2)
        let sent = input(mac, watcher, count: 4)
        XCTAssertEqual(sent.count, 4)
        XCTAssertTrue(sent.allSatisfy { $0.count == 6 && $0.first == 5 }, "\(sent)")
        XCTAssertEqual(sent.map { $0[1] != 0 }, [true, false, true, false])
        finish(backend, watcher)
    }

    func testNothingIsSentBeforeConnectedWhileTheStartWaits() {
        let mac = FakeMac()
        mac.answersHostScale = false
        var limits = ARDLimits.patient
        limits.displayAnswerWait = 1_500_000_000
        let (backend, watcher) = connect(mac, limits: limits)
        // The host scale is out and unanswered: the start waits (step 3).
        watcher.wait { mac.seen.contains { $0.first == 8 } || watcher.end != nil }
        XCTAssertFalse(watcher.isConnected)
        backend.key(RemoteKeysym(0x61), down: true)
        backend.pointer(x: 1, y: 1, buttons: [])
        watcher.wait { watcher.isConnected || watcher.end != nil }
        XCTAssertTrue(watcher.isConnected)
        watcher.wait(seconds: 0.3) { false }
        XCTAssertFalse(mac.seen.contains { $0.first == 4 || $0.first == 5 }, "\(mac.seen.map { $0.first ?? 0 })")
        finish(backend, watcher)
    }
}
