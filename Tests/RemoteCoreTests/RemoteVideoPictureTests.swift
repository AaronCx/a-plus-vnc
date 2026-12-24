import CoreVideo
import XCTest
import RemoteCore

/// The second kind of picture and its place in the sink's contract, met
/// from both sides with nothing but RemoteCore.
final class RemoteVideoPictureTests: XCTestCase {
    static let full = kCVPixelFormatType_444YpCbCr8BiPlanarFullRange
    private static let narrow = kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange

    private func pixels(_ width: Int, _ height: Int, _ format: OSType = RemoteVideoPictureTests.full) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, format, nil, &made), kCVReturnSuccess)
        return try XCTUnwrap(made)
    }

    private func picture(
        _ width: Int, _ height: Int, _ strips: [RemoteVideoPicture.Strip]
    ) -> RemoteVideoPicture? {
        RemoteVideoPicture(
            pixelWidth: width, pixelHeight: height, strips: strips, matrix: .itu709, timeStamp: 90_000,
            arrivalTime: 12.5
        )
    }

    /// Four strips of 544 rows, 540 of them shown: what docs/protocol/ard.md
    /// 24.3 calls reading A.
    func testFourPaddedStripsMakeAPicture() throws {
        let strips = try (0..<4).map {
            RemoteVideoPicture.Strip(pixels: try pixels(64, 544), firstRow: $0 * 540, rowCount: 540)
        }
        let made = try XCTUnwrap(picture(64, 2_160, strips))
        XCTAssertEqual(made.pixelWidth, 64)
        XCTAssertEqual(made.pixelHeight, 2_160)
        XCTAssertEqual(made.strips.map(\.firstRow), [0, 540, 1_080, 1_620])
        XCTAssertEqual(made.strips.map(\.rowCount), [540, 540, 540, 540])
        XCTAssertEqual(made.matrix, .itu709)
        XCTAssertTrue(made.isFullRange)
        XCTAssertEqual(made.timeStamp, 90_000)
        XCTAssertEqual(made.arrivalTime, 12.5)
        XCTAssertNil(made.hostTime, "a backend that says nothing of it")
    }

    func testTheHostsTimeIsKept() throws {
        let strip = RemoteVideoPicture.Strip(pixels: try pixels(64, 32), firstRow: 0, rowCount: 32)
        let made = RemoteVideoPicture(
            pixelWidth: 64, pixelHeight: 32, strips: [strip], matrix: .itu709, timeStamp: 1, arrivalTime: 2,
            hostTime: RemoteVideoPicture.HostTime(stream: 3, seconds: 4.5)
        )
        XCTAssertEqual(made?.hostTime, RemoteVideoPicture.HostTime(stream: 3, seconds: 4.5))
    }

    /// The range is that of the pixels themselves, so nobody can say
    /// something else about them.
    func testTheRangeIsThatOfThePixels() throws {
        let strip = RemoteVideoPicture.Strip(pixels: try pixels(64, 32, Self.narrow), firstRow: 0, rowCount: 32)
        XCTAssertEqual(picture(64, 32, [strip])?.isFullRange, false)
    }

    /// A sink draws a picture without looking for holes in it: one that has
    /// any cannot be made.
    func testAPictureWithAHoleCannotBeMade() throws {
        func strip(_ first: Int, _ rows: Int, width: Int = 64, height: Int = 32,
                   format: OSType = RemoteVideoPictureTests.full) throws -> RemoteVideoPicture.Strip {
            RemoteVideoPicture.Strip(pixels: try pixels(width, height, format), firstRow: first, rowCount: rows)
        }
        XCTAssertNotNil(picture(64, 64, [try strip(0, 32), try strip(32, 32)]), "the picture the others are spoilt from")
        XCTAssertNil(picture(64, 64, []), "no strip")
        XCTAssertNil(picture(64, 64, [try strip(0, 32)]), "rows missing at the end")
        XCTAssertNil(picture(64, 64, [try strip(1, 32), try strip(33, 31)]), "a row missing at the top")
        XCTAssertNil(picture(64, 64, [try strip(0, 30), try strip(32, 32)]), "rows missing between two")
        XCTAssertNil(picture(64, 64, [try strip(0, 32), try strip(30, 32)]), "rows twice")
        XCTAssertNil(picture(64, 64, [try strip(32, 32), try strip(0, 32)]), "out of order")
        XCTAssertNil(picture(64, 64, [try strip(0, 64)]), "more rows than the strip has")
        XCTAssertNil(picture(64, 32, [try strip(0, 32), try strip(32, 0)]), "a strip that shows nothing")
        XCTAssertNil(picture(80, 32, [try strip(0, 32)]), "a strip that is too narrow")
        XCTAssertNil(picture(0, 32, [try strip(0, 32)]), "no width")
        XCTAssertNil(picture(64, 32, [try strip(0, 32, format: kCVPixelFormatType_32BGRA)]), "not brightness and colour")
        XCTAssertNil(picture(64, 64, [try strip(0, 32), try strip(32, 32, format: Self.narrow)]), "two ranges")
        XCTAssertNil(picture(64, .max, [try strip(0, 32), try strip(32, .max)]), "a sum past the largest number")
        let five = try (0..<5).map { try strip($0 * 32, 32) }
        XCTAssertNil(picture(64, 160, five), "one strip too many")
        XCTAssertNotNil(picture(64, 128, Array(five.prefix(RemoteVideoPicture.maximumStripCount))))
    }

    /// A sink from before there was video compiles unchanged, says that it
    /// cannot show any, and ignores what it is told of it.
    func testASinkThatKnowsNoVideo() throws {
        final class OldSink: RemoteFrameSink {
            func attach(source: AnyObject) {}
            func framebufferDidChange(_ surface: any RemoteFrameSurface, source: AnyObject) {}
            func framebufferDidUpdate(
                _ surface: any RemoteFrameSurface, x: Int, y: Int, width: Int, height: Int, source: AnyObject
            ) {}
            func framebufferUpdateDidEnd(source: AnyObject) {}
            func detach(source: AnyObject) {}
        }
        let sink: any RemoteFrameSink = OldSink()
        XCTAssertFalse(sink.canShowVideo)
        let strip = RemoteVideoPicture.Strip(pixels: try pixels(64, 32), firstRow: 0, rowCount: 32)
        sink.videoPictureDidArrive(try XCTUnwrap(picture(64, 32, [strip])), source: self)
        sink.videoDidEnd(source: self)
    }

    /// A sink that shows video hears of it through the protocol, may keep
    /// the picture, and may read it later on another thread.
    func testASinkThatShowsVideoMayKeepThePicture() throws {
        final class VideoSink: RemoteFrameSink, @unchecked Sendable {
            var kept: RemoteVideoPicture?
            var ends = 0
            let canShowVideo = true
            func attach(source: AnyObject) {}
            func framebufferDidChange(_ surface: any RemoteFrameSurface, source: AnyObject) {}
            func framebufferDidUpdate(
                _ surface: any RemoteFrameSurface, x: Int, y: Int, width: Int, height: Int, source: AnyObject
            ) {}
            func framebufferUpdateDidEnd(source: AnyObject) {}
            func detach(source: AnyObject) {}
            func videoPictureDidArrive(_ picture: RemoteVideoPicture, source: AnyObject) { kept = picture }
            func videoDidEnd(source: AnyObject) { ends += 1 }
        }
        let video = VideoSink()
        let sink: any RemoteFrameSink = video
        XCTAssertTrue(sink.canShowVideo)
        do {
            let buffer = try pixels(64, 32)
            CVPixelBufferLockBaseAddress(buffer, [])
            CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.storeBytes(of: 77, as: UInt8.self)
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let strip = RemoteVideoPicture.Strip(pixels: buffer, firstRow: 0, rowCount: 32)
            sink.videoPictureDidArrive(try XCTUnwrap(picture(64, 32, [strip])), source: self)
        }
        sink.videoDidEnd(source: self)
        XCTAssertEqual(video.ends, 1)
        let kept = try XCTUnwrap(video.kept)
        let read = expectation(description: "read on another thread")
        DispatchQueue.global().async {
            let buffer = kept.strips[0].pixels
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            XCTAssertEqual(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.load(as: UInt8.self), 77)
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
            read.fulfill()
        }
        wait(for: [read], timeout: 10)
    }
}
