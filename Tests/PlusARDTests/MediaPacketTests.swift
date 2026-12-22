import Foundation
import XCTest
@testable import PlusARD

/// The header of a media packet (docs/protocol/ard.md 23.1) against the
/// vectors of 34.9, its limits (32.4, rows 56 and 57), and what a datagram
/// is before anybody has checked it (21.1).
final class MediaPacketTests: XCTestCase {
    private var vectors: [String: [UInt8]] = [:]

    override func setUpWithError() throws {
        vectors = try Notes.vectors(after: "### 34.9")
    }

    private func vector(_ name: String) throws -> [UInt8] {
        try XCTUnwrap(vectors[name], name)
    }

    private func refusal(_ bytes: [UInt8]) -> MediaRefusal? {
        do throws(MediaRefusal) {
            _ = try MediaPacket(opened: bytes)
            return nil
        } catch {
            return error
        }
    }

    private func kind(_ bytes: [UInt8], flow: UInt8 = 100, limits: ARDLimits = .standard) -> MediaDatagram? {
        bytes.withUnsafeBytes { MediaDatagram($0, flow: flow, limits: limits) }
    }

    // MARK: The header

    func testAPacketWithoutOptionalParts() throws {
        let packet = try MediaPacket(opened: vector("plain"))
        XCTAssertEqual(packet.header, MediaPacketHeader(payloadType: 100, marker: false, isPadded: false,
                                                        sequence: 0x1234, timeStamp: 90_000, source: 0x0bad_cafe,
                                                        bytes: 12))
        XCTAssertEqual(Array(packet.bytes[packet.content]), try vector("payload"))
    }

    func testAPacketWithEveryOptionalPart() throws {
        let packet = try MediaPacket(opened: vector("every part"))
        XCTAssertEqual(packet.header, MediaPacketHeader(payloadType: 100, marker: true, isPadded: true,
                                                        sequence: 0xffff, timeStamp: 0xffff_fff0, source: 0x0bad_caff,
                                                        bytes: 28))
        XCTAssertEqual(Array(packet.bytes[packet.content]), try vector("payload"))
    }

    func testAnExtensionOfNoWordsIsAllowed() throws {
        var bytes = try vector("plain")
        bytes[0] |= 0x10
        bytes.insert(contentsOf: [0x12, 0x34, 0, 0], at: 12)
        let packet = try MediaPacket(opened: bytes)
        XCTAssertEqual(packet.header.bytes, 16)
        XCTAssertEqual(Array(packet.bytes[packet.content]), try vector("payload"))
    }

    /// Cut anywhere inside its header, a packet is refused and nothing
    /// behind its end is read.
    func testAPacketCutInsideItsHeader() throws {
        let whole = try vector("every part")
        for count in 0..<28 { XCTAssertNotNil(refusal(Array(whole[..<count])), "\(count)") }
        // The header alone has no payload.
        var bare = Array(whole[..<28])
        bare[0] &= ~0x20
        XCTAssertEqual(refusal(bare), .empty)
    }

    func testOtherVersionsAreRefused() throws {
        for version in [0, 1, 3] as [UInt8] {
            var bytes = try vector("plain")
            bytes[0] = bytes[0] & 0x3f | version << 6
            XCTAssertEqual(refusal(bytes), .version)
        }
    }

    func testAnExtensionThatClaimsMoreThanThereIs() throws {
        var bytes = try vector("every part")
        bytes[22] = 0xff
        XCTAssertEqual(refusal(bytes), .headerBeyondEnd)
    }

    func testPaddingThatCannotBe() throws {
        var bytes = try vector("every part")
        bytes[bytes.count - 1] = 0
        XCTAssertEqual(refusal(bytes), .padding)
        // As long as the payload: nothing is left. One byte more: it would
        // begin in the header.
        let behind = UInt8(bytes.count - 28)
        bytes[bytes.count - 1] = behind
        XCTAssertEqual(refusal(bytes), .empty)
        bytes[bytes.count - 1] = behind + 1
        XCTAssertEqual(refusal(bytes), .padding)
        bytes[bytes.count - 1] = behind - 1
        XCTAssertEqual(try MediaPacket(opened: bytes).content.count, 1)
    }

    // MARK: What a datagram is

    func testTheTypeIsReadBesideTheMarker() throws {
        let tag = [UInt8](repeating: 0, count: 10)
        XCTAssertEqual(kind(try vector("plain") + tag), .media)
        XCTAssertEqual(kind(try vector("every part") + tag), .media)
        XCTAssertNil(kind(try vector("plain") + tag, flow: 101))
        for type in 0...255 as ClosedRange<UInt8> {
            var bytes = try vector("plain") + tag
            bytes[1] = type
            let expected: MediaDatagram? = switch type {
            case 100, 228: .media
            case 192, 200...207: .report
            default: nil
            }
            XCTAssertEqual(kind(bytes), expected, "\(type)")
        }
    }

    func testTheSizesOfADatagram() throws {
        let packet = try vector("plain")
        let small = Array(packet[..<13]) + [UInt8](repeating: 0, count: 10)
        XCTAssertEqual(kind(small), .media)
        XCTAssertNil(kind(Array(small.dropLast())))
        XCTAssertEqual(kind(packet + [UInt8](repeating: 0, count: 9_216 - packet.count)), .media)
        XCTAssertNil(kind(packet + [UInt8](repeating: 0, count: 9_217 - packet.count)))
        // A report: row 73.
        let report = try vector("sender report")
        XCTAssertEqual(kind(report), .report)
        XCTAssertEqual(kind(report + [UInt8](repeating: 0, count: 1_500 - report.count)), .report)
        XCTAssertNil(kind(report + [UInt8](repeating: 0, count: 1_501 - report.count)))
        XCTAssertNil(kind([]))
        XCTAssertNil(kind([0x80]))
    }

    func testADatagramOfAnotherVersion() throws {
        var bytes = try vector("plain") + [UInt8](repeating: 0, count: 10)
        bytes[0] = 0x40
        XCTAssertNil(kind(bytes))
    }
}
