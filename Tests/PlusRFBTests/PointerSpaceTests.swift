import RemoteCore
import XCTest
@testable import PlusRFB

/// Pointer positions counted in a size that is not the framebuffer's
/// (docs/protocol/ard.md 15.2).
final class PointerSpaceTests: XCTestCase {
    private func encoder(width: Int, height: Int, space: RemotePixelSize?) -> InputEncoder {
        var encoder = InputEncoder()
        encoder.framebufferSize = RemotePixelSize(width: width, height: height)
        encoder.pointerSpace = space
        return encoder
    }

    /// The x and y of one PointerEvent.
    private func place(_ bytes: [UInt8]) -> [Int] {
        [Int(bytes[2]) << 8 | Int(bytes[3]), Int(bytes[4]) << 8 | Int(bytes[5])]
    }

    func testWithoutASpacePositionsAreFramebufferPixels() {
        var plain = encoder(width: 2_880, height: 1_800, space: nil)
        XCTAssertEqual(place(plain.pointer(x: 2_000, y: 1_000, buttons: [])), [2_000, 1_000])
    }

    func testAHalfSizedSpaceHalvesEachAxis() {
        var half = encoder(width: 2_880, height: 1_800, space: RemotePixelSize(width: 1_440, height: 900))
        XCTAssertEqual(place(half.pointer(x: 2_000, y: 1_001, buttons: [])), [1_000, 500])
        XCTAssertEqual(place(half.pointer(x: 2_879, y: 1_799, buttons: [])), [1_439, 899])
        XCTAssertEqual(place(half.pointer(x: Int.max, y: Int.min, buttons: [])), [1_439, 0])
        // The wheel's messages go to the same place.
        XCTAssertEqual(half.scrollMessages(x: 2_000, y: 1_001, dx: 0, dy: 1).map(place), [[1_000, 500], [1_000, 500]])
    }

    func testALargerSpaceScalesUpAndStaysBelowItsSide() {
        var double = encoder(width: 100, height: 50, space: RemotePixelSize(width: 200, height: 150))
        XCTAssertEqual(place(double.pointer(x: 10, y: 10, buttons: [])), [20, 30])
        XCTAssertEqual(place(double.pointer(x: 99, y: 49, buttons: [])), [198, 147])
    }

    func testAnEmptySpaceIsNoSpace() {
        var empty = encoder(width: 100, height: 50, space: RemotePixelSize(width: 0, height: 10))
        XCTAssertEqual(place(empty.pointer(x: 10, y: 10, buttons: [])), [10, 10])
    }

    func testAFramebufferOfAnySideCannotOverflowTheScale() {
        var huge = encoder(width: Int.max, height: Int.max, space: RemotePixelSize(width: 65_535, height: 2))
        XCTAssertEqual(place(huge.pointer(x: Int.max, y: Int.max, buttons: [])), [65_534, 1])
    }
}
