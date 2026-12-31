import CoreVideo
import VideoToolbox
import XCTest
@testable import PlusARD

/// The reader of parameter sets and heads (docs/protocol/ard.md 24.2 and 26.3,
/// item 14), against what this machine's encoder writes, what a Mac wrote, and
/// what is written here by hand.
final class StripHeadTests: XCTestCase {
    private static func hex(_ text: String) -> [UInt8] { text.split(separator: " ").map { UInt8($0, radix: 16)! } }

    /// Section 34.10 of the notes: Apple's encoder on a Mac of ours, and a Mac.
    static let ours = (sequence: hex("""
        42 01 01 04 08 00 00 03 00 be 08 00 00 03 00 00 78 90 00 3c 04 01 10 f9 71 02 f7 22 c8 a5 ff 97 3f 89 fd 4d c0 80 80 \
        80 20
        """), picture: hex("44 01 c0 72 f0 53 24"))
    static let macs = (sequence: hex("""
        42 01 01 24 08 00 00 03 00 be 08 00 00 03 00 00 99 90 00 3c 04 01 10 b1 00 87 72 29 04 57 3f 89 f8 5f d0 be b1 bd 70 \
        fe ba 08 f5 d4 13 ab ab 0a d5 d5 c1 7a ba ba 0c d5 d5 d4 1b ab ab aa 0e d5 d5 d5 41 fa ba ba aa 04 35 75 75 55 29 b8 \
        60 68 08 04
        """), picture: hex("44 01 c0 72 f0 5b 24"))

    private func read(_ unit: [UInt8], _ sets: (PictureSet, SequenceSet)?) throws -> StripHead {
        try StripHead(unit, limits: .standard) { $0 == sets?.0.id ? sets : nil }
    }
    private func used(_ set: NearSet) -> [Int] { (set.before + set.after).filter(\.isUsed).map(\.away) }

    /// What a Mac's strips name, from the third picture on: the 4th and the 8th
    /// strip before them, so their own place once and twice back, and the others
    /// of the last 15 without use.
    func testTheSetsOfTheNotes() throws {
        for (sets, room, count) in [(Self.ours, 4, 4), (Self.macs, 15, 16)] {
            let sequence = try SequenceSet(sets.sequence)
            XCTAssertEqual([sequence.id, sequence.countBits, sequence.room, sequence.near.count], [0, 11, room, count])
            XCTAssertFalse(sequence.hasSeparatePlanes)
            XCTAssertNil(sequence.far)
            let picture = try PictureSet(sets.picture)
            XCTAssertEqual([picture.id, picture.sequence, picture.extraBits], [0, 0, 0])
            XCTAssertFalse(picture.hasOutputFlag)
        }
        let mac = try SequenceSet(Self.macs.sequence).near
        XCTAssertEqual(mac.map(used), [[-1], [-1, -2], [-1, -2], [-1, -2], [-1, -4], [-1, -4], [-1, -4], [-1, -4]]
            + [[Int]](repeating: [-4, -8], count: 8))
        XCTAssertEqual(mac.map { $0.before.map(\.away) },
                       [1, 2, 3, 4, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15].map { (1...$0).map { -$0 } })
        XCTAssertTrue(mac.allSatisfy(\.after.isEmpty))
    }

    /// VideoToolbox with known settings: strips in order, a key picture every so
    /// often, and pictures that are shown in another order than they are decoded.
    /// Every head can be read, and what it names has come before.
    func testStripsOfThisMachinesEncoder() throws {
        try VideoMachine.needHardware()
        for (name, keyEvery, reorders) in [("in order", 1_000, false), ("keys", 20, false), ("out of order", 1_000, true)] {
            let strips = try StripEncoder.encode(width: 256, height: 64, count: 80, keyEvery: keyEvery, reorders: reorders,
                                                 draw: Pixels.pattern)
            let sequence = try SequenceSet(XCTUnwrap(strips.sets.first { VideoUnit.type($0[0]) == 33 }))
            let picture = try PictureSet(XCTUnwrap(strips.sets.first { VideoUnit.type($0[0]) == 34 }))
            var counts: Set<Int> = []
            var order: [Int] = []
            for (index, units) in strips.strips.enumerated() {
                let unit = try XCTUnwrap(units.first { VideoUnit.type($0[0]) < 32 })
                let head = try read(unit, (picture, sequence))
                if (16...21).contains(VideoUnit.type(unit[0])) {
                    XCTAssertTrue(index == 0 || index % keyEvery == 0, name)
                    XCTAssertEqual(head.references, [], name)
                    XCTAssertTrue(head.isAnchor, name)
                    counts = [head.count]
                    order.append(head.count)
                    continue
                }
                XCTAssertTrue(head.references.contains(where: \.isUsed), name)
                for reference in head.references {
                    XCTAssertTrue(counts.contains(head.count + reference.away), "\(name), \(index): \(reference.away)")
                }
                counts.insert(head.count)
                order.append(head.count)
            }
            // One higher each time, and from 0 at each key picture.
            if !reorders { XCTAssertEqual(order, (0..<80).map { $0 % keyEvery }, name) }
            XCTAssertEqual(order == order.sorted(), name == "in order", name)
        }
    }

    /// Everything that no encoder here writes: layers in time, sets that are made
    /// out of others, far pictures, bits without a meaning.
    func testWhatIsWrittenByHand() throws {
        var out = HeadWriter()
        // Two layers, each with a profile and a level of its own.
        out.put(0, 4); out.put(1, 3); out.flag(true); out.put(0, 96)
        out.flag(true); out.flag(true); out.put(0, 14); for _ in 0..<12 { out.put(0xff, 8) }
        for number in [3, 3] { out.number(number) }
        out.flag(true)                                                  // three separate colours
        for number in [640, 480] { out.number(number) }
        out.flag(true); for _ in 0..<4 { out.number(1) }                // cut at all four sides
        out.number(0); out.number(0); out.number(4)
        out.flag(true)
        for number in [3, 0, 0, 6, 2, 0] { out.number(number) }         // the second layer's holds
        for number in [0, 2, 0, 3, 1, 1] { out.number(number) }
        out.flag(true); out.flag(true)                                  // weights: another table again, or all numbers
        for (size, tables) in [6, 6, 6, 2].enumerated() {
            for table in 0..<tables {
                out.flag(table % 2 == 1)
                if table % 2 == 0 { out.number(0); continue }
                if size > 1 { out.number(8) }
                for number in 0..<(size == 0 ? 16 : 64) { out.number(number % 3) }
            }
        }
        out.flag(false); out.flag(true)
        out.flag(true); out.put(0x77, 8); out.number(0); out.number(1); out.flag(false)
        out.number(4)
        out.near(uses: [-1, -3], keeps: [2], isFirst: true)
        // The same moved back by one: -2 is kept, -4 is not, 1 is used, and -1 itself.
        out.flag(true); out.flag(true); out.number(0)
        out.flag(false); out.flag(true); out.flag(false); out.flag(false); out.flag(true); out.flag(true)
        // That one moved on by three: from -1, -2 and 1 to 2, 1 and 4, and 3 itself.
        out.flag(true); out.flag(false); out.number(2)
        for isUsed in [true, false, true, true] { out.flag(isUsed); if !isUsed { out.flag(true) } }
        out.near(uses: [-5], isFirst: false)
        // Far ones: two that can be named by an index.
        out.flag(true); out.number(2); out.put(7, 8); out.flag(true); out.put(9, 8); out.flag(false)
        out.flag(true); out.flag(false)
        let sequence = try SequenceSet(out.unit(type: 33))
        XCTAssertEqual([sequence.id, sequence.countBits, sequence.room, sequence.near.count], [3, 8, 6, 4])
        XCTAssertTrue(sequence.hasSeparatePlanes)
        typealias Entry = NearSet.Entry
        XCTAssertEqual(sequence.near.map(\.before), [
            [Entry(away: -1, isUsed: true), Entry(away: -3, isUsed: true)],
            [Entry(away: -1, isUsed: true), Entry(away: -2, isUsed: false)], [], [Entry(away: -5, isUsed: true)],
        ])
        XCTAssertEqual(sequence.near.map(\.after), [
            [Entry(away: 2, isUsed: false)], [Entry(away: 1, isUsed: true)],
            [Entry(away: 1, isUsed: false), Entry(away: 2, isUsed: true), Entry(away: 3, isUsed: true),
             Entry(away: 4, isUsed: true)], [],
        ])
        XCTAssertEqual(sequence.far, [Entry(away: 7, isUsed: true), Entry(away: 9, isUsed: false)])

        let picture = try PictureSet(HeadWriter.picture(id: 5, sequence: 3, hasOutputFlag: true, extraBits: 2))
        XCTAssertEqual([picture.id, picture.sequence, picture.extraBits], [5, 3, 2])
        XCTAssertTrue(picture.hasOutputFlag)

        // `isWhole`: the first far one says how many rounds it lies back.
        func far(isWhole: Bool) -> [UInt8] {
            var head = HeadWriter()
            head.flag(true); head.number(5); head.put(3, 2); head.number(1); head.flag(true); head.put(2, 2); head.put(200, 8)
            head.flag(true); head.put(1, 2)                             // the second set
            head.number(1); head.number(2)                              // a far one by its index, two others
            head.put(0, 1); head.flag(isWhole); if isWhole { head.number(1) }
            head.put(17, 8); head.flag(true); head.flag(true); head.number(0)
            head.put(33, 8); head.flag(false); head.flag(true); head.number(2)
            return head.unit(type: 1)
        }
        let unit = far(isWhole: true)
        let known = try read(unit, (picture, sequence))
        XCTAssertEqual([known.count, known.countBits], [200, 8])
        XCTAssertEqual(known.references, [
            Entry(away: -1, isUsed: true), Entry(away: -2, isUsed: false), Entry(away: 1, isUsed: true),
            Entry(away: 7 - 200 - 256, isUsed: true), Entry(away: 17 - 200, isUsed: true),
            Entry(away: 33 - 200 - 2 * 256, isUsed: false),
        ])
        // Which one it is cannot be told from the lower bits alone.
        XCTAssertThrowsError(try read(far(isWhole: false), (picture, sequence))) { XCTAssertEqual($0 as? HeadRefusal, .unknown) }
        XCTAssertTrue(known.isAnchor)
        XCTAssertThrowsError(try read(unit, nil)) { XCTAssertEqual($0 as? HeadRefusal, .noSet) }

        // A set in the head, made out of the third of the list.
        var other = HeadWriter()
        other.flag(true); other.number(5); other.put(0, 2); other.number(1); other.flag(true); other.put(0, 2); other.put(0, 8)
        other.flag(false); other.flag(true); other.number(1); other.flag(true); other.number(4)
        for isUsed in [true, false, false, true, true] { other.flag(isUsed); if !isUsed { other.flag(false) } }
        other.number(0); other.number(0)
        XCTAssertEqual(try read(other.unit(type: 1), (picture, sequence)).references,
                       [-1, -4, -5].map { Entry(away: $0, isUsed: true) })
    }

    /// From which strips a decoder takes the higher bits of the next count.
    func testAnchors() throws {
        let sets = (try PictureSet(HeadWriter.picture()), try SequenceSet(HeadWriter.sequence()))
        let plain = HeadWriter.strip(count: 9, uses: [-1])
        for (type, layer, isAnchor) in [(0, 1, false), (1, 1, true), (1, 2, false), (2, 1, false), (5, 1, true), (6, 1, false),
                                        (7, 1, false), (9, 1, false)] {
            let head = try read([UInt8(type << 1), UInt8(layer)] + plain.dropFirst(2), sets)
            XCTAssertEqual(head.isAnchor, isAnchor, "\(type), \(layer)")
            XCTAssertEqual(head.count, 9)
        }
    }

    /// Values that the standard does not allow, or keeps for later.
    func testWhatIsRefused() throws {
        func refuses(_ refusal: HeadRefusal, _ text: String, _ body: () throws -> Void) {
            XCTAssertThrowsError(try body(), text) { XCTAssertEqual($0 as? HeadRefusal, refusal, text) }
        }
        let sets = (try PictureSet(HeadWriter.picture()), try SequenceSet(HeadWriter.sequence(room: 4)))
        let plain = HeadWriter.strip(count: 9, uses: [-1])
        for (refusal, text, header) in [(HeadRefusal.unknown, "the first bit", [0x82, 1]), (.unknown, "another layer", [0x03, 1]),
                                        (.unknown, "another layer", [0x02, 9]), (.value, "level 0", [0x02, 0]),
                                        (.unknown, "type 10", [20, 1]), (.unknown, "type 22", [44, 1]),
                                        (.unknown, "a parameter set", [66, 1])] as [(HeadRefusal, String, [UInt8])] {
            refuses(refusal, text) { _ = try self.read(header + plain.dropFirst(2), sets) }
        }
        refuses(.unknown, "not the first part") { _ = try self.read([0x02, 1, 0x40] + plain.dropFirst(3), sets) }
        refuses(.noSet, "another set") { _ = try self.read(HeadWriter.strip(count: 9, uses: [-1], set: 1), sets) }
        refuses(.value, "five where there is room for four") {
            _ = try self.read(HeadWriter.strip(count: 9, uses: [-1, -2, -3, -4, -5]), sets)
        }
        refuses(.value, "a fourth way to make a picture") {
            var out = HeadWriter()
            out.flag(true); out.number(0); out.number(3); out.put(9, 11); out.flag(false)
            _ = try self.read(out.unit(type: 1), sets)
        }
        refuses(.value, "an index into no list") {
            var out = HeadWriter()
            out.flag(true); out.number(0); out.number(1); out.put(9, 11); out.flag(true); out.put(0, 8)
            _ = try self.read(out.unit(type: 1), sets)
        }
        refuses(.value, "an index behind the last one of three") {
            let three = try SequenceSet(HeadWriter.sequence { out in
                out.number(3)
                for index in 0..<3 { out.near(uses: [-1 - index], isFirst: index == 0) }
                out.flag(false)
            })
            var out = HeadWriter()
            out.flag(true); out.number(0); out.number(1); out.put(9, 11); out.flag(true); out.put(3, 2)
            _ = try self.read(out.unit(type: 1), (sets.0, three))
        }
        refuses(.value, "a fifth one in a set that is made out of another") {
            _ = try SequenceSet(HeadWriter.sequence(room: 4) { out in
                out.number(2)
                out.near(uses: [-1, -2, -3, -4], isFirst: true)
                out.flag(true); out.flag(true); out.number(0)
                for _ in 0..<5 { out.flag(true) }
                out.flag(false)
            })
        }
        refuses(.value, "65 sets") { _ = try SequenceSet(HeadWriter.sequence { $0.number(65) }) }
        refuses(.value, "33 far ones") {
            _ = try SequenceSet(HeadWriter.sequence { $0.number(0); $0.flag(true); $0.number(33); $0.put(0, 64); $0.put(0, 64) })
        }
        refuses(.value, "room for 17") { _ = try SequenceSet(HeadWriter.sequence(room: 16)) }
        refuses(.value, "a count of 17 bits") { _ = try SequenceSet(HeadWriter.sequence(countBits: 17)) }
        refuses(.value, "the set 16") { _ = try SequenceSet(HeadWriter.sequence(id: 16)) }
        refuses(.value, "eight layers") { _ = try SequenceSet([0x42, 1, 0x0f] + [UInt8](repeating: 0xff, count: 60)) }
        refuses(.value, "the set 64") { _ = try PictureSet(HeadWriter.picture(id: 64)) }
        refuses(.value, "a number without an end") { _ = try PictureSet([0x44, 1, 0, 1, 0, 1, 0, 1, 0x80, 0x80]) }
        for unit in [[], [0x02], [0x02, 1]] as [[UInt8]] { refuses(.cut, "\(unit)") { _ = try self.read(unit, sets) } }
        refuses(.cut, "longer than row 116 allows") {
            var limits = ARDLimits.standard
            limits.stripHeadBytes = 2
            _ = try StripHead(plain, limits: limits) { _ in sets }
        }
    }

    /// The longest head that the standard allows is within row 116.
    func testTheLongestHead() throws {
        let sequence = try SequenceSet(HeadWriter.sequence(countBits: 16) { out in
            out.number(0); out.flag(true); out.number(0)
        })
        var out = HeadWriter()
        out.flag(true); out.number(0); out.number(1); out.put(0, 16); out.flag(false)
        out.number(0); out.number(0)
        out.number(15)
        for _ in 0..<15 {
            out.put(0, 16); out.flag(true); out.flag(true); out.number(Int(UInt32.max) - 1)
        }
        let unit = out.unit(type: 1)
        XCTAssertTrue((150..<ARDLimits.standard.stripHeadBytes).contains(unit.count), "\(unit.count)")
        let head = try read(unit, (try PictureSet(HeadWriter.picture()), sequence))
        XCTAssertEqual(head.references.map(\.away), (1...15).map { -$0 * (Int(UInt32.max) - 1) << 16 })
    }

    /// Cut at every byte: refused until all that is read is there, and from there
    /// on the same. So nothing behind the end is taken for what stood there.
    func testNothingIsReadBehindTheEnd() throws {
        func check<Read: Equatable>(_ unit: [UInt8], _ read: ([UInt8]) throws -> Read) throws {
            let whole = try read(unit)
            var isWhole = false
            for bytes in 0...min(unit.count, 300) {
                do {
                    let part = try read(Array(unit[..<bytes]))
                    XCTAssertEqual(part, whole)
                    isWhole = true
                } catch {
                    XCTAssertFalse(isWhole, "\(bytes) bytes are too few, and fewer were enough")
                    XCTAssertEqual(error as? HeadRefusal, .cut)
                }
            }
            XCTAssertTrue(isWhole)
        }
        for sets in [Self.ours, Self.macs] {
            try check(sets.sequence) { try SequenceSet($0) }
            try check(sets.picture) { try PictureSet($0) }
        }
        let film = Film.woven(pictures: 12, groups: 1)
        let sequence = try SequenceSet(film.strips[0][1])
        let picture = try PictureSet(film.strips[0][2])
        for strip in film.strips { try check(strip.last!) { try self.read($0, (picture, sequence)) } }
        try VideoMachine.needHardware()
        let strips = try StripEncoder.encode(width: 256, height: 64, count: 12, draw: Pixels.pattern)
        let sets = (try PictureSet(XCTUnwrap(strips.sets.first { VideoUnit.type($0[0]) == 34 })),
                    try SequenceSet(XCTUnwrap(strips.sets.first { VideoUnit.type($0[0]) == 33 })))
        for unit in strips.strips.joined() where VideoUnit.type(unit[0]) < 32 { try check(unit) { try self.read($0, sets) } }
    }
}
