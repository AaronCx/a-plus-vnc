import Foundation
import RemoteCore
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// Apple's cursor shape and the pointer's place on the decoding queue
/// (docs/protocol/ard.md 13; design 4.6), against vectors S8 and S9 of the
/// notes and shapes of the tests' own in stored zlib blocks.
final class StandardDecoderTests: XCTestCase {
    private let ledger = ChunkLedger()

    private func unit(_ header: RectHeader, _ bytes: [UInt8]) -> ExtensionUnit {
        ExtensionUnit(kind: .rectangle(header), bytes: Chunk(Data(bytes), ledger: ledger).whole)
    }

    /// A vector of 34.6 as the framer hands it on: its header, and its
    /// bytes after the header.
    private func vector(_ name: String) throws -> ExtensionUnit {
        let bytes = try Notes.vector(name)
        let numbers = (0..<4).map { Int(bytes[2 * $0]) << 8 | Int(bytes[2 * $0 + 1]) }
        let header = RectHeader(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3], encoding: 1104)
        return unit(header, Array(bytes[12...]))
    }

    /// A shape's data: `content` in one stored block and the flush, with
    /// the stream's header when it begins one.
    private func shape(_ number: UInt32, _ content: [UInt8], begins: Bool) -> [UInt8] {
        let length = content.count
        var data: [UInt8] = begins ? [0x78, 0x01] : []
        data += [0, UInt8(length & 0xff), UInt8(length >> 8), UInt8(~length & 0xff), UInt8((~length >> 8) & 0xff)]
        data += content + [0, 0, 0, 0xff, 0xff]
        let n = UInt32(data.count)
        return [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: number >> $0) }
            + [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: n >> $0) } + data
    }

    private func decoder(scale: Double = 1, limits: ARDLimits = .standard) -> StandardDecoder {
        StandardDecoder(limits: limits, scale: scale)
    }

    private func cursors(_ result: Result<[ExtensionOutput], RFBFailure>) throws -> [CursorShape] {
        try result.get().compactMap { if case .cursor(let shape) = $0 { return shape } else { return nil } }
    }

    private func notes(_ result: Result<[ExtensionOutput], RFBFailure>) throws -> [String] {
        try result.get().compactMap { if case .note(let note) = $0 { return note.code + " " + note.detail } else { return nil } }
    }

    private static let s8Pixels = CursorPixels(width: 2, height: 2, hotspotX: 1, hotspotY: 1, bytes: [
        0, 0, 255, 255, 0, 128, 0, 128,
        0, 0, 0, 0, 255, 255, 255, 255,
    ])

    func testVectorS8IsAShapeWithItsColoursMultipliedAndItsOpacityFromTheSecondBlock() throws {
        let decoder = decoder()
        let result = decoder.decode(try vector("S8"))
        XCTAssertEqual(try cursors(result), [.pixels(Self.s8Pixels)])
        XCTAssertEqual(try notes(result), ["cursor.stream began"])
    }

    func testVectorS9GoesBackToTheKeptShapeWithItsKeptHotSpot() throws {
        let decoder = decoder()
        _ = decoder.decode(try vector("S8"))
        XCTAssertEqual(try cursors(decoder.decode(try vector("S9"))), [.pixels(Self.s8Pixels)])
        // An unknown number keeps the last shape: nothing is delivered.
        XCTAssertEqual(try cursors(self.decoder().decode(try vector("S9"))), [])
    }

    func testAShapeThatContinuesTheStreamIsReadAndOneWithoutAStreamEndsTheSession() throws {
        let decoder = decoder()
        _ = decoder.decode(try vector("S8"))
        let header = RectHeader(x: 0, y: 0, width: 1, height: 1, encoding: 1104)
        let next = shape(2_002, [1, 2, 3, 0, 9], begins: false)
        let result = decoder.decode(unit(header, next))
        XCTAssertEqual(try cursors(result), [.pixels(CursorPixels(width: 1, height: 1, hotspotX: 0, hotspotY: 0,
                                                                   bytes: [1, 2, 3, 9]))])
        XCTAssertEqual(try notes(result), ["cursor.stream continued"])
        guard case .failure = self.decoder().decode(unit(header, next)) else { return XCTFail("no stream, no failure") }
    }

    func testAWrongSizeDropsTheShapeAndNotTheSession() throws {
        let header = RectHeader(x: 0, y: 0, width: 2, height: 2, encoding: 1104)
        let result = decoder().decode(unit(header, shape(7, [1, 2, 3], begins: true)))
        XCTAssertEqual(try cursors(result), [])
        XCTAssertTrue(try notes(result).contains("cursor.dropped 3 bytes for 20"))
    }

    func testAShapeWithNoSizeOrNoOpacityIsTheHiddenPointer() throws {
        let none = RectHeader(x: 0, y: 0, width: 0, height: 0, encoding: 1104)
        XCTAssertEqual(try cursors(decoder().decode(unit(none, shape(7, [1], begins: true)))), [.empty])
        let clear = RectHeader(x: 0, y: 0, width: 1, height: 1, encoding: 1104)
        XCTAssertEqual(try cursors(decoder().decode(unit(clear, shape(8, [9, 9, 9, 9, 0], begins: true)))), [.empty])
    }

    func testAHiddenShapesDataGoesThroughTheStreamAndWhatItMakesIsDropped() throws {
        let decoder = decoder()
        let none = RectHeader(x: 0, y: 0, width: 0, height: 0, encoding: 1104)
        let hidden = decoder.decode(unit(none, shape(7, [1, 2, 3, 0, 9], begins: true)))
        XCTAssertEqual(try cursors(hidden), [.empty])
        XCTAssertEqual(try notes(hidden), ["cursor.stream began"])
        // The next shape continues the stream the hidden one began.
        let header = RectHeader(x: 0, y: 0, width: 1, height: 1, encoding: 1104)
        let next = decoder.decode(unit(header, shape(8, [4, 5, 6, 0, 7], begins: false)))
        XCTAssertEqual(try cursors(next), [.pixels(CursorPixels(width: 1, height: 1, hotspotX: 0, hotspotY: 0,
                                                                 bytes: [4, 5, 6, 7]))])
        XCTAssertEqual(try notes(next), ["cursor.stream continued"])
    }

    func testTheHotSpotIsMovedInsideTheImage() throws {
        let header = RectHeader(x: 5, y: 9, width: 1, height: 1, encoding: 1104)
        let shapes = try cursors(decoder().decode(unit(header, shape(7, [1, 1, 1, 0, 255], begins: true))))
        XCTAssertEqual(shapes, [.pixels(CursorPixels(width: 1, height: 1, hotspotX: 0, hotspotY: 0,
                                                     bytes: [1, 1, 1, 255]))])
    }

    func testAtTheHostScaleOneHalfEachTwoByTwoBlockIsAveraged() throws {
        let shapes = try cursors(decoder(scale: 0.5).decode(try vector("S8")))
        XCTAssertEqual(shapes, [.pixels(CursorPixels(width: 1, height: 1, hotspotX: 0, hotspotY: 0,
                                                     bytes: [63, 95, 127, 159]))])
    }

    func testTheShapeUsedLongestAgoIsForgotten() throws {
        var limits = ARDLimits.standard
        limits.cursorShapesKept = 2
        let decoder = decoder(limits: limits)
        let header = RectHeader(x: 0, y: 0, width: 1, height: 1, encoding: 1104)
        for number in UInt32(1)...3 {
            _ = decoder.decode(unit(header, shape(number, [1, 1, 1, 0, 255], begins: true)))
        }
        let back = RectHeader(x: 0, y: 0, width: 0, height: 0, encoding: 1104)
        XCTAssertEqual(try cursors(decoder.decode(unit(back, [0, 0, 0, 1, 0, 0, 0, 0]))), [])
        XCTAssertEqual(try cursors(decoder.decode(unit(back, [0, 0, 0, 3, 0, 0, 0, 0]))).count, 1)
    }

    // MARK: The clipboard

    private func pasteboard(_ bytes: [UInt8]) -> ExtensionUnit {
        ExtensionUnit(kind: .message(31), bytes: Chunk(Data(bytes), ledger: ledger).whole)
    }

    private func texts(_ result: Result<[ExtensionOutput], RFBFailure>) throws -> [String] {
        try result.get().compactMap { if case .clipboard(let text) = $0 { return text } else { return nil } }
    }

    func testVectorS14GivesTheTextOfTheSecondItemOnceAndS15NoItems() throws {
        let decoder = decoder()
        let s14 = try Notes.vector("S14")
        XCTAssertEqual(try texts(decoder.decode(pasteboard(s14))), ["héllo ✓"])
        XCTAssertEqual(try texts(decoder.decode(pasteboard(s14))), [], "the same text again")
        let empty = decoder.decode(pasteboard(try Notes.vector("S15")))
        XCTAssertEqual(try texts(empty), [])
    }

    func testWhatIsTooLargeIsDroppedAndTheSessionGoesOn() throws {
        var large = try Notes.vector("S14")
        large.replaceSubrange(8..<12, with: [1, 0, 0, 1])
        XCTAssertTrue(try notes(decoder().decode(pasteboard(large))).contains("clipboard.dropped 16777217 bytes once decompressed"))
        var cut = try Notes.vector("S14")
        cut.replaceSubrange(12..<16, with: [0, 0x20, 0, 0])
        XCTAssertTrue(try notes(decoder().decode(pasteboard(cut))).contains("clipboard.dropped 2097152 compressed bytes"))
        var limits = ARDLimits.standard
        limits.clipboardTextBytes = 9
        let long = decoder(limits: limits).decode(pasteboard(try Notes.vector("S14")))
        XCTAssertEqual(try texts(long), [])
        XCTAssertTrue(try notes(long).contains("clipboard.dropped a text of 10 bytes"))
    }

    func testTheListsBoundsDropTheClipboardAndUTF16IsTheSecondChoice() {
        func be32(_ value: Int) -> [UInt8] { [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) } }
        let name = PasteboardReader.utf16Type
        let item = be32(name.count) + name + be32(0) + be32(0) + be32(4) + [0, 0x68, 0, 0x69]
        XCTAssertEqual(try PasteboardReader.text(be32(1) + item, limits: .standard).get(), "hi")
        var limits = ARDLimits.standard
        limits.pasteboardOtherNames = 0
        let named = be32(name.count) + name + be32(0) + be32(1) + be32(1) + [0x6b] + be32(0) + be32(0)
        XCTAssertEqual(PasteboardReader.text(be32(1) + named, limits: limits),
                       .failure(PasteboardDropped(detail: "item 0: 1 other names")))
        XCTAssertEqual(PasteboardReader.text(be32(1) + be32(500), limits: .standard),
                       .failure(PasteboardDropped(detail: "item 0: its name")))
    }

    func testThePointersPlaceIsItsHeader() throws {
        let place = RectHeader(x: 180, y: 389, width: 0, height: 0, encoding: 1100)
        let outputs = try decoder().decode(unit(place, [])).get()
        guard case .pointer(let x, let y)? = outputs.first else { return XCTFail("\(outputs)") }
        XCTAssertEqual([x, y], [180, 389])
    }
}
