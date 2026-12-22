import Foundation
import RemoteCore
import XCTest
@testable import PlusARD

/// Message 29 (docs/protocol/ard.md 18.2 to 18.4): against the vectors S6,
/// S19 and S20, read from the notes at run time, whose free room is empty,
/// and the size asked for a pane.
final class DisplayRequestTests: XCTestCase {
    private static func size(_ width: Int, _ height: Int) -> RemotePixelSize {
        RemotePixelSize(width: width, height: height)
    }

    // MARK: The message

    func testTheChangeableFormIsVectorS6() throws {
        let mode = DisplayRequest.Mode(pixels: Self.size(1204, 2616), logical: Self.size(602, 1308), rate: 50)
        let request = DisplayRequest(name: "", modes: [mode], form: .changeable)
        XCTAssertEqual(request.message(limits: .standard), try Notes.vector("S6"))
    }

    func testTheFixedFormIsVectorS19AndItsChangesAreS20() throws {
        let pixels = Self.size(2560, 1600)
        let mode = DisplayRequest.Mode(pixels: pixels, logical: pixels, rate: 50)
        var request = DisplayRequest(name: "", modes: [mode], form: .fixed)
        var vector = try Notes.vector("S19")
        XCTAssertEqual(request.message(limits: .standard), vector)
        func change(block: Int) throws {
            let lines = try Notes.text().components(separatedBy: "\n")
            var at = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("**Vector S20**") })
            for _ in 0...(2 * block) { at = try XCTUnwrap(lines[(at + 1)...].firstIndex(of: "```")) }
            while true {
                at += 1
                let words = lines[at].split(separator: " ")
                guard words.first == "at", let offset = Int(words[1]) else { break }
                let bytes = Notes.hexPairs(Substring(words.dropFirst(2).joined(separator: " ")))
                vector.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
            }
        }
        try change(block: 0)
        request.modes = [DisplayRequest.Mode(pixels: pixels, rate: 50)]
        XCTAssertEqual(request.message(limits: .standard), vector)
        try change(block: 1)
        request.form = .changeable
        XCTAssertEqual(request.message(limits: .standard), vector)
    }

    /// The form a Mac was seen to take from Apple's viewer and from a program
    /// of ours: the first bit clear, kind 0 and the 7.
    func testTheFormThatWasSeen() throws {
        let request = DisplayRequest(name: "Example", modes: [DisplayRequest.Mode(pixels: Self.size(2000, 1408))])
        let message = try XCTUnwrap(request.message(limits: .standard))
        XCTAssertEqual(message.count, 196)
        XCTAssertEqual(Array(message[0..<14]), hex("1d00 00c0 0001 0001 00000000 00b8"))
        XCTAssertEqual(Array(message[14..<134]), Array("Example".utf8) + [UInt8](repeating: 0, count: 113))
        // Not changeable, kind 0; 192.4242 and 135.4667 millimetres; the
        // largest size; the mode in use, the one preferred, 7, one mode.
        XCTAssertEqual(Array(message[134..<168]),
                       hex("00000000 00000000 43406c9b 43077777 000007d0 00000580 0000 0000 00000007 0001"))
        XCTAssertEqual(Array(message[168...]), hex("000007d0 00000580 000003e8 000002c0 404e000000000000 00000000"))
    }

    func testSeveralModesNameTheLargestOfEachSideAndTheMillimetresOfTheFirst() throws {
        let modes = [(2000, 1408), (1280, 1856), (2560, 1024), (640, 640), (800, 64)].map {
            DisplayRequest.Mode(pixels: Self.size($0.0, $0.1))
        }
        let message = try XCTUnwrap(DisplayRequest(modes: modes).message(limits: .standard))
        XCTAssertEqual(message.count, 308)
        XCTAssertEqual(Array(message[2..<4]), hex("0130"))
        // Without a name of the caller's, ours.
        XCTAssertEqual(Array(message[14..<134]), Array("PlusRemote".utf8) + [UInt8](repeating: 0, count: 110))
        XCTAssertEqual(Array(message[12..<14]), hex("0128"))
        XCTAssertEqual(Array(message[142..<150]), hex("43406c9b 43077777"))
        XCTAssertEqual(Array(message[150..<158]), hex("00000a00 00000740"))
        XCTAssertEqual(Array(message[166..<168]), hex("0005"))
        XCTAssertEqual(Array(message[280..<296]), hex("00000320 00000040 00000190 00000020"))
    }

    func testANameIsCutBetweenCharactersAndLeavesTheLastByteZero() throws {
        func area(_ name: String) throws -> [UInt8] {
            let request = DisplayRequest(name: name, modes: [DisplayRequest.Mode(pixels: Self.size(640, 640))])
            return Array(try XCTUnwrap(request.message(limits: .standard))[14..<134])
        }
        XCTAssertEqual(try area(String(repeating: "a", count: 119)), [UInt8](repeating: 0x61, count: 119) + [0])
        XCTAssertEqual(try area(String(repeating: "a", count: 500)), [UInt8](repeating: 0x61, count: 119) + [0])
        // 60 letters of 2 bytes: 59 of them fit.
        let cut = try area(String(repeating: "ü", count: 60))
        XCTAssertEqual(cut, Array(String(repeating: "ü", count: 59).utf8) + [0, 0])
        XCTAssertEqual(try area("ab\0cd"), Array("ab".utf8) + [UInt8](repeating: 0, count: 118))
    }

    func testARequestOutsideTheBoundsIsNotMade() {
        func made(_ width: Int, _ height: Int, rate: Double = 60) -> Bool {
            DisplayRequest(modes: [DisplayRequest.Mode(pixels: Self.size(width, height), rate: rate)])
                .message(limits: .standard) != nil
        }
        XCTAssertTrue(made(3840, 2160))
        XCTAssertTrue(made(2160, 3840))
        XCTAssertTrue(made(2, 2))
        XCTAssertFalse(made(3842, 1000))
        XCTAssertFalse(made(1000, 3842))
        XCTAssertFalse(made(3840, 2162))
        XCTAssertFalse(made(1001, 1000))
        XCTAssertFalse(made(1000, 1001))
        XCTAssertFalse(made(0, 1000))
        XCTAssertFalse(made(-2, 1000))
        XCTAssertFalse(made(.max - 1, .max - 1))
        for rate in [0, -60, .nan, .infinity] { XCTAssertFalse(made(1000, 1000, rate: rate)) }
        XCTAssertNil(DisplayRequest(modes: []).message(limits: .standard))
        let mode = DisplayRequest.Mode(pixels: Self.size(640, 640))
        let most = ARDLimits.standard.displayModes
        XCTAssertNotNil(DisplayRequest(modes: Array(repeating: mode, count: most)).message(limits: .standard))
        XCTAssertNil(DisplayRequest(modes: Array(repeating: mode, count: most + 1)).message(limits: .standard))
        // A logical size of nothing, or one above the pixels.
        for logical in [Self.size(0, 320), Self.size(320, 0), Self.size(642, 320), Self.size(320, 642)] {
            let odd = DisplayRequest.Mode(pixels: Self.size(640, 640), logical: logical)
            XCTAssertNil(DisplayRequest(modes: [odd]).message(limits: .standard))
        }
    }

    // MARK: The size for a pane

    private func fitting(_ width: Double, _ height: Double, _ scale: Double) -> RemotePixelSize? {
        DisplayRequest.size(forPane: CGSize(width: width, height: height), scale: scale, limits: .standard)
    }

    func testAPaneGetsItsOwnPixelsWithAHeightInSixtyFours() {
        XCTAssertEqual(fitting(1000, 704, 2), Self.size(2000, 1408))
        // An odd width goes down by one, a height to the next 64.
        XCTAssertEqual(fitting(669, 475.5, 3), Self.size(2006, 1408))
        XCTAssertEqual(fitting(669, 951, 3), Self.size(2006, 2816))
        // A third of a point, as a layout may round it: 1,000 pixels and
        // not 999.
        XCTAssertEqual(fitting(333.3333, 213.3333, 3), Self.size(1000, 640))
        XCTAssertEqual(fitting(500, 64, 1), Self.size(500, 64))
    }

    func testAPaneTooLowForSixtyFourKeepsAnEvenHeight() {
        XCTAssertEqual(fitting(500, 63, 1), Self.size(500, 62))
        XCTAssertEqual(fitting(2, 2, 1), Self.size(2, 2))
    }

    func testAPaneAboveTheLimitIsMadeSmallerInItsShape() throws {
        // 18.4's limit itself, whose height is no multiple of 64.
        XCTAssertEqual(fitting(1920, 1080, 2), Self.size(3840, 2112))
        // One side too long.
        XCTAssertEqual(fitting(7680, 1280, 1), Self.size(3840, 640))
        XCTAssertEqual(fitting(1280, 7680, 1), Self.size(640, 3840))
        // Both within, the area above: 3,600 by 3,600 becomes 2,880 each way.
        XCTAssertEqual(fitting(3600, 3600, 1), Self.size(2880, 2880))
    }

    func testAPaneOfNothingGetsNoSize() {
        for bad in [0, -1, 0.4, .nan, .infinity, -.infinity] {
            XCTAssertNil(fitting(bad, 500, 1), "\(bad)")
            XCTAssertNil(fitting(500, bad, 1), "\(bad)")
            XCTAssertNil(fitting(500, 500, bad == 0.4 ? 0.001 : bad), "\(bad)")
        }
        XCTAssertNil(fitting(1e300, 1e300, 3))
        // So flat that nothing is left of its height.
        XCTAssertNil(fitting(1_000_000, 10, 1))
    }

    /// Over many panes and scales: even, in sixty-fours, within the limit,
    /// never larger than the pane, close to its shape, and always a mode the
    /// request takes.
    func testEverySizeHoldsTheRules() throws {
        let limits = ARDLimits.standard
        for scale in [1, 1.5, 2, 2.625, 3] {
            for width in stride(from: 90.0, through: 2_500, by: 37.3) {
                for height in stride(from: 90.0, through: 2_500, by: 41.7) {
                    let name = "\(width) by \(height) at \(scale)"
                    let size = try XCTUnwrap(fitting(width, height, scale), name)
                    XCTAssertEqual(size.width % 2, 0, name)
                    XCTAssertEqual(size.height % 64, 0, name)
                    XCTAssertLessThanOrEqual(max(size.width, size.height), limits.displaySide, name)
                    XCTAssertLessThanOrEqual(size.width * size.height, limits.displayPixels, name)
                    XCTAssertLessThanOrEqual(Double(size.width), width * scale + 0.01, name)
                    XCTAssertLessThanOrEqual(Double(size.height), height * scale + 0.01, name)
                    // Each side says how much smaller the pane was made at
                    // least; the other lost no more than its rounding, one
                    // pixel at each of two steps and then 64 or 2.
                    let byWidth = Double(size.width) / (width * scale)
                    let byHeight = Double(size.height) / (height * scale)
                    XCTAssertGreaterThan(Double(size.height + 66), height * scale * byWidth, name)
                    XCTAssertGreaterThan(Double(size.width + 4), width * scale * byHeight, name)
                    XCTAssertNotNil(DisplayRequest(modes: [DisplayRequest.Mode(pixels: size)]).message(limits: limits), name)
                }
            }
        }
    }
}
