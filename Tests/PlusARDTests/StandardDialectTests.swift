import Foundation
import RemoteCore
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// The Standard dialect in PlusRFB's framer, record by record, and the
/// readers of the layout and the extras, against the vectors of
/// docs/protocol/ard.md 34.6 read from the notes at run time.
final class StandardDialectTests: XCTestCase {
    /// What the framer handed on, as a test compares it.
    private enum Out: Equatable {
        case resize(Int, Int, ResizeCause)
        case unit(ExtensionKind, Int)
        case skipped(ExtensionKind, Int)
        case desktopSize(Int, Int)
        case fullRequest
        case note(RecordNote)
        case other
    }

    private let ledger = ChunkLedger()
    private var units: [[UInt8]] = []

    private func framer(_ clipboard: PlusARDConfiguration.Clipboard = .off,
                        size: RemotePixelSize = RemotePixelSize(width: 64, height: 48),
                        listed: [Int32] = ARDNumbers.standardEncodings) -> ServerMessageFramer {
        let dialect = StandardDialect.make(limits: .standard, rfbLimits: .standard, clipboard: clipboard)
        return ServerMessageFramer(format: .bits32, size: size,
                                   listed: ListedExtensions(encodings: listed),
                                   ledger: ledger, dialect: dialect)
    }

    private func record(_ framer: inout ServerMessageFramer, _ bytes: [UInt8]) -> Result<[Out], RFBFailure> {
        var out: [Out] = []
        var kept: [[UInt8]] = []
        let body = Chunk(Data(bytes), ledger: ledger).whole
        do throws(RFBFailure) {
            try framer.consumeRecord(body, emit: { item throws(RFBFailure) in
                if case .resize(let size, let cause) = item {
                    out.append(.resize(size.width, size.height, cause))
                } else if case .updateBegin = item {
                } else if case .updateEnd = item {
                } else {
                    out.append(.other)
                }
            }, extra: { item throws(RFBFailure) in
                switch item {
                case .extensionUnit(let unit):
                    kept.append(unit.bytes.withBytes { Array($0) })
                    out.append(.unit(unit.kind, unit.bytes.count))
                case .extensionSkipped(let kind, let bytes): out.append(.skipped(kind, bytes))
                case .desktopSize(let size): out.append(.desktopSize(size.width, size.height))
                case .fullRequestOwed: out.append(.fullRequest)
                case .recordNote(let note): out.append(.note(note))
                }
            })
            units += kept
            return .success(out)
        } catch {
            return .failure(error)
        }
    }

    private static func update(_ rectangles: [UInt8]..., count: Int? = nil) -> [UInt8] {
        let number = count ?? rectangles.count
        return [0, 0, UInt8(number >> 8), UInt8(number & 0xff)] + rectangles.flatMap { $0 }
    }

    private static func header(_ x: Int, _ y: Int, _ width: Int, _ height: Int, _ encoding: Int32) -> [UInt8] {
        let numbers = [x, y, width, height].flatMap { [UInt8($0 >> 8 & 0xff), UInt8($0 & 0xff)] }
        let value = UInt32(bitPattern: encoding)
        return numbers + [UInt8(value >> 24), UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)]
    }

    private static func rect(_ encoding: Int32) -> RectHeader {
        RectHeader(x: 0, y: 0, width: 0, height: 0, encoding: encoding)
    }

    // MARK: The layout

    func testVectorS7IsReadAsTheNotesSay() throws {
        let vector = try Notes.vector("S7")
        XCTAssertEqual(vector.count, 146)
        let unit = Array(vector[12...])
        let layout = try XCTUnwrap(unit.withUnsafeBytes { LayoutReader.read($0, limits: .standard) })
        XCTAssertEqual(layout.version, 5)
        XCTAssertEqual(layout.pixelSize, RemotePixelSize(width: 2560, height: 1600))
        XCTAssertEqual(layout.logicalSize, RemotePixelSize(width: 1280, height: 800))
        XCTAssertEqual(layout.current, 2_773_443)
        XCTAssertEqual(layout.flags, 0x0200_0000)
        XCTAssertEqual(layout.displays.count, 2)
        XCTAssertEqual(layout.displays[0].scale, 2)
        XCTAssertEqual(layout.displays[0].hostScale, 1)
        XCTAssertEqual(layout.displays[0].pixelPlace, [0, 0, 1600, 2560])
        XCTAssertEqual(layout.displays[1].place, [0, 1280, 768, 1024])
        XCTAssertEqual(layout.main?.id, 2_773_443)
        XCTAssertEqual(layout.remoteDisplays, [
            RemoteDisplay(id: 2_773_443, isMain: true, pixelSize: RemotePixelSize(width: 2560, height: 1600)),
            RemoteDisplay(id: 2_773_444, isMain: false, pixelSize: RemotePixelSize(width: 1024, height: 768)),
        ])
    }

    func testAShortLayoutIsDroppedAndAnotherVersionKeepsItsSizesOnly() throws {
        let short: [UInt8] = [0, 9, 0, 5, 0, 1, 0, 1, 0, 1, 0, 1]
        XCTAssertNil(short.withUnsafeBytes { LayoutReader.read($0, limits: .standard) })
        XCTAssertNil(short.withUnsafeBytes { LayoutReader.pixelSize($0) })
        var other = Array(try Notes.vector("S7")[12...])
        other[3] = 6
        let layout = try XCTUnwrap(other.withUnsafeBytes { LayoutReader.read($0, limits: .standard) })
        XCTAssertEqual(layout.pixelSize, RemotePixelSize(width: 2560, height: 1600))
        XCTAssertEqual(layout.displays, [])
        XCTAssertNil(layout.current)
    }

    func testOnlySixteenDisplaysAreKeptAndUnevenBytesAreCounted() throws {
        let vector = Array(try Notes.vector("S7")[12...])
        let display = Array(vector[22..<78])
        var many = [UInt8](vector[0..<22]) + Array([[UInt8]](repeating: display, count: 18).joined()) + [1, 2, 3]
        let length = many.count - 2
        many[0] = UInt8(length >> 8)
        many[1] = UInt8(length & 0xff)
        let layout = try XCTUnwrap(many.withUnsafeBytes { LayoutReader.read($0, limits: .standard) })
        XCTAssertEqual(layout.displays.count, 16)
        XCTAssertEqual(layout.displaysDropped, 2)
        XCTAssertEqual(layout.unevenBytes, 3)
    }

    // MARK: The extras

    func testVectorsS10ToS12AreReadAsTheNotesSay() throws {
        let source = Array(try Notes.vector("S10")[12...])
        XCTAssertEqual(source.withUnsafeBytes { ExtrasReader.inputSource($0, nameKept: 1_024) },
                       InputSource(isProtected: true, name: "org.example.keys"))
        XCTAssertEqual(source.withUnsafeBytes { ExtrasReader.inputSource($0, nameKept: 3) }?.name, "org")
        let keysyms = Array(try Notes.vector("S11")[12...])
        XCTAssertEqual(keysyms.withUnsafeBytes { ExtrasReader.keysyms($0, kept: 16) }, [0x1000_a001, 0x1000_a002])
        XCTAssertEqual(keysyms.withUnsafeBytes { ExtrasReader.keysyms($0, kept: 1) }, [0x1000_a001])
        let model = Array(try Notes.vector("S12")[12...])
        XCTAssertEqual(model.withUnsafeBytes { ExtrasReader.model($0, nameKept: 256) }, HostModel(name: "Test1,1"))
    }

    func testAModelWhoseLengthsDisagreeAndAnOverlongNameAreDropped() throws {
        var model = Array(try Notes.vector("S12")[12...])
        model[13] += 1
        XCTAssertNil(model.withUnsafeBytes { ExtrasReader.model($0, nameKept: 256) })
        var source = Array(try Notes.vector("S10")[12...])
        source[9] += 1
        XCTAssertNil(source.withUnsafeBytes { ExtrasReader.inputSource($0, nameKept: 1_024) })
    }

    // MARK: In the framer

    /// 10.3 and 29.5: until 1010 is on the list it is an encoding like any
    /// other that nobody asked for, and from the list with it on it is read.
    func testAMediaAnnouncementIsUnknownUntilItIsListed() throws {
        var framer = framer()
        let header = Self.header(0, 0, 0, 0, 1010)
        let update = Self.update(header + [0, 2, 7, 7])
        XCTAssertEqual(try record(&framer, update).get(), [.note(.unknownEncoding(Self.rect(1010))), .fullRequest])
        XCTAssertEqual(units, [])
        framer.listed = ListedExtensions(encodings: ARDNumbers.videoEncodings)
        XCTAssertEqual(try record(&framer, update).get(), [.unit(.rectangle(Self.rect(1010)), 4)])
        XCTAssertEqual(units, [[0, 2, 7, 7]])
        framer.listed = ListedExtensions(encodings: ARDNumbers.standardEncodings)
        XCTAssertEqual(try record(&framer, update).get(), [.note(.unknownEncoding(Self.rect(1010))), .fullRequest])
    }

    func testAMediaAnnouncementIsAUnitBetweenRectangles() throws {
        XCTAssertFalse(ARDNumbers.standardEncodings.contains(1010))
        var framer = framer(listed: ARDNumbers.videoEncodings)
        let data: [UInt8] = [0, 5, 1, 2, 3, 4, 5]
        let out = try record(&framer, Self.update(Self.header(0, 0, 0, 0, 1010) + data)).get()
        // It owes no request, and the rectangle after it is found.
        XCTAssertEqual(out, [.unit(.rectangle(Self.rect(1010)), 7)])
        XCTAssertEqual(units.last, data)
        let empty = Self.header(0, 0, 0, 0, 1010) + [0, 0]
        let next = try record(&framer, Self.update(empty, Self.header(10, 20, 0, 0, 1100))).get()
        XCTAssertEqual(next, [.unit(.rectangle(Self.rect(1010)), 2),
                              .unit(.rectangle(RectHeader(x: 10, y: 20, width: 0, height: 0, encoding: 1100)), 0)])
    }

    func testAMediaAnnouncementOfTheLargestLengthRunsOverTwoRecords() throws {
        var framer = framer(listed: ARDNumbers.videoEncodings)
        let whole = Self.update(Self.header(0, 0, 0, 0, 1010) + [0xff, 0xff] + [UInt8](repeating: 7, count: 65_535))
        XCTAssertEqual(try record(&framer, Array(whole[..<40_000])).get(), [])
        XCTAssertEqual(try record(&framer, Array(whole[40_000...])).get(), [.unit(.rectangle(Self.rect(1010)), 65_537)])
        XCTAssertTrue(framer.isBetweenMessages)
    }

    func testALayoutSetsTheFramebufferBeforeItsUnit() throws {
        var framer = framer()
        let vector = try Notes.vector("S7")
        let out = try record(&framer, Self.update(vector)).get()
        let header = RectHeader(x: 0, y: 0, width: 0, height: 0, encoding: 1105)
        XCTAssertEqual(out, [.resize(2560, 1600, .layout), .unit(.rectangle(header), 134)])
        XCTAssertEqual(units.last, Array(vector[12...]))
    }

    func testALayoutBeyondRow22AnnouncesNoSizeAndStillArrives() throws {
        var framer = framer()
        var vector = try Notes.vector("S7")
        // 16,385 pixels wide.
        vector[12 + 8] = 0x40
        vector[12 + 9] = 0x01
        let out = try record(&framer, Self.update(vector)).get()
        XCTAssertEqual(out, [.unit(.rectangle(Self.rect(1105)), 134)])
    }

    func testTheExtrasAndTheCursorAreUnitsWhateverTheList() throws {
        var framer = framer()
        let s8 = try Notes.vector("S8")
        let s10 = try Notes.vector("S10")
        let out = try record(&framer, Self.update(s8, s10)).get()
        let cursor = RectHeader(x: 1, y: 1, width: 2, height: 2, encoding: 1104)
        XCTAssertEqual(out, [.unit(.rectangle(cursor), s8.count - 12), .unit(.rectangle(Self.rect(1109)), 26)])
    }

    func testACursorOfNoDataPassesWhateverItsHeaderSays() throws {
        var framer = framer()
        // Row 27: a side of 2,000 is ignored when n is 0.
        let back = Self.header(0, 0, 2_000, 2_000, 1104) + [0, 0, 7, 0xd1, 0, 0, 0, 0]
        let out = try record(&framer, Self.update(back)).get()
        let header = RectHeader(x: 0, y: 0, width: 2_000, height: 2_000, encoding: 1104)
        XCTAssertEqual(out, [.unit(.rectangle(header), 8)])
        var other = self.framer()
        let big = Self.header(0, 0, 2_000, 2_000, 1104) + [0, 0, 7, 0xd1, 0, 0, 0, 1, 0]
        guard case .failure = record(&other, Self.update(big)) else { return XCTFail("a side above 1,024 passed") }
    }

    func testThePointerPlaceIsAnEmptyUnit() throws {
        var framer = framer()
        let out = try record(&framer, Self.update(Self.header(10, 20, 0, 0, 1100))).get()
        XCTAssertEqual(out, [.unit(.rectangle(RectHeader(x: 10, y: 20, width: 0, height: 0, encoding: 1100)), 0)])
    }

    func testAnUnaskedAdaptiveTileIsSkippedAndOwesAFullRequest() throws {
        var framer = framer()
        let tiles = Self.header(0, 0, 16, 16, 1011) + [0, 0, 0, 3, 1, 2, 3]
        let out = try record(&framer, Self.update(tiles)).get()
        let header = RectHeader(x: 0, y: 0, width: 16, height: 16, encoding: 1011)
        XCTAssertEqual(out, [.skipped(.rectangle(header), 7), .fullRequest])
    }

    func testARectangle1101EndsItsRecordAndOwesAFullRequest() throws {
        var framer = framer()
        let unread = Self.header(0, 0, 4, 4, 1101) + [9, 9, 9, 9]
        let out = try record(&framer, Self.update(unread, count: 2)).get()
        let header = RectHeader(x: 0, y: 0, width: 4, height: 4, encoding: 1101)
        XCTAssertEqual(out, [.note(.unknownEncoding(header)), .fullRequest])
    }

    func testEveryDesktopSizeIsReportedTheSameSizeIncluded() throws {
        var framer = framer()
        let same = Self.header(0, 0, 64, 48, -223)
        XCTAssertEqual(try record(&framer, Self.update(same)).get(), [.desktopSize(64, 48)])
        XCTAssertEqual(try record(&framer, Self.update(same)).get(), [.desktopSize(64, 48)])
        let other = Self.header(0, 0, 32, 24, -223)
        XCTAssertEqual(try record(&framer, Self.update(other)).get(), [.resize(32, 24, .desktopSize), .desktopSize(32, 24)])
    }

    func testThePasteboardKeepsOnlyItsHeadWhenTheClipboardIsOff() throws {
        let s14 = try Notes.vector("S14")
        var off = framer(.off)
        XCTAssertEqual(try record(&off, s14).get(), [.unit(.message(31), 16)])
        var on = framer(.fromMac)
        XCTAssertEqual(try record(&on, s14).get(), [.unit(.message(31), s14.count)])
    }

    func testAMessage28IsOneUnitThatEndsWithItsRecordAndANoticeKeepsFourBytes() throws {
        var framer = framer()
        XCTAssertEqual(try record(&framer, [28, 1, 2, 3, 4, 5]).get(), [.unit(.message(28), 6)])
        XCTAssertEqual(units.last, [28, 1, 2, 3, 4, 5])
        XCTAssertTrue(framer.isBetweenMessages)
        let notice = try Notes.vector("S13")
        XCTAssertEqual(try record(&framer, notice).get(), [.unit(.message(20), 8)])
    }
}
