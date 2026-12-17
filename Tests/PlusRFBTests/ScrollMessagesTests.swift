import RemoteCore
import XCTest
@testable import PlusRFB

/// The wheel's PointerEvents one message at a time: what `scroll` joins.
final class ScrollMessagesTests: XCTestCase {
    private func encoder(limits: RFBLimits = .standard) -> InputEncoder {
        var encoder = InputEncoder(limits: limits)
        encoder.framebufferSize = RemotePixelSize(width: 800, height: 600)
        return encoder
    }

    func testTheMessagesJoinedAreTheBytesOfScroll() {
        var encoder = encoder()
        _ = encoder.pointer(x: 10, y: 20, buttons: .left)
        for (dx, dy) in [(0, 0), (0, 1), (0, -3), (2, 0), (-1, 4), (Int.max, Int.min)] {
            let messages = encoder.scrollMessages(x: 10, y: 20, dx: dx, dy: dy)
            XCTAssertEqual(messages.flatMap { $0 }, encoder.scroll(x: 10, y: 20, dx: dx, dy: dy), "\(dx),\(dy)")
            XCTAssertTrue(messages.allSatisfy { $0.count == 6 && $0[0] == 5 }, "\(dx),\(dy)")
        }
    }

    func testEveryStepIsTwoMessagesThatEndWithTheHeldButtons() {
        var encoder = encoder()
        _ = encoder.pointer(x: 100, y: 200, buttons: .left)
        let messages = encoder.scrollMessages(x: 100, y: 200, dx: 1, dy: 2)
        XCTAssertEqual(messages.count, 6)
        // Vertical steps first: down is the mask 0x10, right 0x40.
        XCTAssertEqual(messages.map { $0[1] }, [0x11, 0x01, 0x11, 0x01, 0x41, 0x01])
        XCTAssertEqual(messages[0], hex("05 11 00 64 00 c8"))
    }

    func testTheStepLimitHoldsForEachAxis() {
        var limits = RFBLimits.standard
        limits.wheelStepsPerCall = 2
        let messages = encoder(limits: limits).scrollMessages(x: 0, y: 0, dx: -9, dy: 9)
        XCTAssertEqual(messages.count, 8)
    }

    func testThereAreNoMessagesBeforeTheFramebufferIsKnown() {
        XCTAssertEqual(InputEncoder().scrollMessages(x: 1, y: 1, dx: 1, dy: 1), [])
    }
}
