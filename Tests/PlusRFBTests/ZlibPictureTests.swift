import Foundation
import RemoteCore
import XCTest
@testable import PlusRFB

/// The zlib picture (docs/protocol/rfb.md 7.9): the worked example and its
/// refusals through the decoder, and the framer with a dialect that reads
/// it.
final class ZlibPictureTests: DecoderTestCase {
    private static let encoding: Int32 = 6
    private static let pixels = "00 00 ff 00  00 ff 00 00  ff 00 00 00  ff ff ff 00"
    private static let a = hex("78 01  00 10 00 ef ff  \(pixels)  00 00 00 ff ff")
    private static let b = hex("00 0c 00 f3 ff  00 00 00 00  80 80 80 00  ff ff ff 00  00 00 00 ff ff")

    private func header(_ x: Int, _ y: Int, _ width: Int, _ height: Int) -> RectHeader {
        RectHeader(x: x, y: y, width: width, height: height, encoding: Self.encoding)
    }

    /// One rectangle, its compressed bytes fed one at a time.
    private func decode(_ decoder: inout RectangleDecoder, _ header: RectHeader, _ data: [UInt8],
                        on framebuffer: RFBFramebuffer) throws {
        try decoder.begin(header, .zlib(compressed: data.count), on: framebuffer)
        for byte in data { try [byte].withUnsafeBytes { try decoder.feed($0) } }
        XCTAssertEqual(try decoder.finish(), .pixels(header.rect))
    }

    func testTwoPicturesOnOneStream() throws {
        for (first, second) in [(Self.a, Self.b),
                                (hex("78 9c 62 60 f8 cf 00 45 0c ff ff ff 67 00 00 00 00 ff ff"),
                                 hex("02 81 86 86 06 30 1b 00 00 00 ff ff"))] {
            let guarded = try makeCanvas(width: 4, height: 3)
            var decoder = try RectangleDecoder(format: .bits32)
            try decode(&decoder, header(0, 0, 2, 2), first, on: guarded.framebuffer)
            try decode(&decoder, header(1, 2, 3, 1), second, on: guarded.framebuffer)
            guarded.framebuffer.endWriting()
            XCTAssertEqual([guarded.pixel(0, 0), guarded.pixel(1, 0), guarded.pixel(0, 1), guarded.pixel(1, 1)],
                           [0xffff_0000, 0xff00_ff00, 0xff00_00ff, 0xffff_ffff])
            XCTAssertEqual([guarded.pixel(1, 2), guarded.pixel(2, 2), guarded.pixel(3, 2)],
                           [0xff00_0000, 0xff80_8080, 0xffff_ffff])
            guarded.assertUnchanged(outside: [PixelRect(x: 0, y: 0, width: 2, height: 2),
                                              PixelRect(x: 1, y: 2, width: 3, height: 1)])
        }
    }

    /// The refusals of the worked example's table.
    func testWhatIsRefused() throws {
        let short = hex("78 01  00 0c 00 f3 ff  00 00 ff 00  00 ff 00 00  ff 00 00 00  00 00 00 ff ff")
        let long = hex("78 01  00 14 00 eb ff  \(Self.pixels)  00 00 00 00  00 00 00 ff ff")
        let final = hex("78 01  01 10 00 ef ff  \(Self.pixels)  29 e6 05 fb")
        for (name, header, data) in [("B alone", header(1, 2, 3, 1), Self.b), ("short", header(0, 0, 2, 2), short),
                                     ("long", header(0, 0, 2, 2), long), ("final", header(0, 0, 2, 2), final)] {
            let guarded = try makeCanvas(width: 4, height: 3)
            var decoder = try RectangleDecoder(format: .bits32)
            let failure = thrownFailure {
                try decoder.begin(header, .zlib(compressed: data.count), on: guarded.framebuffer)
                try data.withUnsafeBytes { try decoder.feed($0) }
                _ = try decoder.finish()
            }
            guard case .protocolError? = failure else { return XCTFail("\(name): \(String(describing: failure))") }
            guarded.framebuffer.endWriting()
        }
    }

    func testAFramerWithTheShapeReadsItAsAPixelRectangle() throws {
        var dialect = FramerDialect()
        dialect.rectangles = [Self.encoding: .zlibPicture]
        let ledger = ChunkLedger()
        var framer = ServerMessageFramer(format: .bits32, size: RemotePixelSize(width: 4, height: 3),
                                         listed: ListedExtensions(encodings: []), ledger: ledger, dialect: dialect)
        let update = hex("00 00 00 01") + rectHeader(0, 0, 2, 2, Self.encoding) + hex("00 00 00 1c") + Self.a
        var seen: [Seen] = []
        try framer.consume(Chunk(Data(update), ledger: ledger).whole) { item throws(RFBFailure) in seen.append(Seen(item)) }
        XCTAssertEqual(seen, [.updateBegin, .rectBegin(header(0, 0, 2, 2), .zlib(compressed: 28)), .payload(Self.a),
                              .rectEnd, .updateEnd(byteCount: 48)])
    }

    func testTheFramerChecksThePlaceAndTheLength() {
        var dialect = FramerDialect()
        dialect.rectangles = [Self.encoding: .zlibPicture]
        let ledger = ChunkLedger()
        // 2 by 2: at most 8 * 4 + 1,024 bytes.
        for (bytes, name) in [(rectHeader(0, 0, 2, 2, Self.encoding) + hex("00 00 04 21"), "a length of 1,057"),
                              (rectHeader(3, 0, 2, 2, Self.encoding) + hex("00 00 00 1c"), "outside")] {
            var framer = ServerMessageFramer(format: .bits32, size: RemotePixelSize(width: 4, height: 3),
                                             listed: ListedExtensions(encodings: []), ledger: ledger, dialect: dialect)
            let update = hex("00 00 00 01") + bytes
            let failure = thrownFailure {
                try framer.consume(Chunk(Data(update), ledger: ledger).whole) { _ throws(RFBFailure) in }
            }
            guard case .protocolError? = failure else { return XCTFail("\(name): \(String(describing: failure))") }
        }
        XCTAssertEqual(RFBLimits.standard.zlibPictureLengthMaximum(width: 2, height: 2), 1_056)
    }

    func testPlusRFBDoesNotReadItWithoutTheShape() {
        let ledger = ChunkLedger()
        var framer = ServerMessageFramer(format: .bits32, size: RemotePixelSize(width: 4, height: 3),
                                         listed: ListedExtensions(encodings: [Self.encoding]), ledger: ledger)
        let update = hex("00 00 00 01") + rectHeader(0, 0, 2, 2, Self.encoding) + hex("00 00 00 1c") + Self.a
        let failure = thrownFailure {
            try framer.consume(Chunk(Data(update), ledger: ledger).whole) { _ throws(RFBFailure) in }
        }
        XCTAssertEqual(failure, .protocolError("unknown encoding 6, rectangle 0,0 2x2"))
    }
}
