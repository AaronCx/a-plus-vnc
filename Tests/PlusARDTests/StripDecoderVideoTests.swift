import CoreVideo
import RemoteCore
import Synchronization
import VideoToolbox
import XCTest
@testable import PlusARD

/// The strip decoder with the system's own decoder in it (docs/protocol/ard.md
/// 24 and 25).
///
/// The first tests decode the strips of `CarriedStrips` in software and run
/// on every machine. Those that begin with `VideoMachine.needHardware()` make
/// their streams with this Mac's encoder and need its hardware; on a machine
/// without it they fail or are skipped with a warning, never pass.
final class StripDecoderVideoTests: XCTestCase {
    /// The system's software, which every Mac has.
    static let software: DecoderMaker = {
        VideoToolboxSession.make($0, [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: false])
    }

    // MARK: On every machine

    /// Bytes in, pixels out: the whole way with real strips.
    func testTheCarriedStripsBecomePictures() throws {
        try VideoMachine.needAnyDecoder()
        for (strips, sums, height) in [(CarriedStrips.small, CarriedStrips.smallSums, 128),
                                       (CarriedStrips.tall, CarriedStrips.tallSums, 192),
                                       (CarriedStrips.tall, CarriedStrips.tallSums, 180)] {
            let run = VideoRun(height: height, make: Self.software)
            run.send(strips)
            XCTAssertEqual(run.wait(pictures: 3), ["picture 0", "picture 1", "picture 2"])
            for (index, picture) in run.pictures.enumerated() {
                XCTAssertEqual(picture.strips.map { Pixels.sum($0.pixels) }, Array(sums[index * 4..<index * 4 + 4]))
                XCTAssertEqual(picture.pixelHeight, height)
                XCTAssertEqual(picture.strips.map(\.firstRow), (0..<4).map { $0 * strips.height })
                XCTAssertTrue(picture.isFullRange)
                XCTAssertEqual(picture.matrix, .itu709)
            }
            run.decoder.end()
        }
    }

    /// Bytes nobody made on purpose. Every strip that goes in comes back, so
    /// that the decoder never fills up, and good strips are still decoded
    /// afterwards.
    func testDamagedStripsNeverStopTheDecoder() throws {
        try VideoMachine.needAnyDecoder()
        for seed in 0..<40 as Range<UInt64> {
            var random = SplitMix64Local(seed: seed)
            func pick(_ count: Int) -> Int { Int(random.next() % UInt64(count)) }
            var limits = ARDLimits.standard
            limits.undecodedWait = 600_000_000_000
            limits.undecodedFirstWait = 600_000_000_000
            limits.decoderSessionSpacing = 0
            let run = VideoRun(height: 128, limits: limits, make: Self.software)
            for index in 0..<24 {
                var units = CarriedStrips.small.units(index % 12)
                let unit = pick(units.count)
                switch pick(4) {
                case 0: units[unit][pick(units[unit].count)] ^= 1 << UInt8(pick(8))
                case 1: units[unit].removeLast(pick(units[unit].count))
                case 2: units.swapAt(0, unit)
                default: break
                }
                run.give(units, picture: index / 4, place: index % 4)
            }
            run.waitUntilEmpty("DamagedStrips:\(seed)")
            // Damaged sets may say a size that is not the picture's, which is
            // the end of video and rightly so.
            if case .failed(.wrongSize)? = run.events.last { continue }
            run.send(CarriedStrips.small, from: 100)
            let told = run.wait(for: "picture 102")
            // Where nothing is decoded at all, one seed's ten seconds are enough.
            guard told.last == "picture 102" else {
                return XCTFail("DamagedStrips:\(seed): \(told.suffix(3))")
            }
            run.decoder.end()
        }
    }

    // MARK: With the hardware

    /// Every pixel is what the system's decoder makes of the strips without
    /// us in between, in both ranges: 444f is always given out.
    func testPicturesAreExact() throws {
        try VideoMachine.needHardware()
        for format in [StripEncoder.fullRange, StripEncoder.narrowRange] {
            let strips = try StripEncoder.encode(width: 1_572, height: 448, count: 24, format: format,
                                                 draw: Pixels.pattern)
            let sums = try SystemDecoding.decode(strips, hardware: true).map(Pixels.sum)
            let run = VideoRun(width: 1_572, height: 1_792)
            run.send(strips)
            XCTAssertEqual(run.wait(pictures: 6), (0..<6).map { "picture \($0)" })
            XCTAssertEqual(run.pictures.flatMap { $0.strips.map { Pixels.sum($0.pixels) } }, sums)
            XCTAssertTrue(run.pictures.allSatisfy(\.isFullRange))
            run.decoder.end()
        }
    }

    /// The three sizes a Mac was seen to send, cut as it cuts them (24.3):
    /// strips of a full number of 16 rows, and white padding below the last
    /// row of the picture. Every row is where it was drawn, and no padding is
    /// shown.
    func testEveryRowIsWhereItWasDrawn() throws {
        try VideoMachine.needHardware()
        // Another brightness every four rows, which comes again after 160.
        func brightness(_ row: Int) -> Int { 40 + row / 4 % 40 * 4 }
        for (width, height, rows) in [(3_840, 2_160, 544), (2_880, 1_800, 464), (2_000, 1_408, 352)] {
            let strips = try StripEncoder.encode(width: width, height: rows, count: 4, quality: 0.9) { buffer, place in
                for plane in 0..<2 {
                    guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { continue }
                    let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                    for row in 0..<rows {
                        let shown = place * rows + row
                        memset(base + row * stride, plane == 1 ? 128 : Int32(shown < height ? brightness(shown) : 255), stride)
                    }
                }
            }
            let run = VideoRun(width: width, height: height)
            run.send(strips)
            _ = run.wait(pictures: 1)
            let picture = try XCTUnwrap(run.pictures.first, "\(width) by \(height): \(run.told)")
            XCTAssertEqual(picture.strips.map(\.firstRow), (0..<4).map { $0 * rows })
            XCTAssertEqual(picture.strips.reduce(0) { $0 + $1.rowCount }, height)
            var wrong: [Int] = []
            for strip in picture.strips {
                for row in 0..<strip.rowCount {
                    let value = Int(Pixels.at(width / 2, row, of: strip.pixels)[0])
                    if abs(value - brightness(strip.firstRow + row)) > 2 { wrong.append(strip.firstRow + row) }
                }
            }
            XCTAssertEqual(wrong, [], "\(width) by \(height)")
            run.decoder.end()
        }
    }

    /// The matrix comes from the stream, and 709 stands in when it is silent.
    func testTheMatrixIsTheStreams() throws {
        try VideoMachine.needHardware()
        let cases: [(CFString?, RemoteVideoPicture.Matrix)] = [
            (kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4, .itu601),
            (kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2, .itu709),
            (kCMFormatDescriptionYCbCrMatrix_ITU_R_2020, .itu2020),
            (nil, .itu709),
        ]
        for (named, matrix) in cases {
            let strips = try StripEncoder.encode(width: 256, height: 64, count: 4, matrix: named, draw: Pixels.pattern)
            let run = VideoRun(width: 256, height: 256)
            run.send(strips)
            _ = run.wait(pictures: 1)
            XCTAssertEqual(run.pictures.first?.matrix, matrix, "\(String(describing: named))")
            run.decoder.end()
        }
    }

    /// One strip is lost on the way (25.4, second row): the strips after it
    /// fail, no broken picture is shown, a key picture is asked for, and
    /// from it on all is well, in the same session.
    func testALostStripAndTheKeyPictureAfterIt() throws {
        try VideoMachine.needHardware()
        let strips = try StripEncoder.encode(width: 640, height: 128, count: 48, keyEvery: 24, draw: Pixels.pattern)
        let sums = try SystemDecoding.decode(strips, hardware: true).map(Pixels.sum)
        let run = VideoRun(width: 640, height: 512)
        run.send(strips, without: [9])
        let told = run.wait(for: "picture 11")
        XCTAssertEqual(run.pictures.map(\.timeStamp), [0, 1] + (6...11).map { UInt32($0) })
        XCTAssertTrue(told.contains { $0.hasPrefix("key decoder(") }, "\(told)")
        for picture in run.pictures {
            let first = Int(picture.timeStamp) * 4
            XCTAssertEqual(picture.strips.map { Pixels.sum($0.pixels) }, Array(sums[first..<first + 4]))
        }
        run.decoder.end()
    }

    /// The encoder never gets some of the strips, as a Mac's does not (24.2):
    /// everything behind them is decoded all the same, exactly, and their
    /// rows are those of the picture before.
    func testStripsThatTheMacLeavesOut() throws {
        try VideoMachine.needHardware()
        let leftOut: [Int: Set<Int>] = [2: [3], 4: [2, 3], 5: [2, 3], 6: [2, 3], 8: [0], 9: [1, 2]]
        let sent = (0..<12).flatMap { picture in
            (0..<4).filter { leftOut[picture]?.contains($0) != true }.map { (picture: picture, place: $0) }
        }
        let strips = try StripEncoder.encode(width: 640, height: 128, count: sent.count, draw: Pixels.pattern)
        let sums = try SystemDecoding.decode(strips, hardware: true).map(Pixels.sum)
        let run = VideoRun(width: 640, height: 512)
        for (index, strip) in sent.enumerated() {
            run.give(strips.units(index), picture: strip.picture, place: strip.place)
            if let places = leftOut[strip.picture], index + 1 == sent.count || sent[index + 1].picture != strip.picture {
                run.decoder.leaveOut(places.sorted(), of: UInt32(strip.picture))
            }
        }
        XCTAssertEqual(run.wait(pictures: 12), (0..<12).map { "picture \($0)" })
        for picture in run.pictures {
            let expected = (0..<4).map { place in
                sums[sent.lastIndex { $0.place == place && $0.picture <= Int(picture.timeStamp) } ?? 0]
            }
            XCTAssertEqual(picture.strips.map { Pixels.sum($0.pixels) }, expected, "picture \(picture.timeStamp)")
        }
        run.decoder.end()
    }

    /// The stream is joined in the middle (first row): nothing is shown
    /// before the key picture.
    func testJoiningInTheMiddle() throws {
        try VideoMachine.needHardware()
        let strips = try StripEncoder.encode(width: 640, height: 128, count: 32, keyEvery: 16, draw: Pixels.pattern)
        let run = VideoRun(width: 640, height: 512)
        run.give(strips.sets, picture: 0, place: 0)
        run.send(strips, without: Set(0..<4))
        let told = run.wait(for: "picture 7")
        XCTAssertEqual(run.pictures.map(\.timeStamp), [4, 5, 6, 7])
        XCTAssertTrue(told.first?.hasPrefix("key decoder(") == true, "\(told)")
        run.decoder.end()
    }

    /// Another resolution in the middle of the session.
    func testANewSizeInTheMiddle() throws {
        try VideoMachine.needHardware()
        let sizes = [(640, 128), (1_280, 256), (640, 128)]
        var limits = ARDLimits.standard
        limits.decoderSessionSpacing = 0
        let run = VideoRun(width: 640, height: 512, limits: limits)
        var sums: [UInt64] = []
        for (index, (width, height)) in sizes.enumerated() {
            let strips = try StripEncoder.encode(width: width, height: height, count: 8, draw: Pixels.pattern)
            sums += try SystemDecoding.decode(strips, hardware: true).map(Pixels.sum)
            run.decoder.expect(size: RemotePixelSize(width: width, height: height * 4))
            run.send(strips, from: index * 2)
            _ = run.wait(pictures: index * 2 + 2)
        }
        XCTAssertEqual(run.told, (0..<6).map { "picture \($0)" })
        XCTAssertEqual(run.pictures.map(\.pixelWidth), [640, 640, 1_280, 1_280, 640, 640])
        XCTAssertEqual(run.pictures.flatMap { $0.strips.map { Pixels.sum($0.pixels) } }, sums)
        run.decoder.end()
    }

    /// The end while the decoder is full, again and again: nothing is told
    /// afterwards, nothing crashes, and everything is let go.
    func testTheEndWhileTheDecoderIsFull() throws {
        try VideoMachine.needHardware()
        let strips = try StripEncoder.encode(width: 1_572, height: 448, count: 24, draw: Pixels.pattern)
        for round in 0..<30 {
            weak var decoder: StripDecoder?
            do {
                let run = VideoRun(width: 1_572, height: 1_792)
                decoder = run.decoder
                run.send(strips)
                usleep(UInt32(round * 1_500))
                run.decoder.end()
                // One event may have been under way.
                run.decoder.queue.sync {}
                let told = run.told.count
                usleep(3_000)
                XCTAssertEqual(run.told.count, told, "round \(round)")
            }
            for _ in 0..<5_000 where decoder != nil { usleep(1_000) }
            XCTAssertNil(decoder, "round \(round)")
        }
    }

    // MARK: Measured

    /// 60 pictures of four strips a second for five seconds, at the largest
    /// size and the phone's. By hand, because a machine that has other work
    /// at the time is no measure; `docs/benchmarks.md` has the command.
    func testThePace() throws {
        guard ProcessInfo.processInfo.environment["PLUSRFB_BENCH"] == "1" else {
            throw XCTSkip("a measurement: PLUSRFB_BENCH=1 runs it")
        }
        try VideoMachine.needHardware()
        for (width, height) in [(3_840, 540), (2_560, 400), (1_572, 448)] {
            let strips = try StripEncoder.encode(width: width, height: height, count: 240, quality: 0.6,
                                                 keyEvery: 240, draw: Pixels.pattern)
            let run = VideoRun(width: width, height: height * 4)
            var longest: UInt64 = 0
            let start = DispatchTime.now().uptimeNanoseconds
            for picture in 0..<300 {
                let due = start + UInt64(picture) * 1_000_000_000 / 60
                while DispatchTime.now().uptimeNanoseconds < due { usleep(200) }
                let before = DispatchTime.now().uptimeNanoseconds
                for place in 0..<4 {
                    run.give(strips.units((picture * 4 + place) % 240), picture: picture, place: place, arrival: before)
                }
                longest = max(longest, DispatchTime.now().uptimeNanoseconds - before)
            }
            _ = run.wait(for: "picture 299")
            let waits = run.waits.map { Double($0) / 1e6 }.sorted()
            XCTAssertEqual(waits.count, 300)
            guard !waits.isEmpty else { continue }
            print(String(
                format: "bench-row: %dx%d, %d pictures; arrival to picture median %.2f ms, 95%% %.2f, most %.2f; "
                    + "the caller at most %.3f ms for four strips",
                width, height, waits.count, waits[waits.count / 2], waits[waits.count * 95 / 100], waits[waits.count - 1],
                Double(longest) / 1e6
            ))
            run.decoder.end()
        }
    }
}

/// A strip decoder with the system's decoder, real time and a list of what
/// it told.
final class VideoRun: Sendable {
    private struct Heard {
        var events: [StripDecoder.Event] = []
        /// From arrival to picture, in nanoseconds.
        var waits: [UInt64] = []
    }
    private final class Record: Sendable {
        let heard = Mutex(Heard())
    }

    private let record = Record()
    let decoder: StripDecoder

    init(width: Int = 128, height: Int, limits: ARDLimits = .standard,
         make: @escaping DecoderMaker = VideoToolboxSession.hardware) {
        let record = record
        decoder = StripDecoder(size: RemotePixelSize(width: width, height: height), limits: limits, make: make) { event in
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            record.heard.withLock {
                $0.events.append(event)
                if case .picture(let picture) = event {
                    $0.waits.append(now &- UInt64(picture.arrivalTime * 1e9))
                }
            }
        }
    }

    func give(_ units: [[UInt8]], picture: Int, place: Int, arrival: UInt64? = nil) {
        decoder.decode(StripDecoder.Strip(
            units: units, place: place, timeStamp: UInt32(picture),
            arrival: arrival ?? clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        ))
    }

    /// Four strips to a picture, the first with time stamp `first`; not those
    /// whose numbers are in `lost`.
    func send(_ strips: EncodedStrips, from first: Int = 0, without lost: Set<Int> = []) {
        for index in strips.strips.indices where !lost.contains(index) {
            give(strips.units(index), picture: first + index / 4, place: index % 4)
        }
    }

    var events: [StripDecoder.Event] { record.heard.withLock { $0.events } }
    var waits: [UInt64] { record.heard.withLock { $0.waits } }
    var told: [String] { events.map(StripRun.words(for:)) }
    var pictures: [RemoteVideoPicture] {
        events.compactMap { if case .picture(let picture) = $0 { picture } else { nil } }
    }

    /// What was told once so many pictures have come, or after ten seconds.
    func wait(pictures count: Int) -> [String] { wait { self.pictures.count >= count } }
    /// What was told once this has been, or after ten seconds.
    func wait(for words: String) -> [String] { wait { self.told.contains(words) } }

    private func wait(_ isDone: () -> Bool) -> [String] {
        let end = DispatchTime.now() + 10
        while !isDone(), DispatchTime.now() < end { usleep(1_000) }
        return told
    }

    /// Until nothing waits and nothing is inside.
    func waitUntilEmpty(_ name: String) {
        let end = DispatchTime.now() + 10
        while DispatchTime.now() < end {
            if decoder.queue.sync(execute: { decoder.assumeIsolated { $0.isEmpty } }) { return }
            usleep(1_000)
        }
        XCTFail("\(name): strips are still inside after ten seconds")
    }
}
