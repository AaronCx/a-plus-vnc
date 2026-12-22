import CoreVideo
import XCTest
@testable import PlusARD

/// The video that is carried along: the probe's picture in the package and
/// two short streams for the tests. Decoded by whatever decoder the machine
/// has, so these run where no 4:4:4 video can be made.
final class CarriedStripsTests: XCTestCase {
    /// Every decoder has to reach the same pixels, so a sum made on one Mac
    /// holds everywhere.
    func testTheCarriedStreamsDecodeToTheirSums() throws {
        try VideoMachine.needAnyDecoder()
        for (stream, sums) in [(CarriedStrips.small, CarriedStrips.smallSums),
                               (CarriedStrips.tall, CarriedStrips.tallSums)] {
            XCTAssertEqual(stream.strips.count, 12, "three pictures of four strips")
            XCTAssertEqual(try SystemDecoding.decode(stream, hardware: false).map(Pixels.sum), sums)
        }
    }

    /// The picture in the package is the one that was drawn.
    func testTheProbesPictureIsTheDrawing() throws {
        try VideoMachine.needAnyDecoder()
        let picture = EncodedStrips(width: ProbePicture.width, height: ProbePicture.height, sets: ProbePicture.sets,
                                    strips: [ProbePicture.units])
        let pixels = try SystemDecoding.decode(picture, hardware: false)[0]
        XCTAssertTrue(ProbePicture.isShown(by: pixels))
        XCTAssertGreaterThanOrEqual(ProbePicture.samples.count, 6)
        for (x, y, value) in ProbePicture.samples {
            let drawn = Self.probePixel(x, y)
            for (got, wanted) in zip(value, [drawn.0, drawn.1, drawn.2]) {
                XCTAssertLessThanOrEqual(abs(Int(got) - Int(wanted)), 6, "pixel \(x), \(y)")
            }
        }
    }

    static func probePixel(_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) {
        if (64..<128).contains(x), (64..<128).contains(y) {
            return x % 2 == 0 ? (128, 60, 200) : (128, 200, 60)
        }
        return (x < ProbePicture.width / 2 ? 0 : 255, 128, 128)
    }

    /// Makes the carried video again and prints it, to be put in place of
    /// `ProbePicture`'s and `CarriedStrips`' numbers. By hand:
    /// `PLUSARD_MAKE_STRIPS=1 swift test --filter CarriedStripsTests`. Units of
    /// type 39, which carry no picture, are left out.
    func testPrintTheCarriedStreams() throws {
        guard ProcessInfo.processInfo.environment["PLUSARD_MAKE_STRIPS"] == "1" else {
            throw XCTSkip("a tool, not a test: PLUSARD_MAKE_STRIPS=1 runs it")
        }
        func hex(_ unit: [UInt8]) -> String { unit.map { String(format: "%02x", $0) }.joined() }
        func text(_ units: [[UInt8]]) -> String { "[" + units.map { "\"\(Data($0).base64EncodedString())\"" }.joined(separator: ", ") + "]" }

        func pictureOnly(_ made: EncodedStrips) -> EncodedStrips {
            var strips = made
            strips.strips = made.strips.map { $0.filter { StripDecoder.type(of: $0) != 39 } }
            return strips
        }

        let probe = pictureOnly(try StripEncoder.encode(width: ProbePicture.width, height: ProbePicture.height, count: 1,
                                            quality: 0.9) { buffer, _ in Pixels.fill(buffer, Self.probePixel) })
        print("probe sets:", probe.sets.map(hex))
        print("probe units:", probe.strips[0].map(hex), probe.strips[0].reduce(0) { $0 + $1.count }, "bytes")
        let shown = try SystemDecoding.decode(probe, hardware: true)[0]
        for (x, y) in [(10, 10), (785, 224), (786, 224), (1_571, 447), (80, 80), (81, 80), (100, 100), (101, 100)] {
            print("probe sample: (\(x), \(y), \(Pixels.at(x, y, of: shown))),")
        }
        for (name, height) in [("small", 32), ("tall", 48)] {
            let strips = pictureOnly(try StripEncoder.encode(width: 128, height: height, count: 12, quality: 0.5,
                                                             draw: Pixels.pattern))
            print("carried \(name) sets: \(text(strips.sets)),")
            for units in strips.strips { print("carried \(name) strip: \(text(units)),") }
            print("carried \(name) sums:", try SystemDecoding.decode(strips, hardware: true).map { String(format: "0x%016llx", Pixels.sum($0)) })
        }
        for (width, height) in CarriedStrips.macSizes.map({ ($0.width, $0.height) }) {
            let strips = try StripEncoder.encode(width: width, height: height, count: 1) { buffer, _ in
                Pixels.fill(buffer) { _, _ in (128, 128, 128) }
            }
            print("carried \(width) by \(height) sets: \(text(strips.sets)),")
        }
    }
}
