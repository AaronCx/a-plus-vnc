import Foundation
import PlusRFB
import Synchronization
import XCTest
@testable import PlusARD

/// The proposals the package makes itself (docs/protocol/ard.md 20.6):
/// against the vector of 34.7, read from the notes at run time, and read back
/// with `WireReader`, which was written from the encoding guide.
final class MediaProposalTests: XCTestCase {
    typealias Random = MediaOffer.RandomSource

    /// Hands out these bytes in their order, whatever size is asked for, and
    /// fails when they do not last. `left` says how many were not used.
    private final class Drawn: Sendable {
        private let bytes: Mutex<[UInt8]>
        init(_ bytes: [UInt8]) { self.bytes = Mutex(bytes) }
        var left: Int { bytes.withLock { $0.count } }
        var random: Random {
            { buffer in
                self.bytes.withLock { bytes in
                    guard bytes.count >= buffer.count else { return false }
                    buffer.copyBytes(from: bytes.prefix(buffer.count))
                    bytes.removeFirst(buffer.count)
                    return true
                }
            }
        }
    }

    private func own(_ random: @escaping Random = RFBOptions.standard.random) throws -> (sound: ReadProposal,
                                                                                         picture: ReadProposal) {
        let made = try XCTUnwrap(MediaProposals.own(random: random))
        let read = (sound: try ReadProposal(made.sound), picture: try ReadProposal(made.picture))
        XCTAssertEqual(made.names, MediaProposals.Names(sound: read.sound.source, picture: read.picture.source))
        return read
    }

    // MARK: The bytes

    func testTheMessagesOfTheNotesByteForByte() throws {
        let vector = try Notes.vectors(after: "### 34.7")
        let numbers = Drawn(try XCTUnwrap(vector["random numbers"]))
        XCTAssertEqual(numbers.left, 40)
        let made = try own(numbers.random)
        XCTAssertEqual(numbers.left, 0)
        XCTAssertEqual(made.sound.message, vector["sound message"])
        XCTAssertEqual(made.picture.message, vector["picture message"])
        XCTAssertEqual([made.sound.message.count, made.picture.message.count], [99, 131])
        XCTAssertEqual([made.sound.source, made.picture.source], [0x0102_0304, 0x0506_0708])
        XCTAssertEqual([made.sound.mode, made.picture.mode], [8, 7])
        XCTAssertEqual(made.sound.call, "090A0B0C-0D0E-4F10-9112-131415161718")
        XCTAssertEqual(made.picture.call, "191A1B1C-1D1E-4F20-A122-232425262728")
        let notes = try Notes.text()
        for call in [made.sound.call, made.picture.call] { XCTAssertTrue(notes.contains(call), call) }
    }

    /// The whole of what a proposal may say, field by field: 20.6 has the
    /// reason for each. A field that is added to one turns this red. It is
    /// here so that whoever adds it asks what it tells a Mac about the person
    /// who connects: nothing below is a device's model, a system's version, a
    /// program's name or a clock.
    func testAProposalHasTheseFieldsAndNoOther() throws {
        let made = try own()
        for read in [made.sound, made.picture] {
            XCTAssertEqual(read.names, ["avcMediaStreamNegotiatorMode", "avcMediaStreamNegotiatorMediaBlob",
                                        "avcMediaStreamOptionCallID"])
        }
        typealias Leaf = WireReader.Leaf
        let rates: [(UInt64, UInt64)] = [(60_000_000, 262_144), (20_000_000, 98_304), (40_000_000, 12_288),
                                         (6_000_000, 131_072), (100_000_000, 1_048_576), (75_000_000, 524_288)]
        let allRates = rates.flatMap { [Leaf("9.1", 0), Leaf("9.2", $0.0), Leaf("9.3", $0.1)] }
        XCTAssertEqual(try WireReader.leaves(of: made.sound.message, inside: ["3", "9"]), [
            Leaf("1", 1), Leaf("2", 1),
            Leaf("3.1", UInt64(made.sound.source)), Leaf("3.2", 0), Leaf("3.3", 0), Leaf("3.4", 7_807),
            Leaf("3.5", 0), Leaf("3.6", 0),
        ] + allRates)
        XCTAssertEqual(try WireReader.leaves(of: made.picture.message, inside: ["5", "5.3", "5.3.2", "9"]), [
            Leaf("1", 1), Leaf("2", 1),
            Leaf("5.1", UInt64(made.picture.source)), Leaf("5.2", 0),
            Leaf("5.3.1", 100),
            Leaf("5.3.2.1", 1), Leaf("5.3.2.2", 1), Leaf("5.3.2.3", 50_115), Leaf("5.3.2.4", 0),
            Leaf("5.3.2.1", 1), Leaf("5.3.2.2", 2), Leaf("5.3.2.3", 50_115), Leaf("5.3.2.4", 0),
            Leaf("5.3.4", 14),
            Leaf("5.6", 4), Leaf("5.7", 1), Leaf("5.8", 255), Leaf("5.9", 1), Leaf("5.12", 1),
        ] + allRates)
    }

    /// The same two for a lower limit (26.4), field by field: the rates above it
    /// are the limit, the one below it stays, and nothing else is another. And
    /// the normal ones are what they were, byte for byte.
    func testALowerLimitChangesTheRatesAndNothingElse() throws {
        let normal = try XCTUnwrap(MediaProposals.own())
        let limit = ARDLimits.standard.lowPictureBits
        let lower = try XCTUnwrap(normal.limited(to: limit))
        XCTAssertEqual(lower.names, normal.names)
        for (made, was, inside) in [(lower.sound, normal.sound, ["3", "9"]),
                                    (lower.picture, normal.picture, ["5", "5.3", "5.3.2", "9"])] {
            let (read, before) = (try ReadProposal(made), try ReadProposal(was))
            XCTAssertEqual([read.call, "\(read.mode)", "\(read.source)"], [before.call, "\(before.mode)", "\(before.source)"])
            XCTAssertEqual(read.names, before.names)
            XCTAssertEqual(try MediaPlay.rates(before), [60_000_000, 20_000_000, 40_000_000, 6_000_000, 100_000_000,
                                                         75_000_000])
            XCTAssertEqual(try MediaPlay.rates(read), [8_000_000, 8_000_000, 8_000_000, 6_000_000, 8_000_000, 8_000_000])
            let leaves = try WireReader.leaves(of: read.message, inside: Set(inside))
            let old = try WireReader.leaves(of: before.message, inside: Set(inside))
            XCTAssertEqual(leaves.map(\.way), old.map(\.way))
            XCTAssertEqual(leaves.filter { $0.way != "9.2" }, old.filter { $0.way != "9.2" })
        }
        // A limit above all of them changes nothing, and one more is made of the
        // first pair as well as of a lower one.
        for again in [normal.limited(to: 100_000_000), lower.limited(to: .max)] {
            let again = try XCTUnwrap(again)
            XCTAssertEqual(try ReadProposal(again.sound).message, try ReadProposal(normal.sound).message)
            XCTAssertEqual(try ReadProposal(again.picture).message, try ReadProposal(normal.picture).message)
        }
    }

    /// Nobody here knows what is in those from outside, whatever they name.
    func testProposalsFromOutsideHaveNoLowerLimit() throws {
        XCTAssertNil(MediaPlay.proposals.limited(to: 8_000_000))
        let own = try XCTUnwrap(MediaProposals.own())
        XCTAssertNil(MediaProposals(sound: own.sound, picture: own.picture, names: own.names).limited(to: 8_000_000))
        XCTAssertNil(MediaProposals(sound: own.sound, picture: own.picture, names: nil).limited(to: 8_000_000))
    }

    /// Nothing but the random numbers makes one pair differ from another: no
    /// clock and no counter.
    func testTheSameRandomNumbersMakeTheSameProposals() throws {
        let bytes = (0..<40).map { UInt8($0 &* 5 &+ 3) }
        let first = try own(Drawn(bytes).random)
        Thread.sleep(forTimeInterval: 0.01)
        let second = try own(Drawn(bytes).random)
        XCTAssertEqual(first.sound.message, second.sound.message)
        XCTAssertEqual(first.picture.message, second.picture.message)
        XCTAssertEqual([first.sound.call, first.picture.call], [second.sound.call, second.picture.call])
    }

    // MARK: The random numbers

    func testTheCallIdentifiersAreRandomUUIDsOfVersionFour() throws {
        for byte in [0x00, 0xff] as [UInt8] {
            // The two sources first, which must be good ones.
            let made = try own(Drawn([1, 2, 3, 4, 5, 6, 7, 8] + [UInt8](repeating: byte, count: 32)).random)
            XCTAssertEqual(made.sound.call, byte == 0 ? "00000000-0000-4000-8000-000000000000"
                                                      : "FFFFFFFF-FFFF-4FFF-BFFF-FFFFFFFFFFFF")
        }
        var seen: Set<String> = []
        for _ in 0..<50 {
            let made = try own()
            for call in [made.sound.call, made.picture.call] {
                XCTAssertEqual(UUID(uuidString: call)?.uuidString, call)
                let digits = Array(call.filter { $0 != "-" })
                XCTAssertEqual(digits[12], "4")
                XCTAssertTrue("89AB".contains(digits[16]), call)
                seen.insert(call)
            }
        }
        XCTAssertEqual(seen.count, 100)
    }

    /// 27 and 21.2: not zero, not alike, and drawn again until that is so.
    func testASourceIsNeitherZeroNorTheOtherFlows() throws {
        let none: [UInt8] = [0, 0, 0, 0], one: [UInt8] = [0, 0, 0, 1], two: [UInt8] = [0x80, 0, 0, 0]
        let calls = [UInt8](repeating: 9, count: 32)
        let numbers = Drawn(none + none + one + one + none + one + two + calls)
        let made = try own(numbers.random)
        XCTAssertEqual([made.sound.source, made.picture.source], [1, 0x8000_0000])
        XCTAssertEqual(numbers.left, 0)
        // The last draw that row 100 allows, for each.
        let most = ARDLimits.standard.sourceDraws
        func bad(_ block: [UInt8], _ count: Int) -> [UInt8] { (0..<count).flatMap { _ in block } }
        XCTAssertNoThrow(try own(Drawn(bad(none, most - 1) + one + bad(one, most - 1) + two + calls).random))
        XCTAssertNil(MediaProposals.own(random: Drawn(bad(none, most) + one + two + calls).random))
        XCTAssertNil(MediaProposals.own(random: Drawn(one + bad(one, most) + two + calls).random))
    }

    /// A generator that says it works and always gives the same must not keep
    /// a session waiting for ever.
    func testAGeneratorThatFailsOrIsStuckGivesNoProposals() {
        XCTAssertNil(MediaProposals.own(random: { _ in false }))
        for byte in [0, 7] as [UInt8] {
            XCTAssertNil(MediaProposals.own(random: { buffer in
                buffer.initializeMemory(as: UInt8.self, repeating: byte)
                return true
            }), "always \(byte)")
        }
        // It fails at each of the four draws in turn, having written the
        // bytes all the same.
        for failing in 0..<4 {
            let draws = Mutex(0)
            XCTAssertNil(MediaProposals.own(random: { buffer in
                draws.withLock { draws in
                    buffer.initializeMemory(as: UInt8.self, repeating: UInt8(draws + 1))
                    draws += 1
                    return draws - 1 != failing
                }
            }), "draw \(failing)")
            XCTAssertEqual(draws.withLock { $0 }, failing + 1, "nothing is drawn after a failure")
        }
    }

    // MARK: What becomes of them

    func testAnOfferTakesThemAndNothingThatPrintsThemShowsThem() throws {
        let made = try XCTUnwrap(MediaProposals.own())
        let offer = try XCTUnwrap(MediaOffer(soundProposal: made.sound, pictureProposal: made.picture,
                                             limits: .standard))
        XCTAssertEqual(offer.message().count, 220 + made.sound.count + made.picture.count)
        XCTAssertLessThan(made.sound.count + made.picture.count, 2_000)
        var dumped = ""
        dump(made, to: &dumped)
        let expected = "proposals of \(made.sound.count) and \(made.picture.count) bytes, with identifiers"
        for text in ["\(made)", String(reflecting: made), dumped] {
            XCTAssertTrue(text.contains(expected), text)
            XCTAssertFalse(text.contains("\(made.names?.picture ?? 0)"), text)
        }
    }

    // MARK: The writer and the reader

    func testNumbersAndLengthsOfEverySizeAreReadAsTheyWereWritten() throws {
        let numbers: [UInt32] = [0, 1, 127, 128, 300, 16_383, 16_384, 2_097_151, 2_097_152, 268_435_455,
                                 268_435_456, .max]
        var message = WireMessage()
        // Field 16 is the first whose tag needs two bytes.
        for (index, number) in numbers.enumerated() { message.add(UInt32(index) + 10, number) }
        XCTAssertEqual(try WireReader.fields(of: message.bytes), numbers.enumerated().map { index, number in
            WireReader.Field(number: UInt64(index) + 10, value: .number(UInt64(number)))
        })
        for count in [0, 1, 63, 64, 100, 8_192] {
            var inner = WireMessage()
            for _ in 0..<count { inner.add(1, 1) }
            var outer = WireMessage()
            outer.add(2, inner)
            outer.add(3, 5)
            XCTAssertEqual(try WireReader.fields(of: outer.bytes), [
                WireReader.Field(number: 2, value: .bytes((0..<count).flatMap { _ in [8, 1] as [UInt8] })),
                WireReader.Field(number: 3, value: .number(5)),
            ])
        }
    }

    /// The reader these tests trust, against bytes put together by hand from
    /// the guide's rules.
    func testTheReaderReadsWhatTheGuideSaysAndRefusesTheRest() throws {
        typealias Field = WireReader.Field
        XCTAssertEqual(try WireReader.fields(of: []), [])
        // Field 4, kind 0: 4 * 8 = 0x20. 7,807 is 60 * 128 + 127.
        XCTAssertEqual(try WireReader.fields(of: hex("20 ff3c")), [Field(number: 4, value: .number(7_807))])
        // The same number written longer than it has to be.
        XCTAssertEqual(try WireReader.fields(of: hex("20 ffbc00")), [Field(number: 4, value: .number(7_807))])
        // Field 5, kind 2, three bytes; then field 5 again, empty.
        XCTAssertEqual(try WireReader.fields(of: hex("2a 03 010203 2a 00")),
                       [Field(number: 5, value: .bytes([1, 2, 3])), Field(number: 5, value: .bytes([]))])
        XCTAssertEqual(try WireReader.fields(of: hex("08 ffffffffffffffffff01")),
                       [Field(number: 1, value: .number(.max))])
        for bad in ["20", "20 ff", "2a 03 0102", "2a", "00 01", "02 00", "21 0102030405060708", "25 01020304",
                    "23", "24", "a0", "08 ffffffffffffffffffff01"] {
            XCTAssertThrowsError(try WireReader.fields(of: hex(bad)), bad) { XCTAssertTrue($0 is WireReader.Bad) }
        }
    }
}
