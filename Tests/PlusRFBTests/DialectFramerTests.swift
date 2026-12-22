import Foundation
import RemoteCore
import XCTest
@testable import PlusRFB

/// The framer with a dialect of the tests' own, fed record by record: the
/// rules at record edges, units, skips, and the size a unit sets.
final class DialectFramerTests: XCTestCase {
    /// A dialect item as a test compares it.
    private enum Extra: Equatable {
        case unit(ExtensionKind, [UInt8])
        case skipped(ExtensionKind, Int)
        case desktopSize(Int, Int)
        case fullRequest
        case note(RecordNote)

        init(_ item: DialectItem) {
            switch item {
            case .extensionUnit(let unit): self = .unit(unit.kind, unit.bytes.withBytes { Array($0) })
            case .extensionSkipped(let kind, let bytes): self = .skipped(kind, bytes)
            case .desktopSize(let size): self = .desktopSize(size.width, size.height)
            case .fullRequestOwed: self = .fullRequest
            case .recordNote(let note): self = .note(note)
            }
        }
    }

    private enum Out: Equatable {
        case framed(Seen)
        case extra(Extra)
    }

    private static let layout: Int32 = 0x7001
    private static let skipped: Int32 = 0x7002
    private static let fixed: Int32 = 0x7003
    private static let empty: Int32 = 0x7004
    private static let desktopSize = RFBNumbers.PseudoEncoding.desktopSize

    private static func dialect() -> FramerDialect {
        var dialect = FramerDialect()
        dialect.recordBoundaries = true
        dialect.messages = [0x50: .lengthInHead(head: 4, at: 2, width: 2, maximum: 1_000, kept: 4),
                            0x51: .wholeRecord]
        dialect.rectangles = [
            layout: .lengthPrefixed(width: 2, head: 2, at: 0, bound: .field,
                                    delivery: .unit(maximum: 100, setsFramebufferSize: true)),
            skipped: .lengthPrefixed(width: 4, head: 4, at: 0,
                                     bound: .perPixel(factor: 8, slack: 16, sideMaximum: 64),
                                     delivery: .skip(fullRequestAfter: true)),
            fixed: .fixed(3, delivery: .unit(maximum: 10, setsFramebufferSize: false)),
            empty: .empty(delivery: .unit(maximum: 0, setsFramebufferSize: false)),
        ]
        dialect.framebufferSize = { raw in
            guard raw.count >= 6 else { return nil }
            return RemotePixelSize(width: Int(raw[2]) << 8 | Int(raw[3]), height: Int(raw[4]) << 8 | Int(raw[5]))
        }
        dialect.reportsEveryDesktopSize = true
        dialect.defersInitialSize = true
        dialect.unknownMessageRecordMaximum = 64
        dialect.skippedMessageMaximum = 2
        return dialect
    }

    private let ledger = ChunkLedger()
    private lazy var framer = ServerMessageFramer(
        format: .bits32, size: RemotePixelSize(width: 8, height: 8),
        listed: ListedExtensions(encodings: [RFBNumbers.Encoding.raw, Self.desktopSize]),
        ledger: ledger, dialect: Self.dialect())

    /// Feeds one record; what came out, or the failure.
    private func record(_ bytes: [UInt8]) -> Result<[Out], RFBFailure> {
        var out: [Out] = []
        let body = Chunk(Data(bytes), ledger: ledger).whole
        do throws(RFBFailure) {
            try framer.consumeRecord(body, emit: { item throws(RFBFailure) in out.append(.framed(Seen(item))) },
                                     extra: { item throws(RFBFailure) in out.append(.extra(Extra(item))) })
            return .success(out)
        } catch {
            return .failure(error)
        }
    }

    private static func update(_ count: Int) -> [UInt8] {
        [0, 0, UInt8(count >> 8), UInt8(count & 0xff)]
    }

    private static func header(_ x: Int, _ y: Int, _ width: Int, _ height: Int, _ encoding: Int32) -> RectHeader {
        RectHeader(x: x, y: y, width: width, height: height, encoding: encoding)
    }

    func testAMessageOfTheDialectIsOneUnitAndItsRestIsDropped() throws {
        let out = try record([0x50, 0, 0, 6, 1, 2, 3, 4, 5, 6]).get()
        XCTAssertEqual(out, [.extra(.unit(.message(0x50), [0x50, 0, 0, 6, 1, 2, 3, 4]))])
        XCTAssertTrue(framer.isBetweenMessages)
        XCTAssertEqual(framer.misalignedMessages, 0)
    }

    func testAMessageThatEndsBeforeItsRecordIsNotedAndNotASkip() throws {
        XCTAssertEqual(try record([2, 9, 9]).get(), [.extra(.note(.misaligned(type: 2, left: 2)))])
        XCTAssertEqual(framer.bells, 1)
        XCTAssertEqual(framer.misalignedMessages, 1)
        XCTAssertEqual(framer.skippedMessages, 0)
        // The next record begins a message as usual.
        XCTAssertEqual(try record([2]).get(), [])
        XCTAssertEqual(framer.bells, 2)
    }

    func testUnknownMessagesAreSkippedWithTheirRecordsUpToTheLimit() throws {
        XCTAssertEqual(try record([0x99, 1]).get(), [.extra(.note(.skipped(type: 0x99, size: 2)))])
        XCTAssertEqual(try record([0x98]).get(), [.extra(.note(.skipped(type: 0x98, size: 1)))])
        XCTAssertEqual(framer.skippedMessages, 2)
        guard case .failure(.protocolError) = record([0x97]) else { return XCTFail("the third skip ends the session") }
    }

    func testAnUnknownMessageInALongRecordEndsTheSession() {
        guard case .failure(.protocolError) = record([0x99] + Array(repeating: 0, count: 64)) else {
            return XCTFail("a record above the dialect's maximum")
        }
    }

    func testAMessageThatIsAWholeRecordIsOneUnitWithItsType() throws {
        XCTAssertEqual(try record([0x51, 1, 2, 3]).get(), [.extra(.unit(.message(0x51), [0x51, 1, 2, 3]))])
        XCTAssertEqual(try record([0x51]).get(), [.extra(.unit(.message(0x51), [0x51]))])
        // Far above what an unknown message may have (10.3 rule 1).
        let long = [0x51] + (0..<5_000).map { UInt8(truncatingIfNeeded: $0) }
        XCTAssertEqual(try record(long).get(), [.extra(.unit(.message(0x51), long))])
        XCTAssertEqual(framer.skippedMessages, 0)
        XCTAssertEqual(framer.misalignedMessages, 0)
        XCTAssertTrue(framer.isBetweenMessages)
        XCTAssertEqual(try record([2]).get(), [])
    }

    func testAMessageThatIsAWholeRecordNeverBeginsInsideOne() throws {
        // The bell before it leaves a rest, which is dropped as any other.
        XCTAssertEqual(try record([2, 0x51, 1]).get(), [.extra(.note(.misaligned(type: 2, left: 2)))])
        XCTAssertEqual(framer.assemblingBytes, 0)
    }

    func testAUnitThatNamesASizeResizesBeforeItIsHandedOn() throws {
        let layout = Self.header(0, 0, 0, 0, Self.layout)
        let raw = Self.header(0, 0, 1, 1, RFBNumbers.Encoding.raw)
        let bytes = Self.update(2) + rectHeader(0, 0, 0, 0, Self.layout) + [0, 4, 0, 16, 0, 12]
            + rectHeader(0, 0, 1, 1, RFBNumbers.Encoding.raw) + [1, 2, 3, 4]
        XCTAssertEqual(try record(bytes).get(), [
            .framed(.updateBegin),
            .framed(.resize(width: 16, height: 12, .layout)),
            .extra(.unit(.rectangle(layout), [0, 4, 0, 16, 0, 12])),
            .framed(.rectBegin(raw, .raw(bytes: 4))), .framed(.payload([1, 2, 3, 4])), .framed(.rectEnd),
            .framed(.updateEnd(byteCount: 38)),
        ])
        XCTAssertEqual(framer.size, RemotePixelSize(width: 16, height: 12))
    }

    func testWithoutAUnitServerInitsSizeComesBeforeTheFirstPixels() throws {
        let raw = Self.header(0, 0, 1, 1, RFBNumbers.Encoding.raw)
        let bytes = Self.update(1) + rectHeader(0, 0, 1, 1, RFBNumbers.Encoding.raw) + [1, 2, 3, 4]
        let out = try record(bytes).get()
        XCTAssertEqual(Array(out.prefix(3)), [.framed(.updateBegin), .framed(.resize(width: 8, height: 8, .initial)),
                                              .framed(.rectBegin(raw, .raw(bytes: 4)))])
        // Once only.
        let again = try record(bytes).get()
        XCTAssertFalse(again.contains(.framed(.resize(width: 8, height: 8, .initial))))
    }

    func testEveryDesktopSizeIsReportedAndOnlyANewOneResizes() throws {
        let same = Self.update(1) + rectHeader(0, 0, 8, 8, Self.desktopSize)
        XCTAssertEqual(try record(same).get(), [.framed(.updateBegin), .extra(.desktopSize(8, 8)),
                                                .framed(.updateEnd(byteCount: 16))])
        let new = Self.update(1) + rectHeader(0, 0, 9, 7, Self.desktopSize)
        XCTAssertEqual(try record(new).get(), [.framed(.updateBegin), .framed(.resize(width: 9, height: 7, .desktopSize)),
                                               .extra(.desktopSize(9, 7)), .framed(.updateEnd(byteCount: 16))])
    }

    func testSkippedFixedAndEmptyRectanglesKeepTheUpdateInStep() throws {
        let skipped = Self.header(0, 0, 2, 2, Self.skipped)
        let empty = Self.header(3, 4, 0, 0, Self.empty)
        let fixed = Self.header(0, 0, 0, 0, Self.fixed)
        let bytes = Self.update(3) + rectHeader(0, 0, 2, 2, Self.skipped) + [0, 0, 0, 5, 9, 9, 9, 9, 9]
            + rectHeader(3, 4, 0, 0, Self.empty) + rectHeader(0, 0, 0, 0, Self.fixed) + [7, 8, 9]
        XCTAssertEqual(try record(bytes).get(), [
            .framed(.updateBegin),
            .extra(.skipped(.rectangle(skipped), 9)), .extra(.fullRequest),
            .extra(.unit(.rectangle(empty), [])),
            .extra(.unit(.rectangle(fixed), [7, 8, 9])),
            .framed(.updateEnd(byteCount: 4 + 12 + 9 + 12 + 12 + 3)),
        ])
    }

    func testARectangleAboveItsBoundEndsTheSession() {
        let long = Self.update(1) + rectHeader(0, 0, 2, 2, Self.skipped) + [0, 0, 0, 49]
        guard case .failure(.protocolError) = record(long) else { return XCTFail("49 is above 2 by 2 by 8 and 16") }
    }

    func testARectangleWithASideAboveItsBoundEndsTheSession() {
        let wide = Self.update(1) + rectHeader(0, 0, 65, 1, Self.skipped) + [0, 0, 0, 1]
        guard case .failure(.protocolError) = record(wide) else { return XCTFail("65 is above 64") }
    }

    /// A number that is read only while it is listed (ard.md 10.3), by the
    /// newest list: before it, and after one without it, it is unknown. The
    /// others are read whatever the list.
    func testANumberThatHasToBeListedIsUnknownUntilThen() throws {
        var dialect = Self.dialect()
        dialect.onlyWhenListed = [Self.fixed]
        let list = [RFBNumbers.Encoding.raw, Self.desktopSize]
        framer = ServerMessageFramer(format: .bits32, size: RemotePixelSize(width: 8, height: 8),
                                     listed: ListedExtensions(encodings: list), ledger: ledger, dialect: dialect)
        let bytes = Self.update(1) + rectHeader(0, 0, 1, 1, Self.fixed) + [1, 2, 3]
        let header = Self.header(0, 0, 1, 1, Self.fixed)
        let dropped: [Out] = [.framed(.updateBegin), .extra(.note(.unknownEncoding(header))),
                              .framed(.updateEnd(byteCount: 16)), .extra(.fullRequest)]
        XCTAssertEqual(try record(bytes).get(), dropped)
        framer.listed = ListedExtensions(encodings: [Self.fixed] + list)
        XCTAssertTrue(try record(bytes).get().contains(.extra(.unit(.rectangle(header), [1, 2, 3]))))
        framer.listed = ListedExtensions(encodings: list)
        XCTAssertEqual(try record(bytes).get(), dropped)
        let empty = Self.header(1, 2, 0, 0, Self.empty)
        XCTAssertTrue(try record(Self.update(1) + rectHeader(1, 2, 0, 0, Self.empty)).get()
            .contains(.extra(.unit(.rectangle(empty), []))))
    }

    func testAnUnknownEncodingDropsTheRestOfItsRecordAndOwesAFullRequest() throws {
        let unknown = Self.header(0, 0, 1, 1, 0x7777)
        let bytes = Self.update(2) + rectHeader(0, 0, 1, 1, 0x7777) + [1, 2, 3, 4]
        XCTAssertEqual(try record(bytes).get(), [
            .framed(.updateBegin), .extra(.note(.unknownEncoding(unknown))),
            .framed(.updateEnd(byteCount: 16)), .extra(.fullRequest),
        ])
        XCTAssertTrue(framer.isBetweenMessages)
        // The next record must begin with a type the framer knows.
        guard case .failure(.protocolError) = record([0x99]) else { return XCTFail("no skip right after a dropped update") }
    }

    func testAfterADroppedUpdateAKnownTypeGoesOn() throws {
        _ = try record(Self.update(1) + rectHeader(0, 0, 1, 1, 0x7777)).get()
        XCTAssertEqual(try record([2]).get(), [])
        XCTAssertEqual(try record([0x99]).get(), [.extra(.note(.skipped(type: 0x99, size: 1)))])
    }

    func testAnUnknownEncodingInAnUpdateOfAnEarlierRecordEndsTheSession() throws {
        XCTAssertEqual(try record(Self.update(1)).get(), [.framed(.updateBegin)])
        guard case .failure(.protocolError) = record(rectHeader(0, 0, 1, 1, 0x7777)) else {
            return XCTFail("the update began in an earlier record")
        }
    }

    func testAnUpdateRunsOnOverSeveralRecords() throws {
        let raw = Self.header(0, 0, 2, 1, RFBNumbers.Encoding.raw)
        let bytes = Self.update(1) + rectHeader(0, 0, 2, 1, RFBNumbers.Encoding.raw) + [1, 2, 3, 4, 5, 6, 7, 8]
        var out: [Out] = []
        for range in [0..<3, 3..<17, 17..<24] { out += try record(Array(bytes[range])).get() }
        XCTAssertEqual(out.first, .framed(.updateBegin))
        XCTAssertTrue(out.contains(.framed(.rectBegin(raw, .raw(bytes: 8)))))
        XCTAssertEqual(out.last, .framed(.updateEnd(byteCount: 24)))
        XCTAssertEqual(framer.misalignedMessages, 0)
    }

    /// Found by the fuzz target `framer-records` (1:12369, 1:65824,
    /// 1:72932): a cut text runs on over records and is put together up to
    /// its own limit, never a unit's, whatever length it names.
    func testACutTextOverSeveralRecordsIsPutTogetherUpToItsOwnLimit() throws {
        var limits = RFBLimits.standard
        limits.cutTextKeptBytes = 2_000
        framer = ServerMessageFramer(format: .bits32, size: RemotePixelSize(width: 8, height: 8),
                                     listed: ListedExtensions(encodings: []), limits: limits,
                                     ledger: ledger, dialect: Self.dialect())
        // The largest length the message can name: 2,147,483,647.
        XCTAssertEqual(try record([3, 0, 0, 0, 0x7f, 0xff, 0xff, 0xff]).get(), [])
        let piece = Array(repeating: UInt8(0x61), count: 700)
        XCTAssertEqual(try record(piece).get(), [])
        XCTAssertEqual(try record(piece).get(), [])
        XCTAssertEqual(framer.assemblingBytes, 1_400, "above the dialect's largest unit, 1,004 bytes")
        XCTAssertEqual(try record(piece).get(),
                       [.framed(.cutText(Array(repeating: 0x61, count: 2_000), truncated: true))])
        for _ in 0..<20 {
            XCTAssertEqual(try record(piece).get(), [])
            XCTAssertEqual(framer.assemblingBytes, 0, "the rest is dropped as it comes")
        }
    }

    func testEachKindOfFramerIsFedOneWayOnly() {
        let body = Chunk(Data([2]), ledger: ledger).whole
        var records = framer
        XCTAssertThrowsError(try records.consume(body) { _ throws(RFBFailure) in })
        var plain = ServerMessageFramer(format: .bits32, size: RemotePixelSize(width: 8, height: 8),
                                        listed: ListedExtensions(encodings: []), ledger: ledger)
        XCTAssertThrowsError(try plain.consumeRecord(body, emit: { _ throws(RFBFailure) in },
                                                     extra: { _ throws(RFBFailure) in }))
    }
}
