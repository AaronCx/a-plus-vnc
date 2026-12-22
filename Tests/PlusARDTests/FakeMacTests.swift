import Foundation
import RemoteCore
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// The fake Mac against PlusARD's opening and records inside PlusRFB's
/// link, before PlusARD has a backend of its own: stage A1 end to end
/// (docs/protocol/ard.md 3.5), in memory.
@MainActor
final class FakeMacTests: XCTestCase {
    private func backend(_ mac: FakeMac) -> PlusRFBBackend {
        let opening: RFBLink.OpeningFactory = { options in
            let random = options.random
            return AppleOpening(settings: AppleOpening.Settings(
                limits: .patient, encodings: ARDNumbers.basicEncodings, random: random,
                makeRecords: { keys in AppleRecords(keys: keys, limits: .standard, random: random) }))
        }
        return PlusRFBBackend(configuration: PlusRFBConfiguration(host: "example.invalid", port: 5900),
                              options: .patient, factory: { mac }, opening: opening)
    }

    func testALoginRecordsBothWaysAndAWholePicture() {
        let mac = FakeMac()
        let watcher = Watcher()
        let client = backend(mac)
        client.delegate = watcher
        client.statsSink = watcher.stats
        client.connect()
        watcher.wait { (watcher.isConnected && watcher.stats.updates >= 1) || watcher.end != nil }
        XCTAssertTrue(watcher.isConnected, "\(watcher.states)")
        XCTAssertGreaterThanOrEqual(watcher.stats.updates, 1)
        XCTAssertEqual(watcher.requests, 1)
        XCTAssertEqual(mac.accountName, Array("ann".utf8))
        // The type byte and the key request left in one piece.
        XCTAssertTrue(mac.writes.contains { $0.count == 15 && $0.first == 33 })
        // Our records reached the Mac with the right digests: the format,
        // the list and a request.
        XCTAssertTrue(mac.seen.contains { $0.first == 3 })
        client.disconnect()
        watcher.wait { watcher.end != nil }
        XCTAssertEqual(watcher.end, .some(nil))
    }

    func testAWrongPasswordIsRefusedAsTheMacRefusesIt() {
        let mac = FakeMac(password: "other")
        let watcher = Watcher()
        let client = backend(mac)
        client.delegate = watcher
        client.connect()
        watcher.wait { watcher.end != nil }
        XCTAssertEqual(watcher.end??.category, .authentication)
        XCTAssertEqual(watcher.end??.message, "The Mac refused the name or the password.")
        XCTAssertFalse(watcher.isConnected)
    }

    func testABadRecordOfTheMacsEndsTheConnection() {
        let mac = FakeMac(fault: .badRecord(0))
        let watcher = Watcher()
        let client = backend(mac)
        client.delegate = watcher
        client.connect()
        watcher.wait { watcher.end != nil }
        XCTAssertEqual(watcher.end??.message, "This Mac's encrypted session could not be kept going.")
    }
}
