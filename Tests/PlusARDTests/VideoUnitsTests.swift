import Foundation
import XCTest
@testable import PlusARD

/// The three payload shapes as Apple has them (docs/protocol/ard.md 23.2)
/// against the vectors of 34.9, and their limits (32.4, row 64).
final class VideoUnitsTests: XCTestCase {
    private var vectors: [String: [UInt8]] = [:]
    /// Two header bytes for the vectors that write `H0 H1`.
    private let one: [UInt8] = [0x02, 0x01]
    private let several: [UInt8] = [0x60, 0x01]

    override func setUpWithError() throws {
        vectors = try Notes.vectors(after: "### 34.9")
    }

    private func vector(_ name: String) throws -> [UInt8] {
        try XCTUnwrap(vectors[name], name)
    }

    private func read(_ content: [UInt8], _ reader: inout VideoUnitReader) -> Result<[VideoUnit], VideoUnitRefusal> {
        content.withUnsafeBytes { raw in
            Result { () throws(VideoUnitRefusal) in try reader.read(raw) }
        }
    }

    private func read(_ content: [UInt8]) -> Result<[VideoUnit], VideoUnitRefusal> {
        var reader = VideoUnitReader()
        return read(content, &reader)
    }

    /// The lines of 34.9 that are written with `H0 H1`: the notes' own text,
    /// so that a byte changed there fails here.
    func testTheShapesOfTheNotes() throws {
        let text = try Notes.text()
        func line(_ rest: String) -> [UInt8] {
            XCTAssertTrue(text.contains("H0 H1 " + rest), rest)
            return Notes.hexPairs(Substring(rest))
        }
        XCTAssertEqual(read(one + line("00 2a 11 22 33 ")),
                       .success([VideoUnit(bytes: one + [0x11, 0x22, 0x33], number: 42)]))
        XCTAssertEqual(read(several + line("00 2a 00 03 aa bb cc 00 02 dd ee ")),
                       .success([VideoUnit(bytes: [0xaa, 0xbb, 0xcc], number: 42),
                                 VideoUnit(bytes: [0xdd, 0xee], number: 42)]))
        XCTAssertEqual(read(one + line("00 2a ")), .failure(.empty))
        XCTAssertEqual(read(several + line("00 2a 00 00 ")), .failure(.length))
        XCTAssertEqual(read(several + line("00 2a 00 04 aa bb cc ")), .failure(.length))
        XCTAssertEqual(read(several + line("00 2a 00 02 dd ee 00 ")), .failure(.length))
    }

    func testAUnitInThreePieces() throws {
        var reader = VideoUnitReader()
        XCTAssertEqual(read(try vector("first piece"), &reader), .success([]))
        XCTAssertTrue(reader.isOpen)
        XCTAssertEqual(reader.openBytes, 4)
        XCTAssertEqual(read(try vector("middle piece"), &reader), .success([]))
        XCTAssertEqual(read(try vector("last piece"), &reader),
                       .success([VideoUnit(bytes: try vector("joined"), number: 42)]))
        XCTAssertFalse(reader.isOpen)
        XCTAssertEqual(reader.openBytes, 0)
    }

    func testAUnitInOnePiece() throws {
        XCTAssertEqual(read(try vector("only piece")), .success([VideoUnit(bytes: try vector("its unit"), number: 42)]))
    }

    /// The top bit, the layer and the level come from the packet's header,
    /// the type from the fragment byte.
    func testTheRebuiltHeader() {
        // 1, type 49, layer 63, level 7; the unit has type 21.
        let packet: [UInt8] = [0xe3, 0xff, 0xc0 | 21, 0, 1, 0x99]
        XCTAssertEqual(read(packet), .success([VideoUnit(bytes: [0xab, 0xff, 0x99], number: 1)]))
    }

    func testPiecesThatAreRefused() throws {
        XCTAssertEqual(read(try vector("refuse empty")), .failure(.empty))
        XCTAssertEqual(read(try vector("refuse short")), .failure(.short))
        XCTAssertEqual(read(try vector("refuse nested")), .failure(.nested))
        // No beginning.
        XCTAssertEqual(read(try vector("middle piece")), .failure(.pieces))
        XCTAssertEqual(read(try vector("last piece")), .failure(.pieces))
    }

    /// What does not continue the open unit ends it, and is refused itself:
    /// its strip is broken either way.
    func testAnOpenUnitThatIsNotContinued() throws {
        for other in [try vector("first piece"), one + [0, 43, 1], several + [0, 43, 0, 2, 2, 1],
                      [0x62, 0x01, 0x01, 0, 42, 5]] {
            var reader = VideoUnitReader()
            XCTAssertEqual(read(try vector("first piece"), &reader), .success([]))
            XCTAssertEqual(read(other, &reader), .failure(.pieces))
            XCTAssertFalse(reader.isOpen)
            XCTAssertEqual(read(try vector("last piece"), &reader), .failure(.pieces))
        }
    }

    /// Whether a later piece repeats the number is not compared (23.2).
    func testTheNumberIsThatOfTheFirstPiece() throws {
        var reader = VideoUnitReader()
        _ = read(try vector("first piece"), &reader)
        var last = try vector("last piece")
        last[4] = 99
        XCTAssertEqual(read(last, &reader),
                       .success([VideoUnit(bytes: [0x26, 0x01, 0x11, 0x22, 0x44, 0x55], number: 42)]))
    }

    func testContentTooShortForItsShape() {
        for content in [[], [0x02], [0x02, 0x01], [0x02, 0x01, 0], [0x60, 0x01, 0], [0x62, 0x01, 0x93, 0]] as [[UInt8]] {
            XCTAssertEqual(read(content), .failure(.short), "\(content)")
        }
        XCTAssertEqual(read(several + [0, 42]), .failure(.empty))
        XCTAssertEqual(read(several + [0, 42, 0]), .failure(.length))
        // Shorter than its own header.
        XCTAssertEqual(read(several + [0, 42, 0, 1, 2]), .failure(.length))
    }

    func testAPacketInsideAPacketIsRefused() {
        XCTAssertEqual(read(several + [0, 42, 0, 3, 0x60, 0x01, 0]), .failure(.nested))
        XCTAssertEqual(read(several + [0, 42, 0, 3, 0x62, 0x01, 0]), .failure(.nested))
    }

    /// Types 50 to 63 are no units: dropped, and no fault (23.2, item 4),
    /// whatever is in them.
    func testWhatIsNoUnitIsDropped() throws {
        for type in 50..<64 as Range<UInt8> {
            for content in [[], [1], [1, 0], [1, 0, 42], [1, 0, 42, 7]] as [[UInt8]] {
                XCTAssertEqual(read([type << 1] + content), .success([]), "\(type) \(content)")
            }
        }
        // Nor do they end the unit they stand in.
        var reader = VideoUnitReader()
        XCTAssertEqual(read(try vector("first piece"), &reader), .success([]))
        XCTAssertEqual(read([50 << 1, 1, 0], &reader), .success([]))
        XCTAssertEqual(read(try vector("last piece"), &reader),
                       .success([VideoUnit(bytes: [0x26, 0x01, 0x11, 0x22, 0x44, 0x55], number: 42)]))
        XCTAssertEqual(read(several + [0, 42, 0, 2, 50 << 1, 1, 0, 2, 0x02, 0x01]),
                       .success([VideoUnit(bytes: [0x02, 0x01], number: 42)]))
        XCTAssertEqual(read([0x62, 0x01, 0xc0 | 51, 0, 42, 7]), .success([]))
    }

    func testTheKindsOfUnits() {
        func unit(_ type: UInt8) -> VideoUnit { VideoUnit(bytes: [type << 1, 1], number: 0) }
        for type in 0..<64 as Range<UInt8> {
            XCTAssertEqual(unit(type).type, type)
            XCTAssertEqual(unit(type).isPicture, type < 32)
            XCTAssertEqual(unit(type).isKey, (16...23).contains(type))
            XCTAssertEqual(unit(type).isParameterSet, (32...34).contains(type))
        }
        // The top bit and the layer do not reach the type.
        XCTAssertEqual(VideoUnit(bytes: [0x81 | 19 << 1, 0xff], number: 0).type, 19)
    }

    /// In all three shapes, and without reading more than the head.
    func testWhatBelongsToAKeyPicture() {
        func isOfKeyPicture(_ content: [UInt8]) -> Bool {
            content.withUnsafeBytes { VideoUnitReader.isOfKeyPicture($0) }
        }
        for type in 0..<48 as Range<UInt8> {
            let expected = (16...23).contains(type) || (32...34).contains(type)
            XCTAssertEqual(isOfKeyPicture([type << 1, 1, 0, 9, 0x80]), expected, "\(type)")
            // The first piece, one in the middle, and the last one.
            for edge in [0x80, 0, 0x40] as [UInt8] {
                XCTAssertEqual(isOfKeyPicture([49 << 1, 1, edge | type, 0, 9]), expected, "\(type)")
            }
            XCTAssertEqual(isOfKeyPicture([48 << 1, 1, 0, 9, 0, 3, type << 1, 1, 5]), expected, "\(type)")
        }
        for short in [[], [98], [98, 1], [96, 1, 0, 9, 0, 3], [100, 1, 0]] as [[UInt8]] {
            XCTAssertFalse(isOfKeyPicture(short), "\(short)")
        }
    }

    func testTheNumberWithoutReadingTheRest() throws {
        func number(_ content: [UInt8]) -> UInt16? { content.withUnsafeBytes { VideoUnitReader.number(of: $0) } }
        XCTAssertEqual(number(try vector("middle piece")), 42)
        XCTAssertEqual(number(try vector("refuse empty")), 42)
        XCTAssertNil(number(try vector("refuse short")))
        XCTAssertEqual(number(one + [0xab, 0xcd]), 0xabcd)
        XCTAssertNil(number(one + [0xab]))
        XCTAssertNil(number([]))
    }

    /// Row 64: the byte that would go beyond is never stored.
    func testAUnitThatGrowsTooLarge() {
        var limits = ARDLimits.standard
        limits.videoUnitBytes = 10
        var reader = VideoUnitReader(limits: limits)
        let piece = [UInt8](repeating: 7, count: 4)
        XCTAssertEqual(read([0x62, 0x01, 0x81, 0, 1] + piece, &reader), .success([]))
        XCTAssertEqual(read([0x62, 0x01, 0x01, 0, 1] + piece, &reader), .success([]))
        XCTAssertEqual(reader.openBytes, 10)
        XCTAssertEqual(read([0x62, 0x01, 0x01, 0, 1, 7], &reader), .failure(.tooLarge))
        XCTAssertFalse(reader.isOpen)
        XCTAssertEqual(reader.openBytes, 0)
    }

    func testAbandon() throws {
        var reader = VideoUnitReader()
        _ = read(try vector("first piece"), &reader)
        reader.abandon()
        XCTAssertFalse(reader.isOpen)
        XCTAssertEqual(read(try vector("last piece"), &reader), .failure(.pieces))
    }
}
