import CommonCrypto
import Foundation
import XCTest
@testable import PlusARD

/// The protection of media packets (docs/protocol/ard.md 22) against the
/// vectors of 34.8 and against `PacketMaker`, the tests' own second way of
/// computing everything; then what must be refused, and that a refused
/// packet leaves neither a changed byte nor a changed state behind.
final class PacketProtectionTests: XCTestCase {
    private static let source: UInt32 = 0x0bad_cafe
    private var vectors: [(label: String, bytes: [UInt8])] = []

    override func setUpWithError() throws {
        vectors = try Notes.vectorList(after: "### 34.8")
    }

    /// The bytes of the `index`th line with this label.
    private func vector(_ label: String, _ index: Int = 0) throws -> [UInt8] {
        let all = vectors.filter { $0.label == label }
        guard index < all.count else { throw Notes.Missing(what: "\(label) \(index)") }
        return all[index].bytes
    }

    // MARK: Helpers

    /// The fourth and the third key of 34.7.
    private static let down = Array(0xb0...0xdd) as [UInt8]
    private static let up = Array(0x80...0xad) as [UInt8]

    static func secret(_ bytes: [UInt8]) -> SecretBuffer {
        let buffer = SecretBuffer(count: bytes.count)
        for (index, byte) in bytes.enumerated() { buffer.pointer[index] = byte }
        return buffer
    }

    private func opener(sources: Int = 8, limits: ARDLimits = .standard) throws -> PacketOpener {
        try XCTUnwrap(PacketOpener(mediaKey: Self.secret(Self.down), sources: sources, limits: limits))
    }

    private let mac = PacketMaker(mediaKey: down)

    /// A sealer of a flow that has these numbers, or of a flow of its own.
    private func sealer(_ mediaKey: [UInt8], _ numbers: ReportNumbers? = nil) throws -> ReportSealer {
        try XCTUnwrap(ReportSealer(mediaKey: Self.secret(mediaKey), numbers: numbers ?? ReportNumbers(limits: .standard)))
    }

    /// One of the Mac's packets, whose content is its own place, so that a
    /// packet opened with a wrong count cannot look right.
    private func packet(_ place: UInt64, source: UInt32 = source) -> [UInt8] {
        mac.media(PacketMaker.header(source: source, sequence: UInt16(truncatingIfNeeded: place)),
                  PacketMaker.bytes(place, 8), rollover: UInt32(place >> 16))
    }

    /// Opens a copy of `bytes`. Says what is in it, or why not, and fails
    /// when a refused packet was changed.
    private func open(_ opener: PacketOpener, _ bytes: [UInt8], file: StaticString = #filePath,
                      line: UInt = #line) -> Result<[UInt8], PacketRefusal> {
        var copy = bytes
        switch copy.withUnsafeMutableBytes({ opener.media($0) }) {
        case .success(let opened):
            XCTAssertEqual(opened.content.upperBound, bytes.count - 10, file: file, line: line)
            let header = opened.content.lowerBound
            XCTAssertEqual(copy[..<header], bytes[..<header], file: file, line: line)
            return .success(Array(copy[opened.content]))
        case .failure(let refusal):
            XCTAssertEqual(copy, bytes, "a refused packet was changed", file: file, line: line)
            return .failure(refusal)
        }
    }

    private func openReport(_ opener: PacketOpener, _ bytes: [UInt8], file: StaticString = #filePath,
                            line: UInt = #line) -> Result<[UInt8], PacketRefusal> {
        var copy = bytes
        switch copy.withUnsafeMutableBytes({ opener.report($0) }) {
        case .success(let opened):
            XCTAssertEqual(opened.bytes, bytes.count - 14, file: file, line: line)
            return .success(Array(copy[..<opened.bytes]))
        case .failure(let refusal):
            XCTAssertEqual(copy, bytes, "a refused packet was changed", file: file, line: line)
            return .failure(refusal)
        }
    }

    /// Every place opens as itself.
    private func assertOpens(_ opener: PacketOpener, _ places: [UInt64], source: UInt32 = source,
                             file: StaticString = #filePath, line: UInt = #line) {
        for place in places {
            XCTAssertEqual(open(opener, packet(place, source: source)), .success(PacketMaker.bytes(place, 8)),
                           "place \(place)", file: file, line: line)
        }
    }

    // MARK: One packet, with the vectors' own keys

    private func vectorCipher() throws -> PacketCipher {
        try XCTUnwrap(PacketCipher(key: Self.secret(try vector("packet-key")),
                                   tagKey: Self.secret(try vector("tag-key")),
                                   salt: Self.secret(try vector("packet-salt"))))
    }

    private static let places: [(rollover: UInt32, sequence: UInt16)] = [(0, 1), (0, 65_535), (1, 0), (65_538, 772)]

    func testP1ToP4InBothDirections() throws {
        let cipher = try vectorCipher()
        let salt = try vector("packet-salt")
        for (index, place) in Self.places.enumerated() {
            let number = UInt64(place.rollover) << 16 | UInt64(place.sequence)
            let encrypted = try vector("encrypted", index)
            XCTAssertEqual(PacketMaker.block(salt: salt, source: [0x0b, 0xad, 0xca, 0xfe], number: number),
                           try vector("block", index), "P\(index + 1)")
            XCTAssertEqual(withUnsafeBytes(of: cipher.block(source: Self.source, number: number)) { Array($0) },
                           try vector("block", index), "P\(index + 1)")
            var bytes = try vector("plain")
            XCTAssertTrue(bytes.withUnsafeMutableBytes { cipher.crypt($0, source: Self.source, number: number) })
            XCTAssertEqual(bytes, encrypted, "P\(index + 1)")
            XCTAssertTrue(bytes.withUnsafeMutableBytes { cipher.crypt($0, source: Self.source, number: number) })
            XCTAssertEqual(bytes, try vector("plain"), "P\(index + 1)")

            let covered = try vector("readable") + encrypted
            let tag = try vector("tag", index)
            let count = PacketMaker.bytes(UInt64(place.rollover), 4)
            XCTAssertEqual(PacketMaker.hmac(try vector("tag-key"), covered + count).prefix(10), tag[...], "P\(index + 1)")
            XCTAssertTrue(matches(cipher, covered, tag, rollover: place.rollover), "P\(index + 1)")
        }
    }

    private func matches(_ cipher: PacketCipher, _ covered: [UInt8], _ tag: [UInt8], rollover: UInt32?) -> Bool {
        (covered + tag).withUnsafeBytes { raw in
            cipher.tagMatches(raw, coveredBytes: covered.count, rollover: rollover)
        }
    }

    func testTheTwoWrongTagsOfP3AndEveryChangedBitOfTheRightOne() throws {
        let cipher = try vectorCipher()
        let covered = try vector("readable") + (try vector("encrypted", 2))
        XCTAssertFalse(matches(cipher, covered, hex("96 ed d6 d0 39 87 2a 3e 92 62"), rollover: 1))
        XCTAssertFalse(matches(cipher, covered, hex("7c 14 21 ff 36 36 9d c8 bd 27"), rollover: 1))
        // They are what they are said to be: the count at 0, and no count.
        XCTAssertTrue(matches(cipher, covered, hex("96 ed d6 d0 39 87 2a 3e 92 62"), rollover: 0))
        XCTAssertTrue(matches(cipher, covered, hex("7c 14 21 ff 36 36 9d c8 bd 27"), rollover: nil))
        let tag = try vector("tag", 2)
        for bit in 0..<80 {
            var changed = tag
            changed[bit / 8] ^= UInt8(1 << (bit % 8))
            XCTAssertFalse(matches(cipher, covered, changed, rollover: 1), "bit \(bit)")
        }
    }

    // MARK: From the 46-byte key

    func testTheDerivedKeysOfTheNotesAndOfTheSecondWay() throws {
        for (name, mediaKey) in [("down", Self.down), ("up", Self.up)] {
            for label in ARDNumbers.MediaKeyLabel.allCases {
                let derived = try XCTUnwrap(PacketCipher.derive(label, from: Self.secret(mediaKey)))
                XCTAssertEqual(derived.bytes, try vector("\(name) \(label.rawValue)"), "\(name) \(label)")
            }
        }
        var random = SplitMix64Local(seed: 22)
        for _ in 0..<50 {
            let mediaKey = (0..<46).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            let expected = PacketMaker(mediaKey: mediaKey).keys
            for label in ARDNumbers.MediaKeyLabel.allCases {
                let derived = try XCTUnwrap(PacketCipher.derive(label, from: Self.secret(mediaKey)))
                XCTAssertEqual(derived.bytes, expected[Int(label.rawValue)], "\(label)")
            }
        }
    }

    func testAKeyOfAnotherLengthMakesNothing() {
        for count in [0, 1, 45, 47, 92] {
            let key = SecretBuffer(count: count)
            XCTAssertNil(PacketOpener(mediaKey: key, sources: 8, limits: .standard), "\(count)")
            XCTAssertNil(ReportSealer(mediaKey: key, numbers: ReportNumbers(limits: .standard)), "\(count)")
        }
    }

    func testTheMediaPacketsOfTheNotes() throws {
        let opener = try opener()
        for (name, header) in [("M1", 12), ("M2", 28)] {
            let clear = try vector("\(name) in the clear")
            let protected = try vector("\(name) protected")
            XCTAssertEqual(mac.media(Array(clear[..<header]), Array(clear[header...]), rollover: name == "M1" ? 0 : 1),
                           protected, name)
            var bytes = protected
            let opened = try bytes.withUnsafeMutableBytes { try opener.openMedia($0) }
            XCTAssertEqual(opened, OpenedMedia(source: Self.source, place: name == "M1" ? 65_535 : 65_536,
                                               ahead: name == "M1" ? nil : 1, content: header..<clear.count))
            XCTAssertEqual(Array(bytes[..<clear.count]), clear, name)
        }
    }

    // MARK: The header

    func testEveryLengthOfHeaderAndContent() throws {
        let opener = try opener()
        var place: UInt64 = 0
        for contributing in 0..<16 {
            for words in [nil, 0, 1, 7, 300] as [Int?] {
                var header = PacketMaker.header(source: Self.source, sequence: UInt16(place),
                                                first: 0x80 | UInt8(contributing) | (words == nil ? 0 : 0x10))
                header += [UInt8](repeating: 0x11, count: 4 * contributing)
                if let words {
                    header += [0xbe, 0xde] + PacketMaker.bytes(UInt64(words), 2)
                    header += [UInt8](repeating: 0x22, count: 4 * words)
                }
                let content = (0..<(1 + Int(place) * 3)).map { UInt8(truncatingIfNeeded: $0 &* 7) }
                var bytes = mac.media(header, content, rollover: 0)
                let opened = try bytes.withUnsafeMutableBytes { try opener.openMedia($0) }
                XCTAssertEqual(opened.content.lowerBound, header.count)
                XCTAssertEqual(Array(bytes[opened.content]), content)
                place += 1
            }
        }
    }

    func testAHeaderThatDoesNotFitIsRefused() throws {
        let opener = try opener()
        func refused(_ header: [UInt8], _ content: Int) -> PacketRefusal? {
            guard case .failure(let refusal) = open(opener, mac.media(header, [UInt8](repeating: 0, count: content),
                                                                      rollover: 0)) else { return nil }
            return refusal
        }
        func header(_ first: UInt8) -> [UInt8] { PacketMaker.header(source: Self.source, sequence: 1, first: first) }
        // Fifteen contributing sources need 60 bytes, and one of content.
        XCTAssertEqual(refused(header(0x8f), 60), .header)
        XCTAssertNil(refused(header(0x8f), 61))
        // An extension whose head is cut off, one whose length runs past
        // the end, and one that leaves no content.
        XCTAssertEqual(refused(header(0x90), 3), .header)
        XCTAssertEqual(refused(header(0x90) + [0, 0, 0xff, 0xff], 200), .header)
        XCTAssertEqual(refused(header(0x90) + [0, 0, 0, 1], 4), .header)
        // Another version.
        for first in [0x00, 0x40, 0xc0] as [UInt8] { XCTAssertEqual(refused(header(first), 20), .header) }
    }

    func testShortEmptyAndLongPackets() throws {
        let opener = try opener()
        let whole = packet(1)
        for count in 0..<23 {
            XCTAssertEqual(open(opener, Array(whole.prefix(count))), .failure(.size), "\(count) bytes")
            XCTAssertEqual(open(opener, [UInt8](repeating: 0x80, count: count)), .failure(.size), "\(count) bytes")
        }
        let nothing = UnsafeMutableRawBufferPointer(start: nil, count: 0)
        XCTAssertEqual(opener.media(nothing), .failure(.size))
        for count in 0..<22 {
            let short = [UInt8](repeating: 0x80, count: count)
            XCTAssertEqual(openReport(opener, short), .failure(.size), "\(count) bytes")
        }
        XCTAssertEqual(opener.report(nothing), .failure(.size))
        // The shortest and the longest that are read.
        let header = PacketMaker.header(source: Self.source, sequence: 7)
        XCTAssertEqual(open(opener, mac.media(header, [9], rollover: 0)), .success([9]))
        let most = [UInt8](repeating: 3, count: 9_216 - 22)
        let next = PacketMaker.header(source: Self.source, sequence: 8)
        XCTAssertEqual(open(opener, mac.media(next, most + [3], rollover: 0)), .failure(.size))
        XCTAssertEqual(open(opener, mac.media(next, most, rollover: 0)), .success(most))
        XCTAssertEqual(openReport(opener, mac.report([0x80, 201, 0, 1, 1, 2, 3, 4], number: 0)),
                       .success([0x80, 201, 0, 1, 1, 2, 3, 4]))
        let long = report(5) + [UInt8](repeating: 3, count: 9_216 - 14 - 16)
        XCTAssertEqual(openReport(opener, mac.report(long + [3], number: 0)), .failure(.size))
        XCTAssertEqual(openReport(opener, mac.report(long, number: 0)), .success(long))
    }

    // MARK: The rollover count

    func testTheRestartOfTheSequenceNumberInOrderAndShuffled() throws {
        assertOpens(try opener(), Array(65_530...65_545))
        assertOpens(try opener(), [65_534, 65_537, 65_535, 65_536, 65_533, 65_538])
        // Late from before the restart, by the whole window.
        assertOpens(try opener(), [65_000, 65_536 + 500, 65_536 + 500 - 1_024, 65_535, 65_536])
        // Three times round, in steps that skip much.
        assertOpens(try opener(), Array(stride(from: 10, to: 200_000, by: 30_011)))
    }

    func testRepeatsAreRefusedAlsoAcrossTheRestart() throws {
        let opener = try opener()
        let places: [UInt64] = [65_534, 65_535, 65_536, 65_537]
        assertOpens(opener, places)
        for place in places { XCTAssertEqual(open(opener, packet(place)), .failure(.repeated), "\(place)") }
        // One that was left out may still come, once.
        assertOpens(opener, [65_540, 65_539])
        XCTAssertEqual(open(opener, packet(65_539)), .failure(.repeated))
        // The last of the window, once, and the same slot of the list again.
        assertOpens(opener, [65_540 + 1_024 - 6, 65_540 + 1_025])
        assertOpens(opener, [65_540 + 1])
        XCTAssertEqual(open(opener, packet(65_541)), .failure(.repeated))
    }

    func testTheWindowIsAThousandAndTwentyFour() throws {
        for newest in [5_000, 65_536 + 3, 65_536 + 1_024, 3 * 65_536 + 40_000] as [UInt64] {
            let opener = try opener()
            assertOpens(opener, stride(from: newest % 30_000, to: newest, by: 30_000) + [newest])
            XCTAssertEqual(open(opener, packet(newest - 1_025)), .failure(.late), "\(newest)")
            assertOpens(opener, [newest - 1_024])
            XCTAssertEqual(open(opener, packet(newest - 1_024)), .failure(.repeated), "\(newest)")
            XCTAssertEqual(open(opener, packet(newest - 4_000)), .failure(.late), "\(newest)")
            // An old one did not move the newest back.
            XCTAssertEqual(open(opener, packet(newest - 1_025)), .failure(.late), "\(newest)")
            assertOpens(opener, [newest + 1])
            XCTAssertEqual(open(opener, packet(newest - 1_024)), .failure(.late), "\(newest)")
        }
    }

    func testASourceWhoseFirstPacketsWereLostBeforeItsRestart() throws {
        let opener = try opener()
        assertOpens(opener, [65_536 + 9, 65_535, 65_536 + 10])
        // Behind the first one, before the restart: still in the window.
        assertOpens(opener, [65_530])
        // A source that began at 0 has nothing in front of 0.
        assertOpens(opener, [3], source: 77)
        XCTAssertEqual(open(opener, packet((1 << 48) - 1, source: 77)), .failure(.late))
        assertOpens(opener, [4], source: 77)
    }

    func testALongSilenceDoesNotLoseTheSource() throws {
        for gap in [32_767, 32_768, 32_769, 40_000, 64_000, 65_535, 70_000, 98_303] as [UInt64] {
            for start in [100, 40_000, 65_535] as [UInt64] {
                assertOpens(try opener(), [start, start + gap, start + gap + 1])
            }
        }
        // Further than the second try reaches: refused, and no harm done.
        let opener = try opener()
        assertOpens(opener, [100])
        XCTAssertEqual(open(opener, packet(100 + 98_304)), .failure(.late))
        XCTAssertEqual(open(opener, packet(100 + 140_000)), .failure(.tag))
        assertOpens(opener, [101])
    }

    /// 22.5: a place that has been accepted before gets no second try, so a
    /// source that comes back almost one whole round later looks like repeats.
    func testAPacketAWholeRoundAfterAnAcceptedOneIsARepeat() throws {
        var limits = ARDLimits.standard
        limits.refusalsBeforeSearch = .max
        let opener = try opener(limits: limits)
        let newest: UInt64 = 70_000
        assertOpens(opener, Array(newest - 1_024...newest))
        for place in newest + 64_512...newest + 65_536 {
            XCTAssertEqual(open(opener, packet(place)), .failure(.repeated), "place \(place)")
        }
        assertOpens(opener, [newest + 65_537, newest + 65_538])
        // One packet sooner it is behind the window, and the second try helps.
        let sooner = try self.opener()
        assertOpens(sooner, Array(newest - 1_025...newest) + [newest + 64_511])
    }

    // MARK: The search

    /// A source that comes back minutes later is found with its fourth packet,
    /// wherever it is by then, and nothing is lost behind that one.
    func testASourceThatIsFarAheadIsFound() throws {
        let furthest: UInt64 = 63 * 65_536 + 32_767
        for gap in [64_512, 65_533, 98_304, 131_071, 131_072, 1_000_000, furthest - 3] as [UInt64] {
            for start in [2_000, 40_000, 65_535, 200_000] as [UInt64] {
                let opener = try opener()
                assertOpens(opener, Array(stride(from: start % 30_000, to: start, by: 30_000)) + Array(start - 1_024...start))
                for place in start + gap..<start + gap + 3 {
                    guard case .failure = open(opener, packet(place)) else { return XCTFail("\(place) after \(start)") }
                }
                assertOpens(opener, [start + gap + 3, start + gap + 4, start + gap + 2])
                guard case .failure = open(opener, packet(start)) else { return XCTFail("\(start) once more") }
            }
        }
        // Row 62's end.
        let opener = try opener()
        assertOpens(opener, [100])
        for place in 100 + furthest + 1...100 + furthest + 200 {
            guard case .failure = open(opener, packet(place)) else { return XCTFail("\(place)") }
        }
        assertOpens(opener, [101])
    }

    /// Row 60: four in a row, whatever for, and after a search in vain no
    /// other before 64 more were refused, with accepted ones between them or
    /// not. A search that found something begins all of it anew.
    func testHowOftenASearchIsMade() throws {
        let opener = try opener()
        let far: UInt64 = 300_000
        assertOpens(opener, [100])
        // Never four in a row.
        for place in 101...140 as ClosedRange<UInt64> {
            for repeated in [place - 1, 100, place - 1] {
                XCTAssertEqual(open(opener, packet(repeated)), .failure(.repeated))
            }
            assertOpens(opener, [place])
        }
        var forged = packet(141)
        forged[forged.count - 1] ^= 1
        for _ in 0..<3 { XCTAssertEqual(open(opener, forged), .failure(.tag)) }
        assertOpens(opener, [far])

        // Another source has its own count, and its row ends in vain.
        assertOpens(opener, [100], source: 7)
        for _ in 0..<4 { XCTAssertEqual(open(opener, packet(100, source: 7)), .failure(.repeated)) }
        for step in 0..<63 as Range<UInt64> {
            if step % 10 == 0 { assertOpens(opener, [101 + step], source: 7) }
            guard case .failure = open(opener, packet(far + step, source: 7)) else { return XCTFail("\(step)") }
        }
        assertOpens(opener, [far + 63], source: 7)
        // Found: four in a row are enough again.
        for step in 0..<3 as Range<UInt64> {
            guard case .failure = open(opener, packet(2 * far + step, source: 7)) else { return XCTFail("\(step)") }
        }
        assertOpens(opener, [2 * far + 3], source: 7)
    }

    /// Old packets, however many of them, are never found by a search.
    func testASearchFindsNoOldPacket() throws {
        let opener = try opener()
        let old = stride(from: 10, to: 1_000_000, by: 4_999) as StrideTo<UInt64>
        assertOpens(opener, Array(old))
        for _ in 0..<3 {
            for place in old {
                guard case .failure = open(opener, packet(place)) else { return XCTFail("\(place)") }
            }
        }
        assertOpens(opener, [1_000_000])
    }

    /// How far a packet is ahead of the newest one before it: more than its
    /// sequence number could say.
    func testHowFarAPacketIsAhead() throws {
        let opener = try opener()
        func ahead(_ place: UInt64) throws -> Int? {
            var bytes = packet(place)
            return try bytes.withUnsafeMutableBytes { try opener.openMedia($0).ahead }
        }
        XCTAssertNil(try ahead(65_000))
        XCTAssertEqual(try ahead(65_001), 1)
        XCTAssertEqual(try ahead(65_000 + 1_000), 999)
        XCTAssertEqual(try ahead(65_990), -10)
        XCTAssertEqual(try ahead(66_000 + 98_303), 98_303)
        for _ in 0..<3 { XCTAssertThrowsError(try ahead(1_000_000)) }
        XCTAssertEqual(try ahead(1_000_000), 1_000_000 - 66_000 - 98_303)
    }

    // MARK: Large counts

    /// The rollover count has 32 bits, in the tag and in the counter block.
    /// The way up to a large one is through all of them: here in steps of
    /// 98,303, the longest that the second try reaches.
    func testRolloverCountsOfMoreThanSixteenBits() throws {
        let opener = try opener()
        var place: UInt64 = 5
        while place < 65_538 << 16 {
            guard case .success = open(opener, packet(place)) else { return XCTFail("place \(place)") }
            place += 98_303
        }
        assertOpens(opener, [place, place + 1])
        XCTAssertEqual(open(opener, packet(place)), .failure(.repeated))
        // The same packet with a count of which only the low 16 bits are left.
        XCTAssertEqual(open(opener, packet((place + 2) & 0xffff_ffff)), .failure(.tag))
        assertOpens(opener, [place + 2])
    }

    // MARK: Sources

    func testEachSourceHasItsOwnCountAndItsOwnRepeats() throws {
        let opener = try opener()
        assertOpens(opener, [65_535, 65_536], source: 1)
        assertOpens(opener, [65_535], source: 2)
        assertOpens(opener, [10], source: 3)
        assertOpens(opener, [65_536], source: 2)
        XCTAssertEqual(open(opener, packet(65_536, source: 1)), .failure(.repeated))
        assertOpens(opener, [11], source: 3)
        assertOpens(opener, [65_537], source: 1)
    }

    func testSourcesAreCappedAndForgedOnesTakeNoPlace() throws {
        let opener = try opener(sources: 3)
        for source in 0..<200 as Range<UInt32> {
            var forged = packet(1, source: source)
            forged[forged.count - 1] ^= 1
            XCTAssertEqual(open(opener, forged), .failure(.tag))
        }
        for source in 1...3 as ClosedRange<UInt32> { assertOpens(opener, [5], source: source) }
        XCTAssertEqual(open(opener, packet(5, source: 4)), .failure(.sources))
        for source in 1...3 as ClosedRange<UInt32> { assertOpens(opener, [6], source: source) }
        // Reports have places of their own, as many.
        for source in 11...13 as ClosedRange<UInt32> {
            XCTAssertNotNil(try? openReport(opener, mac.report(report(source), number: 0)).get())
        }
        XCTAssertEqual(openReport(opener, mac.report(report(14), number: 0)), .failure(.sources))
    }

    // MARK: Changed packets

    func testOneChangedBitAnywhereIsRefusedAndChangesNothing() throws {
        // A newest place near the restart, so that a changed sequence
        // number falls on both sides of it.
        let opener = try opener()
        assertOpens(opener, [65_500])
        let header = PacketMaker.header(source: Self.source, sequence: 2, first: 0x91)
            + [1, 1, 1, 1, 0xbe, 0xde, 0, 1, 2, 2, 2, 2]
        let content = (0..<40).map { UInt8($0) }
        let wire = mac.media(header, content, rollover: 1)
        for bit in 0..<(wire.count * 8) {
            var changed = wire
            changed[bit / 8] ^= UInt8(1 << (bit % 8))
            guard case .failure = open(opener, changed) else { return XCTFail("bit \(bit) of byte \(bit / 8)") }
        }
        // None of them moved the newest place, took the packet's own place
        // or made a source.
        XCTAssertEqual(opener.mediaSources, 1)
        XCTAssertEqual(open(opener, wire), .success(content))
        assertOpens(opener, [65_501, 65_536 + 3])
    }

    func testOneByteMoreOrLessIsRefused() throws {
        let opener = try opener()
        let wire = packet(9)
        XCTAssertEqual(open(opener, wire + [0]), .failure(.tag))
        XCTAssertEqual(open(opener, Array(wire.dropLast())), .failure(.tag))
        XCTAssertEqual(open(opener, Array(wire.dropFirst())), .failure(.header))
        assertOpens(opener, [9])
    }

    func testAPacketUnderAnotherKeyIsRefused() throws {
        let other = PacketMaker(mediaKey: Self.up)
        let header = PacketMaker.header(source: Self.source, sequence: 1)
        let opener = try opener()
        XCTAssertEqual(open(opener, other.media(header, [1, 2, 3], rollover: 0)), .failure(.tag))
        XCTAssertEqual(openReport(opener, other.report(report(1), number: 0)), .failure(.tag))
        // The keys of one kind of packet do not open the other.
        let swapped = PacketMaker(keys: Array(mac.keys[3...] + mac.keys[..<3]))
        XCTAssertEqual(open(opener, swapped.media(header, [1, 2, 3], rollover: 0)), .failure(.tag))
        XCTAssertEqual(openReport(opener, swapped.report(report(1), number: 0)), .failure(.tag))
    }

    // MARK: Reports

    private func report(_ source: UInt32) -> [UInt8] {
        [0x80, 201, 0, 1] + PacketMaker.bytes(UInt64(source), 4) + [0x81, 202, 0, 1, 1, 1, 0x61, 0]
    }

    func testTheReportsOfTheNotes() throws {
        let opener = try opener()
        let clear = try vector("R1 in the clear")
        XCTAssertEqual(mac.report(clear, number: 5), try vector("R1 protected"))
        XCTAssertEqual(mac.report(clear, number: 6, encrypted: false), try vector("R2 protected"))
        XCTAssertEqual(openReport(opener, try vector("R1 protected")), .success(clear))
        XCTAssertEqual(openReport(opener, try vector("R2 protected")), .success(clear))
        XCTAssertEqual(openReport(opener, try vector("R1 protected")), .failure(.repeated))

        let sealer = try sealer(Self.up)
        let ours = try vector("R3 in the clear")
        XCTAssertEqual(sealer.seal(ours), try vector("R3 protected"))
        XCTAssertEqual(sealer.seal(ours), try vector("R4 protected"))
    }

    func testReportsInAnyOrderButEachOnce() throws {
        let opener = try opener()
        func opens(_ number: UInt32, source: UInt32 = 5) -> PacketRefusal? {
            var bytes = mac.report(report(source), number: number)
            switch bytes.withUnsafeMutableBytes({ opener.report($0) }) {
            case .success(let opened):
                XCTAssertEqual(opened, OpenedReport(source: source, number: number, bytes: 16))
                XCTAssertEqual(Array(bytes[..<16]), report(source), "number \(number)")
                return nil
            case .failure(let refusal):
                return refusal
            }
        }
        XCTAssertNil(opens(3))
        XCTAssertNil(opens(1))
        XCTAssertNil(opens(2_000))
        XCTAssertEqual(opens(2_000), .repeated)
        XCTAssertEqual(opens(975), .late)
        XCTAssertNil(opens(976))
        XCTAssertNil(opens(0x7fff_ffff))
        XCTAssertEqual(opens(2_001), .late)
        // Another source counts for itself, and media does too.
        XCTAssertNil(opens(3, source: 6))
        assertOpens(opener, [3], source: 5)
    }

    func testAReportOfAnotherVersionIsRefused() throws {
        let opener = try opener()
        for first in [0x00, 0x40, 0xc0] as [UInt8] {
            XCTAssertEqual(openReport(opener, mac.report([first] + report(5).dropFirst(), number: 0)), .failure(.header))
        }
        XCTAssertEqual(openReport(opener, mac.report(report(5), number: 0)), .success(report(5)))
    }

    func testOneChangedBitInAReportIsRefusedAndChangesNothing() throws {
        for encrypted in [true, false] {
            let opener = try opener()
            let wire = mac.report(report(5), number: 0x0102_0304, encrypted: encrypted)
            for bit in 0..<(wire.count * 8) {
                var changed = wire
                changed[bit / 8] ^= UInt8(1 << (bit % 8))
                guard case .failure = openReport(opener, changed) else { return XCTFail("bit \(bit)") }
            }
            XCTAssertEqual(openReport(opener, wire), .success(report(5)))
        }
    }

    func testOurReportsCountAndStopBeforeANumberComesTwice() throws {
        var limits = ARDLimits.standard
        limits.reportNumberMaximum = 2
        let numbers = ReportNumbers(limits: limits)
        let sealer = try sealer(Self.down, numbers)
        let opener = try opener()
        for number in 0...2 as ClosedRange<UInt32> {
            let sealed = try XCTUnwrap(sealer.seal(report(5)))
            XCTAssertEqual(sealed, mac.report(report(5), number: number))
            XCTAssertEqual(openReport(opener, sealed), .success(report(5)))
        }
        XCTAssertNil(sealer.seal(report(5)))
        XCTAssertNil(sealer.seal(report(5)))
        // Nor does another sealer of the flow begin again.
        XCTAssertNil(try self.sealer(Self.up, numbers).seal(report(5)))
        // Nothing without a whole head is sealed, and no number is used up.
        let fresh = try self.sealer(Self.down)
        XCTAssertNil(fresh.seal([]))
        XCTAssertNil(fresh.seal([0x80, 201, 0, 1, 1, 2, 3]))
        XCTAssertEqual(fresh.seal([0x80, 201, 0, 1, 1, 2, 3, 4]), mac.report([0x80, 201, 0, 1, 1, 2, 3, 4], number: 0))
    }

    /// 22.6: a size change brings new keys, and for a while both sets are in
    /// use. No number comes twice from one flow, under neither key, and the
    /// same key a second time does not begin at 0 either.
    func testTheNumbersOfOurReportsGoOnUnderNewKeys() throws {
        let numbers = ReportNumbers(limits: .standard)
        let other = PacketMaker(mediaKey: Self.up)
        let old = try sealer(Self.down, numbers)
        XCTAssertEqual(old.seal(report(5)), mac.report(report(5), number: 0))
        XCTAssertEqual(old.seal(report(5)), mac.report(report(5), number: 1))
        let new = try sealer(Self.up, numbers)
        XCTAssertEqual(new.seal(report(5)), other.report(report(5), number: 2))
        XCTAssertEqual(old.seal(report(5)), mac.report(report(5), number: 3))
        XCTAssertEqual(new.seal(report(5)), other.report(report(5), number: 4))
        XCTAssertEqual(try sealer(Self.down, numbers).seal(report(5)), mac.report(report(5), number: 5))
        // Another flow counts for itself.
        XCTAssertEqual(try sealer(Self.up).seal(report(5)), other.report(report(5), number: 0))
    }

    // MARK: The cipher

    /// 22.3: where the system refuses a cryptor a new counter block, a new
    /// cryptor does the same.
    func testWithoutAResetOfTheCryptor() throws {
        let cipher = try vectorCipher()
        cipher.reset = { _, _ in CCCryptorStatus(kCCUnimplemented) }
        for index in [3, 0, 0, 2, 1] {
            let place = Self.places[index]
            var bytes = try vector("plain")
            XCTAssertTrue(bytes.withUnsafeMutableBytes {
                cipher.crypt($0, source: Self.source, number: UInt64(place.rollover) << 16 | UInt64(place.sequence))
            })
            XCTAssertEqual(bytes, try vector("encrypted", index))
        }
    }

    // MARK: Timed, by hand

    /// Opening packets as four sources send them, optimised, for
    /// docs/benchmarks.md. Runs only with `PLUSRFB_BENCH=1`. Refusing them
    /// is not timed here: XCTest looks at the call stack for every error
    /// that is thrown, and that would be most of the time.
    func testPacketsTimed() throws {
        guard ProcessInfo.processInfo.environment["PLUSRFB_BENCH"] == "1" else { return }
        let count = 36_000
        func made(_ size: Int) -> [[UInt8]] {
            (0..<count).map { index in
                mac.media(PacketMaker.header(source: UInt32(index % 4), sequence: UInt16(index / 4)),
                          [UInt8](repeating: 0x5a, count: size - 22), rollover: 0)
            }
        }
        /// The median of 7 rounds, in microseconds for one packet.
        func timed(_ packets: [[UInt8]]) throws -> String {
            var rounds: [Double] = []
            for _ in 0..<7 {
                let opener = try opener()
                var fresh = packets
                for index in fresh.indices { fresh[index].withUnsafeMutableBytes { $0[0] = 0x80 } }
                var opened = 0
                let start = DispatchTime.now().uptimeNanoseconds
                for index in fresh.indices {
                    fresh[index].withUnsafeMutableBytes { raw in
                        if (try? opener.openMedia(raw)) != nil { opened += 1 }
                    }
                }
                let end = DispatchTime.now().uptimeNanoseconds
                XCTAssertEqual(opened, count)
                rounds.append(Double(end - start) / Double(count) / 1_000)
            }
            return String(format: "%.2f", rounds.sorted()[3])
        }
        print("bench-row: | opening a media packet of 1,200 bytes | \(try timed(made(1_200))) µs |")
        print("bench-row: | opening one of 200 bytes | \(try timed(made(200))) µs |")
    }
}

private extension PacketOpener {
    func media(_ raw: UnsafeMutableRawBufferPointer) -> Result<OpenedMedia, PacketRefusal> {
        do throws(PacketRefusal) { return .success(try openMedia(raw)) } catch { return .failure(error) }
    }

    func report(_ raw: UnsafeMutableRawBufferPointer) -> Result<OpenedReport, PacketRefusal> {
        do throws(PacketRefusal) { return .success(try openReport(raw)) } catch { return .failure(error) }
    }
}
