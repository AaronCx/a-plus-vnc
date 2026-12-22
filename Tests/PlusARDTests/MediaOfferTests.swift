import Foundation
import PlusRFB
import Synchronization
import XCTest
@testable import PlusARD

/// Message 28, up (docs/protocol/ard.md 20.3 to 20.5): against the vector of
/// 34.7, read from the notes at run time, and its bounds. The proposals here
/// are made up.
final class MediaOfferTests: XCTestCase {
    typealias Random = @Sendable (UnsafeMutableRawBufferPointer) -> Bool

    /// Hands out these blocks one after another, and fails when one is asked
    /// for in another size or when none is left.
    private static func blocks(_ list: [[UInt8]]) -> Random {
        let left = Mutex(list)
        return { buffer in
            left.withLock { left in
                guard let block = left.first, block.count == buffer.count else { return false }
                left.removeFirst()
                buffer.copyBytes(from: block)
                return true
            }
        }
    }

    private static func counting(from first: UInt8, _ count: Int = 46) -> [UInt8] {
        (0..<count).map { first &+ UInt8($0) }
    }

    /// The identifier and the four keys of 34.7, in the order they are drawn.
    private static let drawn = [counting(from: 0, 16)] + [0x20, 0x50, 0x80, 0xb0].map { counting(from: $0) }

    private func vector() throws -> [UInt8] {
        let lines = try Notes.text().components(separatedBy: "\n")
        let start = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("### 34.7") })
        let open = try XCTUnwrap(lines[start...].firstIndex(of: "```"))
        let close = try XCTUnwrap(lines[(open + 1)...].firstIndex(of: "```"))
        return lines[(open + 1)..<close].flatMap { Notes.hexPairs(Substring($0)) }
    }

    func testTheOfferOfTheNotesByteForByte() throws {
        let vector = try vector()
        XCTAssertEqual(vector.count, 232)
        var offer = try XCTUnwrap(MediaOffer(soundProposal: Array("AUDIO".utf8), pictureProposal: Array("VIDEO-1".utf8),
                                             limits: .standard, random: Self.blocks(Self.drawn)))
        // Version and option bits as the vector has them: what our client
        // sends is the next test's.
        offer.version = UInt16(vector[4]) << 8 | UInt16(vector[5])
        offer.options = MediaOffer.Options(rawValue: vector[6..<10].reduce(0) { $0 << 8 | UInt32($1) })
        XCTAssertEqual(offer.message(), vector)
    }

    func testTheFrontOfWhatOurClientSends() throws {
        let sound = [UInt8](repeating: 0xaa, count: 0x123)
        let picture = [UInt8](repeating: 0xbb, count: 0x234)
        let offer = try XCTUnwrap(MediaOffer(soundProposal: sound, pictureProposal: picture, limits: .standard,
                                             random: Self.blocks(Self.drawn)))
        let message = offer.message()
        XCTAssertEqual(message.count, 220 + 0x123 + 0x234)
        // The option bits with the high byte first, as Apple's viewer sent
        // them: 60 pictures a second, no pointer in the picture.
        XCTAssertEqual(Array(message[0..<20]), hex("1c 00 042f 0003 00000005 0123 0234 0000 00000000"))
        XCTAssertEqual(Array(message[20..<36]), Self.drawn[0])
        XCTAssertEqual(Array(message[36..<82]), Self.drawn[1])
        XCTAssertEqual(Array(message[82..<128]), Self.drawn[2])
        XCTAssertEqual(Array(message[128..<(128 + 0x123)]), sound)
        XCTAssertEqual(Array(message[(128 + 0x123)..<(174 + 0x123)]), Self.drawn[3])
        XCTAssertEqual(Array(message[(174 + 0x123)..<(220 + 0x123)]), Self.drawn[4])
        XCTAssertEqual(Array(message[(220 + 0x123)...]), picture)
        XCTAssertEqual(offer.keys.soundUp.bytes, Self.drawn[1])
        XCTAssertEqual(offer.keys.soundDown.bytes, Self.drawn[2])
        XCTAssertEqual(offer.keys.pictureUp.bytes, Self.drawn[3])
        XCTAssertEqual(offer.keys.pictureDown.bytes, Self.drawn[4])
    }

    func testAnOfferNeedsBothProposalsWithinRow86() throws {
        let most = ARDLimits.standard.mediaProposalBytes
        func offer(_ sound: Int, _ picture: Int) -> MediaOffer? {
            MediaOffer(soundProposal: [UInt8](repeating: 1, count: sound),
                       pictureProposal: [UInt8](repeating: 1, count: picture), limits: .standard)
        }
        XCTAssertNil(offer(0, 5))
        XCTAssertNil(offer(5, 0))
        XCTAssertNil(offer(most + 1, 5))
        XCTAssertNil(offer(5, most + 1))
        // The largest one still fits in one record (row 77).
        let largest = try XCTUnwrap(offer(most, most)).message()
        XCTAssertEqual(largest.count, 220 + 2 * most)
        XCTAssertLessThanOrEqual(largest.count, ARDLimits.standard.recordContentMaximum)
    }

    func testNoOfferIsMadeWhenTheGeneratorFails() {
        for good in 0..<Self.drawn.count {
            XCTAssertNil(MediaOffer(soundProposal: [1], pictureProposal: [2], limits: .standard,
                                    random: Self.blocks(Array(Self.drawn.prefix(good)))), "after \(good) blocks")
        }
    }

    func testEveryKeyOfTheSystemsGeneratorIsNew() throws {
        var seen: Set<[UInt8]> = []
        for _ in 0..<8 {
            let offer = try XCTUnwrap(MediaOffer(soundProposal: [1], pictureProposal: [2], limits: .standard))
            for key in [offer.keys.soundUp, offer.keys.soundDown, offer.keys.pictureUp, offer.keys.pictureDown] {
                XCTAssertEqual(key.count, 46)
                seen.insert(key.bytes)
            }
            seen.insert(offer.identifier)
        }
        XCTAssertEqual(seen.count, 8 * 5)
    }

    /// `message()` makes one copy of the keys, the array it returns. Once
    /// that is wiped, blocks fresh from the allocator, which are not cleared,
    /// hold none of them. Only the largest offer can show it: the system was
    /// seen to clear blocks of up to 32 KiB itself when they are let go. Many
    /// rounds, because a block let go does not come back every time.
    func testAWipedMessageLeavesNoKeyBehind() throws {
        let most = [UInt8](repeating: 1, count: ARDLimits.standard.mediaProposalBytes)
        for round in 0..<20 {
            let offer = try XCTUnwrap(MediaOffer(soundProposal: most, pictureProposal: most, limits: .standard))
            var message = offer.message()
            Digest.wipe(&message)
            message = []
            let keys = [offer.keys.soundUp, offer.keys.soundDown, offer.keys.pictureUp, offer.keys.pictureDown]
            var blocks: [UnsafeMutableRawPointer] = []
            defer { blocks.forEach { free($0) } }
            for size in stride(from: 32_768, through: 65_536, by: 512) {
                for _ in 0..<3 {
                    let block = try XCTUnwrap(malloc(size))
                    blocks.append(block)
                    let found = keys.contains { memmem(block, size, $0.pointer, $0.count) != nil }
                    XCTAssertFalse(found, "in a block of \(size) bytes, round \(round)")
                }
            }
        }
    }

    /// Whatever prints an offer or its keys, or takes them apart, shows
    /// sizes and none of the bytes.
    func testNothingThatPrintsAnOfferShowsWhatIsInIt() throws {
        let offer = try XCTUnwrap(MediaOffer(soundProposal: Array("AUDIO".utf8), pictureProposal: Array("VIDEO-1".utf8),
                                             limits: .standard, random: Self.blocks(Self.drawn)))
        var texts: [String] = []
        func print(_ value: Any) {
            texts.append("\(value)")
            texts.append(String(describing: value))
            texts.append(String(reflecting: value))
            texts.append("\(Optional(value) as Any)")
            texts.append("\([value])")
            var dumped = ""
            dump(value, to: &dumped)
            dump(["key": value], to: &dumped)
            texts.append(dumped)
        }
        print(offer)
        print(offer.keys)
        print(offer.keys.pictureDown)
        struct Holder { let offer: MediaOffer }
        print(Holder(offer: offer))
        for text in texts {
            let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
            for run in Self.drawn + [Array("AUDIO".utf8), Array("VIDEO-1".utf8)] {
                // Four bytes in a row, as numbers and as hexadecimal digits.
                let some = run.prefix(4)
                XCTAssertFalse(text.contains(some.map { "\($0)" }.joined(separator: ", ")), text)
                // `dump` lists an array's elements one a line.
                XCTAssertFalse(lines.contains(some.map { "- \($0)" }.joined(separator: "\n")), text)
                for gap in ["", " "] {
                    let digits = some.map { String(format: "%02x", $0) }.joined(separator: gap)
                    XCTAssertFalse(text.lowercased().contains(digits), text)
                }
            }
            XCTAssertFalse(text.contains("AUDIO") || text.contains("VIDEO-1"), text)
        }
        XCTAssertEqual("\(offer)", "media offer, version 3, options 5, sound 5 bytes, picture 7 bytes")
    }
}
