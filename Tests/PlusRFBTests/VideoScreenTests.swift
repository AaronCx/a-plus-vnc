import CoreVideo
import Foundation
import RemoteCore
import Synchronization
import XCTest
@testable import PlusRFB

/// What a session driver whose host sends video gets from the link
/// (docs/protocol/ard.md 29.5): the way to the frame sink and its turns with
/// the surface, the path, news from other threads, the end, and a message
/// that is wiped.
@MainActor
final class VideoScreenTests: XCTestCase {
    /// Lines from any thread.
    private final class Log: Sendable {
        private let lines = Mutex<[String]>([])
        func add(_ line: String) { lines.withLock { $0.append(line) } }
        var all: [String] { lines.withLock { $0 } }
    }

    /// Writes down the calls of the frame sink, those for video included.
    private final class Sink: RemoteFrameSink {
        let log = Log()
        let canShowVideo: Bool
        /// Called on the lane at the end of each update.
        let atTheEnd: @Sendable () -> Void
        init(canShowVideo: Bool = true, atTheEnd: @escaping @Sendable () -> Void = {}) {
            self.canShowVideo = canShowVideo
            self.atTheEnd = atTheEnd
        }

        func attach(source: AnyObject) { log.add("attach") }
        func framebufferDidChange(_ surface: any RemoteFrameSurface, source: AnyObject) {
            log.add("change \(surface.pixelWidth)x\(surface.pixelHeight)")
        }
        func framebufferDidUpdate(_ surface: any RemoteFrameSurface, x: Int, y: Int, width: Int, height: Int,
                                  source: AnyObject) {
            log.add("update \(x),\(y) \(width)x\(height)")
        }
        func framebufferUpdateDidEnd(source: AnyObject) {
            log.add("end")
            atTheEnd()
        }
        func detach(source: AnyObject) { log.add("detach") }
        func videoPictureDidArrive(_ picture: RemoteVideoPicture, source: AnyObject) {
            log.add("video \(picture.timeStamp)")
        }
        func videoDidEnd(source: AnyObject) { log.add("video end") }
    }

    /// Does what the test says at the start, and writes down what it hears.
    private final class Driver: SessionDriver {
        typealias Act = @Sendable (SessionContext) -> [SessionEffect]
        let log: Log
        let start: Act
        /// The same for each piece of news, and for each item.
        let hears: Act
        let frames: Act

        init(log: Log, start: @escaping Act, hears: @escaping Act, frames: @escaping Act) {
            self.log = log
            self.start = start
            self.hears = hears
            self.frames = frames
        }

        func begin(_ context: SessionContext) -> [SessionEffect] {
            [.flow(.hostDrivesUpdates(canStop: false)), .post(.framebufferSize(context.framebufferSize)),
             .post(.established([.updateStatistics], isAppleHost: false)), .connected] + start(context)
        }

        func framed(_ item: SessionItem, _ context: SessionContext) -> [SessionEffect] { frames(context) }

        func pictureBegan(_ context: SessionContext) -> [SessionEffect] { [] }
        func timerFired(_ timer: Int, _ context: SessionContext) -> [SessionEffect] { [] }
        func pictureShown(_ context: SessionContext) -> [SessionEffect] {
            log.add("shown")
            return []
        }
        func heard(_ news: any Sendable, _ context: SessionContext) -> [SessionEffect] {
            log.add("heard \(news)")
            return hears(context)
        }
        func ended() { log.add("ended") }
    }

    /// A 4 by 4 desktop at once, in the clear or in records of a 2-byte
    /// length.
    private final class QuickOpening: ConnectionOpening {
        let records: Records?
        let listed: [Int32]
        init(_ hasRecords: Bool, _ listed: [Int32]) {
            records = hasRecords ? Records() : nil
            self.listed = listed
        }

        func consume(_ piece: Data) -> Result<[OpeningAction], RFBFailure> {
            let serverInit = ServerInit(width: 4, height: 4, pixelFormat: .bits32, name: "test",
                                        announcedMajor: 3, announcedMinor: 8, agreedMinor: 8)
            let result = OpeningResult(serverInit: serverInit, records: records, listedEncodings: listed)
            return .success([.finished(result, used: 1)])
        }

        func credentialArrived(_ credential: CredentialBytes?) -> Result<[OpeningAction], RFBFailure> {
            credential?.wipe()
            return .failure(.internalError)
        }
        func computed(_ result: any OpeningComputationResult) -> Result<[OpeningAction], RFBFailure> {
            .failure(.internalError)
        }
        func streamEnded() -> RFBFailure { .closedDuringHandshake(.serverInit) }
        func timeIsUp() -> RFBFailure { .handshakeTimeout(.serverInit) }
        var awaiting: RFBFailure.Step { .serverInit }
        var waitLimit: UInt64? { nil }
        func cancel() {}
    }

    private final class Records: RecordLayer {
        func append(_ bytes: ChunkSlice) {}
        func nextRecord(ledger: ChunkLedger) -> Result<Chunk?, RFBFailure> { .success(nil) }
        func seal(_ message: [UInt8]) -> [UInt8]? {
            message.count > 100 ? nil : [UInt8(message.count >> 8), UInt8(message.count & 0xff)] + message
        }
        var bufferedBytes: Int { 0 }
    }

    /// The scripted stream with a path.
    private final class PathStream: RemoteByteStream {
        let inner: ScriptedStream
        let path: RemoteStreamPath?
        init(_ inner: ScriptedStream, _ path: RemoteStreamPath?) {
            self.inner = inner
            self.path = path
        }
        func start(queue: DispatchSerialQueue, handler: @escaping @Sendable (RemoteByteStreamEvent) -> Void) {
            inner.start(queue: queue, handler: handler)
        }
        func receive(maximumLength: Int) { inner.receive(maximumLength: maximumLength) }
        func send(_ bytes: Data) { inner.send(bytes) }
        func cancel() { inner.cancel() }
    }

    private struct Run {
        let backend: PlusRFBBackend
        let delegate: RecordingDelegate
        let stream: ScriptedStream
        let log: Log
        /// Set by the driver's start.
        let video: Video

        var shown: Int { log.all.filter { $0 == "shown" }.count }
    }

    private final class Video: Sendable {
        private let kept = Mutex<VideoScreen?>(nil)
        private let teller = Mutex<(@Sendable (any Sendable) -> Void)?>(nil)
        var screen: VideoScreen? {
            get { kept.withLock { $0 } }
            set { kept.withLock { $0 = newValue } }
        }
        var tell: (@Sendable (any Sendable) -> Void)? {
            get { teller.withLock { $0 } }
            set { teller.withLock { $0 = newValue } }
        }
    }

    /// `host`: updates the host sends one by one, each when the test releases
    /// it.
    private func run(_ host: [[UInt8]] = [], sink: (any RemoteFrameSink)?, records: Bool = false, path: RemoteStreamPath? = nil,
                     listed: [Int32] = [RFBNumbers.Encoding.raw, RFBNumbers.PseudoEncoding.desktopSize],
                     hears: @escaping Driver.Act = { _ in [] }, frames: @escaping Driver.Act = { _ in [] },
                     start: @escaping Driver.Act = { _ in [] }) -> Run {
        let stream = ScriptedStream([.send([0])] + host.flatMap { [.held, .send($0)] } + [.quiet])
        let log = Log()
        let video = Video()
        let backend = PlusRFBBackend(configuration: PlusRFBConfiguration(host: "example.invalid", port: 5999),
                                     options: .standard, factory: { PathStream(stream, path) },
                                     opening: { _ in QuickOpening(records, listed) },
                                     session: {
                                         Driver(log: log, start: { context in
                                             video.screen = context.video
                                             video.tell = context.tell
                                             return start(context)
                                         }, hears: hears, frames: frames)
                                     })
        let run = Run(backend: backend, delegate: RecordingDelegate(), stream: stream, log: log, video: video)
        backend.delegate = run.delegate
        backend.frameSink = sink
        backend.connect()
        return run
    }

    private func wait(seconds: Double = 60, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
        }
    }

    /// Lets the host send its next update, and waits until the lane is done
    /// with it: one that changes a pixel.
    private func next(_ run: Run) {
        // Before that the script is not where it waits.
        wait { run.delegate.states.contains(.connected) }
        let before = run.shown
        run.stream.release()
        wait { run.shown > before }
        XCTAssertEqual(run.shown, before + 1)
    }

    private func end(_ run: Run) {
        run.backend.disconnect()
        wait { run.delegate.end != nil }
    }

    private nonisolated static func picture(_ number: UInt32) -> RemoteVideoPicture {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_444YpCbCr8BiPlanarFullRange, nil, &made)
        return RemoteVideoPicture(pixelWidth: 16, pixelHeight: 16,
                                  strips: [RemoteVideoPicture.Strip(pixels: made!, firstRow: 0, rowCount: 16)],
                                  matrix: .itu709, timeStamp: number, arrivalTime: 0)!
    }

    private static func update(_ rects: [UInt8], count: UInt8 = 1) -> [UInt8] { [0, 0, 0, count] + rects }
    private static let pixel = rectHeader(0, 0, 1, 1, RFBNumbers.Encoding.raw) + [1, 2, 3, 4]
    private static let empty = rectHeader(0, 0, 0, 0, RFBNumbers.Encoding.raw)
    private static let resize = rectHeader(0, 0, 6, 5, RFBNumbers.PseudoEncoding.desktopSize)

    // MARK: The turns

    /// The surface, video, and the surface again: what the sink hears, in
    /// order, with a new surface made meanwhile.
    func testVideoTakesTheScreenAndTheSurfaceComesBackWhole() {
        let sink = Sink()
        let pixel = Self.update(Self.pixel)
        let run = run([pixel, pixel, Self.update(Self.resize + Self.pixel, count: 2), pixel, pixel, pixel], sink: sink)
        next(run)
        run.video.screen?.show(Self.picture(1))
        wait { sink.log.all.last == "video 1" }
        XCTAssertEqual(sink.log.all, ["attach", "change 4x4", "update 0,0 1x1", "end", "video 1"])
        // Decoded, and the driver hears of them; the sink does not.
        next(run)
        next(run)
        run.video.screen?.show(Self.picture(2))
        wait { sink.log.all.last == "video 2" }
        XCTAssertEqual(sink.log.all.suffix(2), ["video 1", "video 2"])
        // The last picture stays until something is drawn.
        run.video.screen?.end()
        run.video.screen?.end()
        next(run)
        XCTAssertEqual(sink.log.all.suffix(5), ["video 2", "video end", "change 6x5", "update 0,0 6x5", "end"])
        next(run)
        XCTAssertEqual(sink.log.all.suffix(3), ["end", "update 0,0 1x1", "end"])
        // No picture follows an end.
        run.video.screen?.show(Self.picture(3))
        next(run)
        XCTAssertEqual(sink.log.all.suffix(3), ["end", "update 0,0 1x1", "end"])
        end(run)
        XCTAssertEqual(sink.log.all.last, "detach")
    }

    /// Without a new surface there is no word of one, and an update without a
    /// changed pixel does not end the last picture.
    func testAnUpdateWithoutPixelsLeavesTheLastPicture() {
        let sink = Sink()
        let pixel = Self.update(Self.pixel)
        let run = run([pixel, Self.update(Self.empty) + pixel], sink: sink)
        next(run)
        run.video.screen?.show(Self.picture(7))
        run.video.screen?.end()
        next(run)
        XCTAssertEqual(sink.log.all, ["attach", "change 4x4", "update 0,0 1x1", "end", "video 7", "video end",
                                      "update 0,0 4x4", "end"])
        end(run)
    }

    /// The end of video that never began.
    func testAnEndWithoutVideoSaysNothing() {
        let sink = Sink()
        let run = run([Self.update(Self.pixel), Self.update(Self.pixel)], sink: sink)
        next(run)
        run.video.screen?.end()
        next(run)
        XCTAssertEqual(sink.log.all, ["attach", "change 4x4", "update 0,0 1x1", "end", "update 0,0 1x1", "end"])
        end(run)
    }

    /// With nothing to decode the pictures arrive all the same, and of those
    /// that wait together the newest is the last one.
    func testPicturesReachAnIdleLane() {
        let sink = Sink()
        let run = run(sink: sink)
        wait { run.video.screen != nil }
        let video = run.video.screen
        DispatchQueue.global().async { for number in 1...50 { video?.show(Self.picture(UInt32(number))) } }
        wait { sink.log.all.contains("video 50") }
        let numbers = sink.log.all.compactMap { $0.hasPrefix("video ") ? Int($0.dropFirst(6)) : nil }
        XCTAssertEqual(numbers.last, 50)
        XCTAssertEqual(numbers, numbers.sorted())
        end(run)
        XCTAssertEqual(sink.log.all.last, "detach")
    }

    func testNoPictureIsShownAfterADisconnect() {
        let sink = Sink()
        let run = run([Self.update(Self.pixel)], sink: sink)
        next(run)
        end(run)
        XCTAssertNotNil(run.video.screen)
        run.video.screen?.show(Self.picture(1))
        run.video.screen?.end()
        wait(seconds: 0.2) { false }
        XCTAssertFalse(sink.log.all.contains("video 1"))
        XCTAssertFalse(sink.log.all.contains("video end"))
    }

    /// Pieces of updates that wait do not hold a picture up: it is shown
    /// before the next of them is decoded.
    func testAPictureGoesAheadOfWhatWaitsForTheLane() {
        let (entered, goesOn) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        let sink = Sink(atTheEnd: {
            entered.signal()
            goesOn.wait()
        })
        let pixel = Self.update(Self.pixel)
        let run = run([pixel + pixel], sink: sink)
        wait { run.delegate.states.contains(.connected) && run.stream.hasOutstandingReceive }
        run.stream.release()
        wait { entered.wait(timeout: .now()) == .success }
        // The link has framed both, because it hears of this behind them.
        run.video.tell?("both")
        wait { run.log.all.contains("heard both") }
        run.video.screen?.show(Self.picture(1))
        goesOn.signal()
        wait { run.shown == 2 }
        wait { sink.log.all.contains("video 1") }
        XCTAssertEqual(sink.log.all, ["attach", "change 4x4", "update 0,0 1x1", "end", "video 1"])
        goesOn.signal()
        end(run)
    }

    /// When a rectangle cannot be decoded the lane is done, also for video, at
    /// once: the link hears of it later, here much later.
    func testNoPictureIsShownBehindAFailure() {
        let (isBlocked, goesOn) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        let sink = SurfaceSink()
        let garbage = Self.update(rectHeader(0, 0, 1, 1, RFBNumbers.Encoding.zrle) + [0, 0, 0, 4, 1, 2, 3, 4])
        let run = run([garbage], sink: sink, listed: [RFBNumbers.Encoding.zrle], hears: { _ in
            isBlocked.signal()
            goesOn.wait()
            return []
        })
        wait { run.delegate.states.contains(.connected) && sink.surface != nil }
        // The lane has the garbage before the link stands still.
        sink.holds = true
        run.video.screen?.show(Self.picture(1))
        wait { sink.entered.wait(timeout: .now()) == .success }
        // The stream's bytes are on the link's queue before the news is.
        wait { run.stream.hasOutstandingReceive }
        run.stream.release()
        run.video.tell?("stand still")
        wait { isBlocked.wait(timeout: .now()) == .success }
        sink.goesOn.signal()
        wait { sink.surface == nil }
        XCTAssertNil(sink.surface, "the lane is done")
        sink.holds = false
        run.video.screen?.show(Self.picture(2))
        wait(seconds: 0.2) { false }
        goesOn.signal()
        wait { run.delegate.end != nil }
        XCTAssertEqual(sink.pictures.withLock { $0 }, [1])
        XCTAssertNotNil(run.delegate.end ?? nil)
    }

    /// Holds the surface weakly, as every sink does, and can stop in the call
    /// for a picture.
    private final class SurfaceSink: RemoteFrameSink, @unchecked Sendable {
        let pictures = Mutex<[UInt32]>([])
        let (entered, goesOn) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        private let lock = NSLock()
        private weak var kept: (any RemoteFrameSurface)?
        private var isHolding = false
        var holds: Bool {
            get { lock.withLock { isHolding } }
            set { lock.withLock { isHolding = newValue } }
        }
        var surface: (any RemoteFrameSurface)? { lock.withLock { kept } }

        let canShowVideo = true
        func attach(source: AnyObject) {}
        func framebufferDidChange(_ surface: any RemoteFrameSurface, source: AnyObject) { lock.withLock { kept = surface } }
        func framebufferDidUpdate(_ surface: any RemoteFrameSurface, x: Int, y: Int, width: Int, height: Int,
                                  source: AnyObject) {}
        func framebufferUpdateDidEnd(source: AnyObject) {}
        func detach(source: AnyObject) {}
        func videoPictureDidArrive(_ picture: RemoteVideoPicture, source: AnyObject) {
            pictures.withLock { $0.append(picture.timeStamp) }
            guard holds else { return }
            entered.signal()
            goesOn.wait()
        }
        func videoDidEnd(source: AnyObject) {}
    }

    // MARK: What a driver knows and hears

    func testADriverKnowsThePathAndWhetherThereIsAScreen() {
        let address = RemoteAddress(bytes: [127, 0, 0, 1])!
        let path = RemoteStreamPath(address: address, ownAddress: address)
        for (sink, stated) in [(Sink?.none, "none"), (Sink(canShowVideo: false), "false"), (Sink(), "true")] {
            let seen = Log()
            let run = run(sink: sink, path: path, start: { context in
                seen.add("\(context.path == path) \(context.video.map { "\($0.canShow())" } ?? "none")")
                return []
            })
            wait { !seen.all.isEmpty }
            XCTAssertEqual(seen.all, ["true \(stated)"])
            end(run)
        }
    }

    func testNewsFromAnotherThreadArrivesInOrderAndNotAfterTheEnd() {
        let tell = Mutex<(@Sendable (any Sendable) -> Void)?>(nil)
        let run = run(sink: nil, start: { context in
            tell.withLock { $0 = context.tell }
            context.tell("first")
            return []
        })
        wait { run.log.all.contains("heard first") }
        for number in 0..<20 { tell.withLock { $0 }?(number) }
        wait { run.log.all.contains("heard 19") }
        XCTAssertEqual(run.log.all, ["heard first"] + (0..<20).map { "heard \($0)" })
        end(run)
        wait { run.log.all.last == "ended" }
        tell.withLock { $0 }?("late")
        wait(seconds: 0.1) { false }
        XCTAssertEqual(run.log.all.suffix(2), ["heard 19", "ended"], "once, and it is the last word")
    }

    /// Whatever ends a session, its driver hears of it.
    func testADriverHearsOfAnEndThatItMadeItself() {
        let run = run(sink: nil, start: { _ in [.fail(.internalError)] })
        wait { run.delegate.end != nil }
        XCTAssertEqual(run.log.all, ["ended"])
    }

    // MARK: Another list

    private static let copyRect = rectHeader(0, 0, 1, 1, RFBNumbers.Encoding.copyRect) + [0, 1, 0, 1]
    private nonisolated static let longer = [RFBNumbers.Encoding.copyRect, RFBNumbers.Encoding.raw]

    /// The list and what a driver sends behind it leave in one write, with
    /// nothing between them.
    func testAnotherListAndASecretLeaveTogether() {
        let run = run(sink: nil, records: true,
                      hears: { _ in [.listEncodings(Self.longer), .sendSecret(SecretBytes(Self.secret))] })
        wait { run.video.tell != nil }
        run.video.tell?("go")
        let list = ClientMessage.setEncodings(Self.longer)!
        let both = [0, UInt8(list.count)] + list + [0, 6] + Self.secret
        wait { run.stream.written.count >= both.count }
        XCTAssertEqual(run.stream.writes, [both])
        end(run)
    }

    /// From then on the reader takes what the new list has, and the driver
    /// knows it; before, as ever, it does not.
    func testTheReaderFollowsTheNewestList() {
        for changes in [true, false] {
            let known = Log()
            let run = run([Self.update(Self.copyRect)], sink: nil, hears: { context in
                known.add("\(context.encodings)")
                return changes && known.all.count == 1 ? [.listEncodings(Self.longer)] : []
            })
            wait { run.delegate.states.contains(.connected) }
            run.video.tell?(1)
            run.video.tell?(2)
            wait { known.all.count == 2 }
            XCTAssertEqual(known.all.last, "\(changes ? Self.longer : [RFBNumbers.Encoding.raw, RFBNumbers.PseudoEncoding.desktopSize])")
            run.stream.release()
            wait { run.shown == 1 || run.delegate.end != nil }
            XCTAssertEqual(run.shown, changes ? 1 : 0)
            XCTAssertEqual(run.delegate.end??.category, changes ? nil : .connection)
            end(run)
        }
    }

    /// The reader is at work inside a message: no list changes there.
    func testAListInTheMiddleOfAMessageEndsTheSession() {
        // A cut text, of which the driver hears while it is read.
        let run = run([[3, 0, 0, 0, 0, 0, 0, 1, 0x41]], sink: nil, frames: { _ in [.listEncodings(Self.longer)] })
        wait { run.delegate.states.contains(.connected) }
        run.stream.release()
        wait { run.delegate.end != nil }
        XCTAssertNotNil(run.delegate.end ?? nil)
        XCTAssertEqual(run.stream.written, [])
    }

    // MARK: A message with secrets

    private nonisolated static let secret: [UInt8] = [28, 0, 9, 8, 7, 6]

    func testASecretMessageIsSealedInItsTurnAndWiped() {
        let message = SecretBytes(Self.secret)
        let run = run(sink: nil, records: true,
                      start: { _ in [.send([1]), .sendSecret(message), .send([2])] })
        wait { run.stream.written.count >= 3 + 8 + 3 }
        XCTAssertEqual(run.stream.written, [0, 1, 1, 0, 6] + Self.secret + [0, 1, 2])
        XCTAssertEqual(message.withBytes { Array($0) }, [UInt8](repeating: 0, count: 6))
        end(run)
    }

    func testASecretMessageNeverLeavesInTheClearAndNothingElseGoesInItsPlace() {
        // No records, and one that no record holds.
        for (records, bytes) in [(false, Self.secret), (true, [UInt8](repeating: 5, count: 101))] {
            let message = SecretBytes(bytes)
            let run = run(sink: nil, records: records, start: { _ in [.sendSecret(message)] })
            wait { run.delegate.end != nil }
            XCTAssertEqual(run.stream.written, [])
            XCTAssertNotNil(run.delegate.end ?? nil)
        }
    }
}
