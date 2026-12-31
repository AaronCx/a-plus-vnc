import CoreVideo
import Foundation
import RemoteCore
import Synchronization
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// The switch to video and back, step by step on a clock of the test's own
/// (docs/protocol/ard.md 29.5): a `StandardSession` with its director, told
/// by hand what a Mac and a receiver would say. The receiver has real sockets
/// on the loopback, to which nobody sends.
@MainActor
final class MediaDirectorTests: XCTestCase {
    private typealias News = MediaDirector.News
    private typealias Reason = RemoteSessionMode.VideoFailure
    private static let second: UInt64 = 1_000_000_000
    private static let answer = MediaPlay.data(.answer)

    /// What the frame sink's lane was told.
    private final class Lane: Sendable {
        let words = Mutex<[String]>([])
        let takesVideo = Mutex(true)
        var said: [String] { words.withLock { $0 } }
        var screen: VideoScreen {
            VideoScreen(canShow: { self.takesVideo.withLock { $0 } },
                        show: { _ in self.words.withLock { $0.append("picture") } },
                        end: { self.words.withLock { $0.append("end") } })
        }
    }

    /// A session with video asked for, on a Mac with one display at twice
    /// its points, at the time a test sets.
    private final class Bench {
        let session: StandardSession
        let director: MediaDirector
        let memory: SessionMemory
        let lane = Lane()
        var now: UInt64 = 0
        /// Packets, as the figures of `seconds` have them.
        var lost = 0
        /// For how long the receiver says that the video has run.
        let running = Gathered<UInt64>(0)
        var size = RemotePixelSize(width: 1_440, height: 900)
        private let ledger = ChunkLedger()

        /// `memory`: that of a session before, of the same backend.
        init(limits: ARDLimits = .standard, displaySize: RemotePixelSize? = nil,
             proposals: MediaProposals? = MediaPlay.proposals, memory: SessionMemory? = nil) {
            let memory = memory ?? SessionMemory(displaySize: displaySize)
            self.memory = memory
            let tools = MediaTools(loopbackCounts: true, wantedPorts: PerChannel { _ in 0 }, probe: { _ in },
                                   makeDecoder: ScriptedDecoder().maker, running: { [running] _ in running.value })
            director = MediaDirector(proposals: proposals, tools: tools, memory: memory, limits: limits,
                                     rfbLimits: .standard)
            session = StandardSession(limits: limits, rfbLimits: .standard, quality: .balanced, memory: memory,
                                      director: director)
        }

        deinit { session.ended() }

        var context: SessionContext {
            let serverInit = ServerInit(width: 2_880, height: 1_800, pixelFormat: .bits32, name: "", announcedMajor: 3,
                                        announcedMinor: 889, agreedMinor: 8)
            return SessionContext(serverInit: serverInit, framebufferSize: size, format: .bits32,
                                  encodings: ARDNumbers.standardEncodings, now: now, path: LoopbackKind.ipv4.path,
                                  video: lane.screen)
        }

        private func unit(_ encoding: Int32, _ bytes: [UInt8]) -> SessionItem {
            let header = RectHeader(x: 0, y: 0, width: 0, height: 0, encoding: encoding)
            return .dialect(.extensionUnit(ExtensionUnit(kind: .rectangle(header),
                                                         bytes: Chunk(Data(bytes), ledger: ledger).whole)))
        }

        /// Displays of this many points, numbered from `first`, the pixels at
        /// the host scale one half.
        func layout(_ points: (Int, Int)..., current: UInt32? = nil, first: UInt32 = 1) -> [SessionEffect] {
            func be16(_ value: Int) -> [UInt8] { [UInt8(value >> 8 & 0xff), UInt8(value & 0xff)] }
            func be32(_ value: UInt32) -> [UInt8] { [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) } }
            func f64(_ value: Double) -> [UInt8] {
                (0..<8).map { UInt8(truncatingIfNeeded: value.bitPattern >> (56 - 8 * $0)) }
            }
            let shown = current.map { [points[Int($0 - first)]] } ?? points
            let (across, down) = (shown.reduce(0) { $0 + $1.0 }, shown.map(\.1).max()!)
            size = RemotePixelSize(width: across, height: down)
            var body = be16(5) + be16(across) + be16(down) + be16(across) + be16(down)
            body += be32(current ?? 0xffff_ffff) + be32(4) + be16(1)
            for (index, (width, height)) in points.enumerated() {
                body += f64(2) + f64(0.5) + be32(first + UInt32(index)) + be16(0) + be16(0) + be16(height) + be16(width)
                body += be16(0) + be16(0) + be16(height) + be16(width) + be32(index == 0 ? 1 : 0)
                body += [UInt8](repeating: 0, count: 16)
            }
            return session.framed(unit(ARDNumbers.Encoding.layout, be16(body.count) + body), context)
        }

        func announce(_ data: [UInt8]) -> [SessionEffect] {
            session.framed(unit(ARDNumbers.Encoding.mediaAnnouncement, data), context)
        }

        /// A status notice (10.5).
        func notice(_ number: UInt8) -> [SessionEffect] {
            let bytes: [UInt8] = [0x14, 0, 0, 4, 0, 1, 0, number]
            return session.framed(.dialect(.extensionUnit(ExtensionUnit(
                kind: .message(ARDNumbers.Message.statusNotice), bytes: Chunk(Data(bytes), ledger: ledger).whole))), context)
        }

        func hear(_ news: News) -> [SessionEffect] { session.heard(news, context) }
        func fire(_ timer: Int) -> [SessionEffect] { session.timerFired(timer, context) }

        /// To the first arm and its picture, at 1,440 by 900 points.
        func start(_ points: (Int, Int)...) {
            _ = session.begin(context)
            let points = points.isEmpty ? [(1_440, 900)] : points
            for _ in 0..<2 {
                _ = points.count == 1 ? layout(points[0]) : layout(points[0], points[1], current: 1)
            }
            _ = session.pictureBegan(context)
        }

        /// And to an offer.
        @discardableResult
        func offer(_ points: (Int, Int)...) -> [SessionEffect] {
            _ = points.isEmpty ? start() : points.count == 1 ? start(points[0]) : start(points[0], points[1])
            _ = session.pictureShown(context)
            return hear(.probed(.yes))
        }

        /// And to video on the screen, where nothing waits for a rectangle.
        func show(_ points: (Int, Int)...) {
            _ = points.isEmpty ? offer() : points.count == 1 ? offer(points[0]) : offer(points[0], points[1])
            _ = hear(.firstPacket)
            _ = hear(.firstPicture)
        }
    }

    private func words(_ effects: [SessionEffect]) -> [String] {
        effects.compactMap { effect in
            switch effect {
            case .send(let bytes): "send \(bytes[0])"
            case .listEncodings(let list): "list \(list.count) from \(list[0])"
            case .sendSecret(let message): "offer \(message.count)"
            case .timer(let timer, let wait): "timer \(timer) \(wait / 1_000_000)"
            case .cancelTimer(let timer): "cancel \(timer)"
            case .post(.mode(let mode)): "mode \(mode.name) \(mode.videoFailure?.rawValue ?? "-")"
            case .fail(let failure): "fail \(ARDFailure(failure).map { "\($0.kind)" } ?? "other")"
            default: nil
            }
        }
    }

    private func notes(_ effects: [SessionEffect]) -> [String] {
        effects.compactMap { if case .note(let note) = $0 { "\(note.code): \(note.detail)" } else { nil } }
    }

    /// Offers, and nothing else.
    private func offers(_ effects: [SessionEffect]) -> Int { words(effects).filter { $0.hasPrefix("offer") }.count }

    // MARK: Over

    func testTheOfferWaitsForAPictureOnTheScreenAndForTheProbe() throws {
        let bench = Bench()
        _ = bench.session.begin(bench.context)
        _ = bench.layout((1_440, 900))
        _ = bench.layout((1_440, 900))
        XCTAssertEqual(bench.session.stage, .armed)
        // One that the Mac sent before it was asked is not the first.
        XCTAssertEqual(words(bench.session.pictureShown(bench.context)), [])
        XCTAssertEqual(bench.director.stage, .waiting)
        _ = bench.session.pictureBegan(bench.context)
        XCTAssertEqual(bench.director.stage, .waiting, "begun is not shown")
        XCTAssertEqual(words(bench.session.pictureShown(bench.context)), [])
        XCTAssertEqual(bench.director.stage, .probing)
        XCTAssertEqual(words(bench.session.pictureShown(bench.context)), [])
        let offer = bench.hear(.probed(.yes))
        // The list with 1010, and right behind it the offer: 36 bytes, four
        // keys of 46, and the proposals.
        // And row 105 begins.
        XCTAssertEqual(words(offer), ["list 14 from 1010", "offer \(36 + 4 * 46 + 90 + 170)",
                                      "timer \(StandardSession.Timer.word) 20000"])
        XCTAssertEqual(bench.director.stage, .offered)
        XCTAssertEqual(words(bench.hear(.probed(.yes))), [], "a second word of the probe says nothing")
        XCTAssertEqual(words(bench.hear(.firstPacket)), [])
        XCTAssertEqual(words(bench.hear(.firstPicture)), ["mode High Performance -"])
        XCTAssertEqual(bench.director.stage, .showing)
    }

    func testWithoutALayoutTheOfferWaitsForOne() {
        let bench = Bench()
        _ = bench.session.begin(bench.context)
        _ = bench.fire(StandardSession.Timer.firstLayout)
        XCTAssertEqual(bench.session.stage, .armed)
        _ = bench.session.pictureBegan(bench.context)
        _ = bench.session.pictureShown(bench.context)
        XCTAssertEqual(bench.director.stage, .waiting)
        _ = bench.layout((1_440, 900))
        XCTAssertEqual(bench.director.stage, .probing)
    }

    /// The video goes by the points and the display's own scale (24.3).
    func testTheSizeOfTheVideoIsTheDisplaysOwn() {
        func layout(_ width: Int, _ height: Int, scale: Double?) -> DisplayLayout {
            var layout = DisplayLayout(version: 5, logicalSize: RemotePixelSize(width: width, height: height),
                                       pixelSize: RemotePixelSize(width: 1, height: 1), current: nil, flags: 0,
                                       displays: [])
            if let scale {
                layout.displays = [LayoutDisplay(scale: scale, hostScale: 0.5, id: 1, place: [0, 0, 1, 1],
                                                 pixelPlace: [0, 0, 1, 1], flags: 1)]
            }
            return layout
        }
        func size(_ layout: DisplayLayout) -> [Int]? {
            MediaDirector.videoSize(of: layout).map { [$0.width, $0.height] }
        }
        XCTAssertEqual(size(layout(1_920, 1_080, scale: 2)), [3_840, 2_160])
        XCTAssertEqual(size(layout(1_920, 1_080, scale: 1)), [1_920, 1_080])
        XCTAssertEqual(size(layout(1_001, 667, scale: 1.5)), [1_502, 1_001], "rounded")
        for scale in [0, -1, .nan, .infinity, 17] { XCTAssertNil(size(layout(1_920, 1_080, scale: scale)), "\(scale)") }
        XCTAssertNil(size(layout(0, 1_080, scale: 2)))
        XCTAssertNil(size(layout(1_920, 1_080, scale: nil)), "no display")
    }

    // MARK: Back

    /// Every word of the receiver, and the row of 29.4 it is told as, before
    /// video was on the screen and after.
    func testEveryFailureHasItsReason() {
        let all: [(MediaReceiver.Failure, Reason, Reason)] = [
            (.noAnswer, .notOffered, .notOffered),
            (.nothingCame, .portsClosed, .portsClosed),
            (.noneValid(12), .protocolChanged, .protocolChanged),
            (.noPicture, .unreadable, .unreadable),
            (.unreadable, .unreadable, .unreadable),
            (.newSizeNotShown, .unreadable, .unreadable),
            (.wrongSize(width: 1, height: 2), .unreadable, .unreadable),
            (.stopped, .stopped, .stopped),
            (.cannotDecode(-1), .cannotDecode, .cannotDecode),
            (.decoderUnavailable, .unavailable, .unavailable),
            (.noCipher, .unavailable, .unavailable),
            (.flowEnded(.picture, .refused(65)), .portsClosed, .stopped),
        ]
        for (failure, before, after) in all {
            XCTAssertEqual(MediaDirector.reason(for: failure, wasShowing: false), before, "\(failure)")
            XCTAssertEqual(MediaDirector.reason(for: failure, wasShowing: true), after, "\(failure)")
        }
        XCTAssertEqual(Set(Reason.allCases.map(\.notice)).count, Reason.allCases.count, "a sentence for each")
    }

    /// 29.5: once an offer has left, every end is the end of the session, at
    /// once and with nothing sent, whether the Mac has said something or not
    /// and whether video was here or not. The sink hears nothing of it.
    func testBehindAnOfferEveryEndEndsTheSessionAtOnce() {
        for (failure, reason) in [(MediaReceiver.Failure.noAnswer, Reason.notOffered), (.stopped, .stopped),
                                  (.unreadable, .unreadable)] {
            for said in [[UInt8]?.none, Self.answer, MediaPlay.data(.nonsense), MediaPlay.data(.withoutPicture)] {
                let bench = Bench()
                bench.offer()
                if let said { XCTAssertEqual(words(bench.announce(said)), []) }
                XCTAssertEqual(words(bench.hear(.failed(failure))), ["fail \(ARDFailure.Kind.videoEnded(reason))"])
                XCTAssertEqual(bench.memory.now.videoFailure, reason)
                XCTAssertFalse(bench.memory.now.offersVideo)
            }
            let bench = Bench()
            bench.show()
            XCTAssertNil(bench.memory.now.videoFailure)
            XCTAssertEqual(words(bench.hear(.failed(failure))), ["fail \(ARDFailure.Kind.videoEnded(reason))"])
            XCTAssertEqual(words(bench.hear(.failed(failure))), [], "once")
            XCTAssertEqual(bench.lane.said, [])
            // And no other offer is made, whatever comes before the link has
            // closed.
            XCTAssertEqual(offers(bench.layout((1_000, 600)) + bench.session.pictureShown(bench.context)), 0)
            XCTAssertEqual(words(bench.announce(Self.answer)), [])
        }
    }

    /// A picture is on its way to the sink before anybody hears of the first.
    func testAPictureGoesAheadOfItsNews() throws {
        let lane = Lane()
        let tell: @Sendable (any Sendable) -> Void = { news in
            lane.words.withLock { $0.append((news as? News).map { "\($0)" } ?? "?") }
        }
        guard case .pixels(let pixels) = ScriptedDecoder.pixels(width: 16, height: 16) else { return XCTFail("no pixels") }
        let strips = [RemoteVideoPicture.Strip(pixels: pixels, firstRow: 0, rowCount: 16)]
        let picture = try XCTUnwrap(RemoteVideoPicture(pixelWidth: 16, pixelHeight: 16, strips: strips, matrix: .itu709,
                                                       timeStamp: 1, arrivalTime: 0))
        for event in [.firstPacket, .picture(picture, isFirst: true), .picture(picture, isFirst: false),
                      .rateLowered, .waitsBehindLoss(.unfitting), .failed(.stopped)] as [MediaReceiver.Event] {
            MediaDirector.pass(event, to: lane.screen, tell)
        }
        XCTAssertEqual(lane.said, ["firstPacket", "picture", "firstPicture", "picture", "rateLowered",
                                   "\(News.waitsBehindLoss(.unfitting))", "\(News.failed(.stopped))"])
    }

    /// The figures of the video go to the owner's sink, for as long as there is a
    /// video, and change nothing.
    func testTheFiguresOfTheVideo() {
        let stats = RemoteVideoStats(packetsLost: 1, keyPicturesRequested: [.packetsMissing: 1], keyPicturesReceived: 2,
                                     jitterMilliseconds: 3, longestSilenceMilliseconds: 4)
        func told(_ effects: [SessionEffect]) -> [RemoteVideoStats] {
            effects.compactMap { if case .videoStats(let stats) = $0 { stats } else { nil } }
        }
        let bench = Bench()
        bench.start()
        XCTAssertEqual(told(bench.hear(.stats(stats))), [], "of nothing")
        let showing = Bench()
        showing.show()
        let effects = showing.hear(.stats(stats))
        XCTAssertEqual(told(effects), [stats])
        XCTAssertEqual(effects.count, 1)
        XCTAssertEqual(showing.director.stage, .showing)
        _ = showing.hear(.failed(.stopped))
        XCTAssertEqual(told(showing.hear(.stats(stats))), [], "one that was on its way")
    }

    /// A decoder that does not go on behind a loss: one note for the owner, and
    /// nothing else (26.3, item 14).
    func testADecoderThatDoesNotGoOnBehindALoss() {
        let bench = Bench()
        bench.start()
        XCTAssertEqual(bench.hear(.waitsBehindLoss(.decoder(-12_909))).count, 0, "of nothing")
        bench.show()
        let effects = bench.hear(.waitsBehindLoss(.decoder(-12_909)))
        XCTAssertEqual(effects.count, 1)
        XCTAssertEqual(notes(effects), ["media.loss: a strip behind it was refused, decoder(-12909): from now on all of them wait"])
        XCTAssertEqual(bench.director.stage, .showing)
    }

    // MARK: The picture's lower limit (26.4)

    private static let refusal = MediaPlay.data(.refusal)
    private static let usual: [UInt64] = [60_000_000, 20_000_000, 40_000_000, 6_000_000, 100_000_000, 75_000_000]
    private static let low: [UInt64] = [8_000_000, 8_000_000, 8_000_000, 6_000_000, 8_000_000, 8_000_000]

    /// The rates in each offer among these, those of the sound and of the
    /// picture, which have to be the same.
    private func rates(_ effects: [SessionEffect]) throws -> [[UInt64]] {
        try effects.compactMap { effect in
            guard case .sendSecret(let message) = effect else { return nil }
            let bytes = message.withBytes { Array($0) }
            let (sound, picture) = (Int(bytes[10]) << 8 | Int(bytes[11]), Int(bytes[12]) << 8 | Int(bytes[13]))
            let rates = try MediaPlay.rates(ReadProposal(Array(bytes.suffix(picture))))
            XCTAssertEqual(try MediaPlay.rates(ReadProposal(Array(bytes[128..<(128 + sound)]))), rates)
            return rates
        }
    }

    private func rateNotes(_ effects: [SessionEffect]) -> [String] { notes(effects).filter { $0.hasPrefix("media.rate") } }

    /// A bench with the package's own proposals and its video on the screen, whose
    /// offer was answered.
    private func running(_ proposals: MediaProposals? = .own(), memory: SessionMemory? = nil,
                         limits: ARDLimits = .standard) -> Bench {
        let bench = Bench(limits: limits, proposals: proposals, memory: memory)
        bench.show()
        _ = bench.announce(Self.answer)
        return bench
    }

    /// The figures of so many seconds, with this many packets lost in each; and
    /// what came of the last one, those before it having brought nothing.
    @discardableResult
    private func seconds(_ lost: [Int], _ bench: Bench, line: UInt = #line) -> [SessionEffect] {
        var last: [SessionEffect] = []
        for lost in lost {
            XCTAssertEqual(words(last), [], line: line)
            bench.lost += lost
            bench.now += Self.second
            last = bench.hear(.stats(RemoteVideoStats(packetsLost: bench.lost, keyPicturesRequested: [:], keyPicturesReceived: 1,
                                                      jitterMilliseconds: 0, longestSilenceMilliseconds: 0)))
        }
        return last
    }

    /// One more offer, alone: no list goes with it, and to the session it is no
    /// other display. And then never again.
    func testACrowdedNetworkBringsOneMoreOfferWithTheLowerLimit() throws {
        let bench = running()
        XCTAssertFalse(bench.memory.now.isRateLow)
        let effects = seconds([0, 0, 100, 0, 100], bench)
        XCTAssertEqual(offers(effects), 1)
        XCTAssertEqual(words(effects).count, 1, "\(words(effects))")
        XCTAssertEqual(try rates(effects), [Self.low])
        XCTAssertEqual(rateNotes(effects), ["media.rate: asked for 8000000 bits a second"])
        XCTAssertTrue(notes(effects).contains { $0.hasPrefix("media.offer: ") && $0.hasSuffix("2880x1800") })
        XCTAssertEqual(bench.director.stage, .showing)
        XCTAssertTrue(bench.memory.now.isRateLow)
        // An answer, its video, and more trouble.
        XCTAssertEqual(words(bench.announce(Self.answer)), [])
        XCTAssertEqual(rateNotes(bench.hear(.rateLowered)), ["media.rate: taken"])
        XCTAssertEqual(words(seconds(Array(repeating: 900, count: 60), bench)), [])
        XCTAssertEqual(bench.director.stage, .showing)
        // Nor in another size, where the limit still holds.
        XCTAssertEqual(try rates(bench.layout((1_000, 600))), [Self.low])
        _ = bench.announce(Self.answer)
        _ = bench.hear(.firstPicture)
        XCTAssertEqual(words(seconds(Array(repeating: 900, count: 60), bench)), [])
    }

    /// Nobody can limit what is in proposals from outside.
    func testWithProposalsFromOutsideNothingIsDone() {
        let bench = running(MediaPlay.proposals)
        let effects = seconds(Array(repeating: 900, count: 40), bench)
        XCTAssertEqual(words(effects), [])
        XCTAssertEqual(notes(effects), [])
        XCTAssertFalse(bench.memory.now.isRateLow)
    }

    /// Before the first picture, while another display is offered for, while one
    /// was asked for, while the display sleeps, and before the answer.
    func testSecondsInWhichNothingIsKnownOfTheNetworkDoNotCount() throws {
        let crowd = Array(repeating: 900, count: 8)
        let bench = Bench(proposals: try XCTUnwrap(MediaProposals.own()))
        bench.offer()
        _ = bench.hear(.firstPacket)
        seconds(crowd, bench)
        _ = bench.hear(.firstPicture)
        seconds(crowd, bench)
        _ = bench.announce(Self.answer)
        seconds([900, 900, 900], bench)
        _ = bench.session.ownerRequested(.displaySize(RemotePixelSize(width: 2_000, height: 1_200)), bench.context)
        seconds(crowd, bench)
        XCTAssertEqual(offers(bench.layout((1_000, 600))), 1)
        seconds(crowd, bench)
        _ = bench.announce(Self.answer)
        seconds(crowd, bench)
        _ = bench.hear(.firstPicture)
        _ = bench.notice(5)
        seconds(crowd, bench)
        _ = bench.notice(6)
        seconds(crowd, bench)
        // The layout is here, and the Mac has not said that it waits.
        XCTAssertEqual(offers(bench.layout((1_000, 600))), 0)
        seconds(crowd, bench)
        // It goes on as before. The one crowded second that counted is over.
        _ = bench.fire(MediaDirector.Timer.waking)
        XCTAssertEqual(offers(seconds([900, 900, 900], bench)), 0)
        XCTAssertEqual(offers(seconds([900], bench)), 1)

        // Answered, and nothing on the screen yet.
        let other = Bench(proposals: .own())
        other.offer()
        _ = other.announce(Self.answer)
        seconds(crowd, other)
    }

    /// A refusal, and an answer without the picture: the session goes on, and
    /// nothing more is asked for.
    func testAMacThatWillNotHaveTheLowerLimit() throws {
        for said in [Self.refusal, MediaPlay.data(.withoutPicture)] {
            let bench = running()
            XCTAssertEqual(offers(seconds([0, 0, 900, 900], bench)), 1)
            let effects = bench.announce(said)
            XCTAssertEqual(words(effects), [])
            XCTAssertEqual(rateNotes(effects), ["media.rate: refused"])
            XCTAssertEqual(bench.director.stage, .showing)
            // Behind it one is what it was at any other time.
            XCTAssertEqual(words(bench.announce(Self.refusal)), [])
            XCTAssertEqual(words(seconds(Array(repeating: 900, count: 60), bench)), [])
            XCTAssertEqual(bench.director.stage, .showing)
            // What it would not have is offered no more, neither for another
            // display nor in the next connection. That one can be refused again.
            XCTAssertFalse(bench.memory.now.isRateLow)
            XCTAssertEqual(try rates(bench.layout((1_000, 600))), [Self.usual])
            XCTAssertEqual(words(bench.announce(Self.refusal)), ["fail \(ARDFailure.Kind.videoEnded(.notOffered))"])
            XCTAssertEqual(try rates(Bench(proposals: .own(), memory: bench.memory).offer()), [Self.usual])
        }
    }

    /// Not a word for a minute of trouble, in which nothing is given up, and then
    /// the refusal: it is one like any other.
    func testAMacThatSaysNothingToTheLowerLimit() throws {
        let bench = running()
        seconds([0, 0, 900, 900], bench)
        // What cannot be read is no answer.
        XCTAssertEqual(rateNotes(bench.announce(MediaPlay.data(.nonsense))), [])
        let minute = seconds(Array(repeating: 900, count: 60), bench)
        XCTAssertEqual(words(minute) + rateNotes(minute), [])
        XCTAssertTrue(bench.memory.now.isRateLow)
        let late = bench.announce(Self.refusal)
        XCTAssertEqual(words(late), [])
        XCTAssertEqual(rateNotes(late), ["media.rate: refused"])
        XCTAssertEqual(bench.director.stage, .showing)
        XCTAssertEqual(words(seconds(Array(repeating: 900, count: 60), bench)), [])
        XCTAssertFalse(bench.memory.now.isRateLow)
        XCTAssertEqual(try rates(bench.layout((1_000, 600))), [Self.usual])
    }

    /// Only a refusal takes the lower limit back. One that was passed over, or
    /// whose picture came, stays, whatever else the Mac says of it.
    func testTheLowerLimitStaysUnlessItIsRefused() throws {
        let ignored = running()
        seconds([0, 0, 900, 900], ignored)
        XCTAssertTrue(ignored.memory.now.isRateLow)
        XCTAssertEqual(try rates(ignored.layout((1_000, 600))), [Self.low])

        let taken = running()
        seconds([0, 0, 900, 900], taken)
        _ = taken.hear(.rateLowered)
        XCTAssertEqual(words(taken.announce(Self.refusal)), [])
        XCTAssertTrue(taken.memory.now.isRateLow)
        XCTAssertEqual(try rates(taken.layout((1_000, 600))), [Self.low])

        // Refused, and its picture comes all the same: then it is in force.
        let refused = running()
        seconds([0, 0, 900, 900], refused)
        _ = refused.announce(Self.refusal)
        XCTAssertEqual(rateNotes(refused.hear(.rateLowered)), ["media.rate: taken"])
        XCTAssertTrue(refused.memory.now.isRateLow)
        XCTAssertEqual(try rates(refused.layout((1_000, 600))), [Self.low])
    }

    /// Another display is offered for while the Mac owes the answer to the offer
    /// for the lower limit. That one wins, with the lower limit; and the first
    /// answer is not to it, so a refusal ends nothing. The second one is.
    func testAnotherDisplayWhileTheAnswerIsDue() throws {
        for said in [Self.refusal, Self.answer, MediaPlay.data(.withoutPicture)] {
            let bench = running()
            seconds([0, 0, 900, 900], bench)
            let effects = bench.layout((1_000, 600))
            XCTAssertEqual(try rates(effects), [Self.low])
            XCTAssertEqual(rateNotes(effects), [])
            let first = bench.announce(said)
            XCTAssertEqual(words(first) + rateNotes(first), [])
            XCTAssertEqual(bench.director.stage, .showing)
            // The offer behind it has the lower limit, and may be taken with it.
            XCTAssertTrue(bench.memory.now.isRateLow)
            XCTAssertEqual(words(bench.announce(Self.refusal)), ["fail \(ARDFailure.Kind.videoEnded(.notOffered))"])
        }
    }

    /// A display that came too soon after the last waits for row 70's second, and
    /// the offer for the lower limit is out when it is over.
    func testAnotherDisplayThatIsDueWhileTheAnswerIs() throws {
        var limits = ARDLimits.standard
        limits.mediaRoundSpacing = 10 * Self.second
        let bench = running(limits: limits)
        XCTAssertEqual(offers(bench.layout((1_000, 600))), 1)
        _ = bench.announce(Self.answer)
        _ = bench.hear(.firstPicture)
        XCTAssertEqual(offers(seconds([0, 0, 900, 900], bench)), 1)
        XCTAssertEqual(offers(bench.layout((1_440, 900))), 0)
        XCTAssertEqual(words(bench.announce(Self.refusal)), [])
        bench.now += 10 * Self.second
        // It was refused meanwhile, so this one does without.
        XCTAssertEqual(try rates(bench.fire(MediaDirector.Timer.nextRound)), [Self.usual])
        XCTAssertEqual(words(bench.announce(Self.answer)), [])
        XCTAssertEqual(words(bench.hear(.firstPicture)), [])
        XCTAssertEqual(bench.director.stage, .showing)
    }

    /// Layouts that change nothing, and a display that sleeps and wakes, while
    /// it is out.
    func testADisplayThatSleepsWhileTheAnswerIsDue() throws {
        for isAnswered in [false, true] {
            let bench = running()
            seconds([0, 0, 900, 900], bench)
            XCTAssertEqual(offers(bench.layout((1_440, 900))), 0)
            _ = bench.notice(5)
            if isAnswered { XCTAssertEqual(words(bench.announce(Self.refusal)), []) }
            _ = bench.notice(6)
            XCTAssertEqual(offers(bench.layout((1_440, 900))), 0)
            let effects = bench.announce(MediaPlay().announcement)
            XCTAssertEqual(try rates(effects), [isAnswered ? Self.usual : Self.low])
            XCTAssertEqual(rateNotes(effects), [])
            if !isAnswered { XCTAssertEqual(words(bench.announce(Self.refusal)), []) }
            XCTAssertEqual(words(bench.announce(Self.answer)), [])
            XCTAssertEqual(bench.director.stage, .showing)
        }
    }

    /// Row 54 counts this offer like any other.
    func testTheAnswersAreCountedWithTheLowerLimit() {
        let bench = running()
        seconds([0, 0, 900, 900], bench)
        // Two offers, and four more words.
        for _ in 0..<4 { _ = bench.announce(MediaPlay.data(.nonsense)) }
        XCTAssertEqual(rateNotes(bench.announce(Self.refusal)), ["media.rate: refused"])
        let chatty = running()
        seconds([0, 0, 900, 900], chatty)
        for _ in 0..<5 { _ = chatty.announce(MediaPlay.data(.nonsense)) }
        XCTAssertEqual(rateNotes(chatty.announce(Self.refusal)), [])
    }

    /// The next session of the same backend begins with the lower limit, and has
    /// no lower one. One of another backend begins as always.
    func testTheNextSessionBeginsWithTheLowerLimit() throws {
        let first = running()
        seconds([0, 0, 900, 900], first)
        let next = Bench(proposals: .own(), memory: first.memory)
        XCTAssertEqual(try rates(next.offer()), [Self.low])
        _ = next.announce(Self.answer)
        _ = next.hear(.firstPicture)
        XCTAssertEqual(words(seconds(Array(repeating: 900, count: 40), next)), [])
        XCTAssertEqual(try rates(next.layout((1_000, 600))), [Self.low])
        XCTAssertEqual(try rates(Bench(proposals: .own()).offer()), [Self.usual])
    }

    /// Behind the end of the video, and when the link closes.
    func testNothingIsAskedForBehindTheEnd() {
        let bench = running()
        seconds([0, 0, 900], bench)
        _ = bench.hear(.failed(.stopped))
        let effects = seconds([900, 900], bench) + bench.hear(.rateLowered)
        XCTAssertEqual(words(effects) + notes(effects), [])
        let closed = running()
        seconds([0, 0, 900], closed)
        closed.session.ended()
        XCTAssertEqual(words(seconds([900, 900], closed)), [])
    }

    /// Before the offer there is no 1010 on any list, and the session goes on.
    func testBeforeAnOfferTheSessionStaysStandard() {
        for answer in [DecoderProbe.Answer.no(-1), .notNow(-2)] {
            let bench = Bench()
            bench.start()
            _ = bench.session.pictureShown(bench.context)
            let reason = answer == .no(-1) ? Reason.cannotDecode : .unavailable
            XCTAssertEqual(words(bench.hear(.probed(answer))), ["mode Standard \(reason.rawValue)"])
            XCTAssertFalse(bench.memory.now.offersVideo)
            XCTAssertEqual(bench.director.stage, .over)
        }
    }

    /// Row 99: only video that ran for a minute, and stopped, may be offered
    /// again in the next session.
    func testOnlyVideoThatWorkedForAMinuteAndStoppedMayComeBack() {
        for (failure, seconds, mayComeBack) in [
            (MediaReceiver.Failure.stopped, 60, true), (.stopped, 59, false), (.stopped, 6_000, true),
            (.flowEnded(.picture, .refused(65)), 60, true), (.unreadable, 6_000, false), (.newSizeNotShown, 6_000, false),
            (.decoderUnavailable, 6_000, false), (.noCipher, 6_000, false),
        ] as [(MediaReceiver.Failure, UInt64, Bool)] {
            let bench = Bench()
            bench.show()
            // What it counts is the receiver's to say, and not this clock's.
            bench.now += 1_000 * Self.second
            bench.running.change { $0 = seconds * Self.second }
            _ = bench.hear(.failed(failure))
            XCTAssertEqual(bench.memory.now.offersVideo, mayComeBack, "\(failure) after \(seconds) s")
        }
        // Without a picture there was nothing that worked.
        let never = Bench()
        never.offer()
        never.now += 600 * Self.second
        _ = never.hear(.failed(.stopped))
        XCTAssertFalse(never.memory.now.offersVideo)
    }

    /// What ended the video of the connection before is told until video is here
    /// again, and not after.
    func testTheReasonIsForgottenWithTheFirstPicture() {
        let bench = Bench()
        bench.memory.change { $0.videoFailure = .stopped }
        bench.offer()
        XCTAssertEqual(bench.memory.now.videoFailure, .stopped)
        _ = bench.hear(.firstPicture)
        XCTAssertNil(bench.memory.now.videoFailure)
    }

    /// 20.7: a refusal ends the wait, for the first offer and for a later one,
    /// and nothing else.
    func testARefusalCountsWhileAnOfferIsWithoutItsPicture() {
        let refusal = MediaPlay.data(.refusal)
        let ended = ["fail \(ARDFailure.Kind.videoEnded(.notOffered))"]
        let bench = Bench()
        bench.start()
        XCTAssertEqual(words(bench.announce(refusal)), [], "before any offer")
        _ = bench.session.pictureShown(bench.context)
        _ = bench.hear(.probed(.yes))
        XCTAssertEqual(words(bench.announce(refusal)), ended)
        let running = Bench()
        running.show()
        XCTAssertEqual(words(running.announce(refusal)), [])
        XCTAssertEqual(running.director.stage, .showing)
        XCTAssertEqual(offers(running.layout((1_000, 600))), 1)
        XCTAssertEqual(words(running.announce(refusal)), ended)
        // Row 54: behind one word for the offer and four more nothing is read.
        let chatty = Bench()
        chatty.offer()
        for _ in 0..<5 { XCTAssertEqual(words(chatty.announce(MediaPlay.data(.nonsense))), []) }
        XCTAssertEqual(words(chatty.announce(refusal)), [])
        XCTAssertEqual(chatty.director.stage, .offered)
    }

    /// The Mac's ports in its first words come too late for the sockets, and
    /// are no answer (20.1).
    func testThePortsAreNoAnswer() {
        let bench = Bench()
        bench.offer()
        for _ in 0..<20 { XCTAssertEqual(words(bench.announce(MediaPlay().announcement)), []) }
        XCTAssertEqual(words(bench.announce(MediaPlay.data(.refusal))), ["fail \(ARDFailure.Kind.videoEnded(.notOffered))"])
    }

    func testAnOfferThatCannotBeMadeIsToldAsNotAvailable() {
        // The sink has lost its way to show video meanwhile.
        let bench = Bench()
        bench.start()
        _ = bench.session.pictureShown(bench.context)
        bench.lane.takesVideo.withLock { $0 = false }
        XCTAssertEqual(words(bench.hear(.probed(.yes))), ["mode Standard unavailable"], "and no list")
        // A proposal that is too long for the message.
        var limits = ARDLimits.standard
        limits.mediaProposalBytes = 100
        let small = Bench(limits: limits)
        small.offer()
        XCTAssertEqual(small.memory.now.videoFailure, .unavailable)
    }

    // MARK: What rests once video is offered

    private static let unknown = SessionItem.dialect(.recordNote(.unknownEncoding(
        RectHeader(x: 0, y: 0, width: 1, height: 1, encoding: 1_011))))

    /// Row 41 and the watchdog count rectangles, and with 1010 on the list none
    /// come: both rest from the first offer on, not only from its picture on.
    func testTheWatchdogAndRow41RestFromTheFirstOfferOn() {
        let bench = Bench()
        let watchdog = StandardSession.Timer.watchdog
        bench.start()
        _ = bench.session.pictureShown(bench.context)
        // Something at the Mac brings a layout while the decoder is asked for,
        // and the picture that would call the watchdog off comes too late.
        bench.now += 5 * Self.second
        XCTAssertTrue(words(bench.layout((1_440, 900))).contains("timer \(watchdog) 10000"))
        for _ in 0..<2 { XCTAssertEqual(words(bench.session.framed(Self.unknown, bench.context)), []) }
        XCTAssertEqual(words(bench.hear(.probed(.yes))).last, "cancel \(watchdog)")
        for picture in [false, true] {
            if picture { _ = bench.hear(.firstPicture) }
            XCTAssertEqual(words(bench.fire(watchdog)), [])
            // A layout is still answered, and no picture is waited for.
            bench.now += 5 * Self.second
            let armed = words(bench.layout((1_440, 900)))
            XCTAssertTrue(armed.contains("send 3") && armed.contains("send 9"), "\(picture)")
            XCTAssertFalse(armed.contains { $0.hasPrefix("timer \(watchdog)") }, "\(picture)")
            for _ in 0..<10 { XCTAssertEqual(words(bench.session.framed(Self.unknown, bench.context)), [], "\(picture)") }
        }
    }

    /// Where there will be no offer both count on.
    func testTheyCountOnWhenVideoIsGivenUpBeforeTheOffer() {
        let bench = Bench()
        bench.start()
        _ = bench.session.pictureShown(bench.context)
        _ = bench.hear(.probed(.no(-1)))
        bench.now += 5 * Self.second
        XCTAssertTrue(words(bench.layout((1_440, 900))).contains("timer \(StandardSession.Timer.watchdog) 10000"))
        for _ in 0..<2 { XCTAssertEqual(words(bench.session.framed(Self.unknown, bench.context)), []) }
        XCTAssertTrue(words(bench.session.framed(Self.unknown, bench.context)).first?.hasPrefix("fail") == true)
    }

    // MARK: Another display

    /// Row 70: one offer at a time, one a second, and ten in a minute.
    func testNewSizesHaveTheirPace() {
        let bench = Bench()
        bench.show()
        bench.now = 100 * Self.second
        XCTAssertEqual(offers(bench.layout((1_000, 600))), 1)
        // Until its picture is here a layout nobody asked for only waits.
        XCTAssertEqual(offers(bench.layout((900, 500)) + bench.layout((800, 400))), 0)
        bench.now += Self.second / 4
        let next = words(bench.hear(.firstPicture))
        XCTAssertEqual(next, ["timer \(MediaDirector.Timer.nextRound) 750"], "the last of them, a second after")
        bench.now += Self.second * 3 / 4
        XCTAssertEqual(offers(bench.fire(MediaDirector.Timer.nextRound)), 1)
        _ = bench.hear(.firstPicture)
        // The same size, for instance behind another host scale.
        bench.now += 5 * Self.second
        XCTAssertEqual(offers(bench.layout((800, 400))), 0)
        for number in 0..<8 {
            bench.now += Self.second
            XCTAssertEqual(offers(bench.layout((500 + number, 400))), 1, "\(number)")
            _ = bench.hear(.firstPicture)
        }
        bench.now += Self.second
        XCTAssertEqual(words(bench.layout((700, 400))).last, "fail \(ARDFailure.Kind.videoEnded(.stopped))")
    }

    func testAMinuteLaterThereIsRoomForNewSizesAgain() {
        let bench = Bench()
        bench.show()
        for number in 0..<30 {
            bench.now += 7 * Self.second
            XCTAssertEqual(offers(bench.layout((500 + number, 400))), 1, "\(number)")
            _ = bench.hear(.firstPicture)
        }
    }

    /// A layout behind our own choice is acted on at once, also when the last
    /// offer has not brought a picture: with the display its video is over.
    func testALayoutWeAskedForDoesNotWaitForAPicture() {
        let bench = Bench()
        bench.offer((1_440, 900), (1_000, 600))
        // Before the first picture of the session: one that nobody asked for,
        // then our own.
        XCTAssertEqual(offers(bench.layout((1_440, 900), (1_000, 600), current: 1)), 0)
        XCTAssertEqual(words(bench.session.ownerRequested(.display(2), bench.context)).first, "send 13")
        XCTAssertEqual(offers(bench.layout((1_440, 900), (1_000, 600), current: 2)), 1)
        _ = bench.hear(.firstPicture)
        XCTAssertEqual(bench.director.stage, .showing)
    }

    /// Also when it names what the offer was for, display and size: the Mac has
    /// been asked for a display since, and the video before that is over.
    func testTheSameDisplayBehindOurChoiceIsOfferedForAgainUnlessItsPictureIsHere() {
        let sizes = ((1_440, 900), (1_000, 600))
        let bench = Bench()
        bench.offer(sizes.0, sizes.1)
        _ = bench.session.ownerRequested(.display(2), bench.context)
        XCTAssertEqual(offers(bench.layout(sizes.0, sizes.1, current: 1)), 1)
        XCTAssertEqual(offers(bench.layout(sizes.0, sizes.1, current: 1)), 0, "nobody asked for this one")
    }

    /// While the Mac owes us a display the first offer waits: with the one that
    /// goes the Mac would end the video of it, before its first picture. It goes
    /// out for what is there afterwards, also when the Mac does not answer.
    func testTheFirstOfferWaitsForADisplayWeAskedFor() {
        for isAnswered in [true, false] {
            for asked in ["before the picture", "while the decoder is asked for"] {
                let name = "\(isAnswered), \(asked)"
                let bench = Bench()
                bench.start((1_440, 900), (1_000, 600))
                if asked != "before the picture" { _ = bench.session.pictureShown(bench.context) }
                XCTAssertEqual(words(bench.session.ownerRequested(.display(2), bench.context)).first, "send 13", name)
                if asked == "before the picture" { _ = bench.session.pictureShown(bench.context) }
                XCTAssertEqual(offers(bench.hear(.probed(.yes))), 0, name)
                XCTAssertEqual(bench.director.stage, .waiting, name)
                bench.now += Self.second
                let answer = isAnswered ? bench.layout((1_440, 900), (1_000, 600), current: 2)
                    : bench.fire(StandardSession.Timer.displayAnswer)
                XCTAssertEqual(offers(answer), 0, name)
                let offer = bench.hear(.probed(.yes))
                XCTAssertEqual(offers(offer), 1, name)
                XCTAssertTrue(notes(offer).contains { $0.hasSuffix(isAnswered ? "for 2000x1200" : "for 2880x1800") },
                              "\(name) \(notes(offer))")
                // One that comes later has its own.
                bench.now += 5 * Self.second
                _ = bench.hear(.firstPicture)
                XCTAssertEqual(offers(bench.layout((1_440, 900), (1_000, 600), current: isAnswered ? 1 : 2)), 1, name)
            }
        }
    }

    /// Nor does it wait for one that the start asked for (row 22): that one is
    /// here before the first arm.
    func testADisplayThatTheStartAskedForHoldsNothingUp() {
        let bench = Bench()
        _ = bench.session.begin(bench.context)
        let sizes = ((8_000, 1_000), (1_000, 8_000))
        XCTAssertTrue(words(bench.layout(sizes.0, sizes.1)).contains("send 13"), "too large together")
        for _ in 0..<2 { _ = bench.layout(sizes.0, sizes.1, current: 1) }
        XCTAssertEqual(bench.session.stage, .armed)
        _ = bench.session.pictureBegan(bench.context)
        _ = bench.session.pictureShown(bench.context)
        XCTAssertEqual(offers(bench.hear(.probed(.yes))), 1)
    }

    /// 27: whose video it is counts as much as its size.
    func testAnotherDisplayOfTheSameSizeIsAnotherDisplay() {
        let size = (1_440, 900)
        let bench = Bench()
        bench.show(size, size)
        // The layout that answers the list with 1010, one after a change of
        // user, one after another host scale: the same display.
        for _ in 0..<3 {
            bench.now += 5 * Self.second
            XCTAssertEqual(offers(bench.layout(size, size, current: 1)), 0)
        }
        _ = bench.session.ownerRequested(.display(2), bench.context)
        XCTAssertEqual(offers(bench.layout(size, size, current: 2)), 1, "chosen by us")
        _ = bench.hear(.firstPicture)
        bench.now += 5 * Self.second
        XCTAssertEqual(offers(bench.layout(size, size, current: 1)), 1, "chosen by somebody at the Mac")
        _ = bench.hear(.firstPicture)
        // A choice that brings the same display again needs none.
        bench.now += 5 * Self.second
        _ = bench.session.ownerRequested(.display(2), bench.context)
        XCTAssertEqual(offers(bench.layout(size, size, current: 1)), 0)
    }

    /// The only display there is needs no name, and one that takes its place
    /// has another number (33.11).
    func testTheOnlyDisplayIsTheOneThatIsShown() {
        let bench = Bench()
        bench.show()
        for (current, number, wanted) in [(1, 1, 0), (nil, 1, 0), (nil, 2, 1), (2, 2, 0)] as [(UInt32?, UInt32, Int)] {
            bench.now += 5 * Self.second
            XCTAssertEqual(offers(bench.layout((1_440, 900), current: current, first: number)), wanted,
                           "\(number), named \(current != nil)")
            _ = bench.hear(.firstPicture)
        }
    }

    // MARK: A display that sleeps (27)

    private static let ports = MediaPlay().announcement
    private static let waking = MediaDirector.Timer.waking

    /// On waking the Mac ends its media, and says so with its ports, behind a
    /// layout in which nothing has changed: one offer for the same size, and the
    /// ports of a Mac that repeats them, or was not asleep, bring none.
    func testADisplayThatWakesGetsAnOffer() {
        let bench = Bench()
        bench.show()
        XCTAssertEqual(offers(bench.announce(Self.ports)), 0, "never asleep")
        for _ in 0..<3 {
            bench.now += 60 * Self.second
            XCTAssertEqual(words(bench.notice(5)), [])
            bench.now += 600 * Self.second
            XCTAssertEqual(offers(bench.layout((1_440, 900)) + bench.announce(Self.ports)), 0, "asleep")
            XCTAssertEqual(words(bench.notice(6)), ["timer \(Self.waking) 3000"])
            bench.now += Self.second
            XCTAssertEqual(offers(bench.layout((1_440, 900))), 0)
            XCTAssertEqual(offers(bench.announce(Self.ports)), 1)
            XCTAssertEqual(offers(bench.announce(Self.ports)), 0, "an offer is out")
            _ = bench.hear(.firstPicture)
            bench.now += 5 * Self.second
            XCTAssertEqual(offers(bench.announce(Self.ports) + bench.fire(Self.waking)), 0, "the picture is here")
        }
        // The display was asleep before this connection began.
        _ = bench.notice(6)
        XCTAssertEqual(offers(bench.announce(Self.ports)), 1)
    }

    /// Neither layout nor ports follow, or they follow late.
    func testADisplayThatWakesAndNothingFollows() {
        let bench = Bench()
        bench.show()
        _ = bench.notice(5)
        XCTAssertEqual(words(bench.fire(Self.waking)), [], "it sleeps")
        _ = bench.notice(6)
        bench.now += 3 * Self.second
        XCTAssertEqual(offers(bench.fire(Self.waking)), 0)
        XCTAssertEqual(bench.director.stage, .showing)
        bench.now += Self.second
        XCTAssertEqual(offers(bench.announce(Self.ports)), 1, "late, and once")
        XCTAssertEqual(offers(bench.announce(Self.ports)), 0)
    }

    /// It wakes with another size, and the ports are behind the layout, in the
    /// same update.
    func testADisplayThatWakesWithAnotherSize() {
        let bench = Bench()
        bench.show()
        _ = bench.notice(5)
        XCTAssertEqual(offers(bench.layout((1_000, 600))), 0)
        _ = bench.notice(6)
        XCTAssertEqual(offers(bench.layout((1_000, 600)) + bench.announce(Self.ports)), 1)
        XCTAssertEqual(offers(bench.announce(Self.ports)), 0)
        // The layout came while it slept, and nothing after that.
        _ = bench.hear(.firstPicture)
        bench.now += 5 * Self.second
        _ = bench.notice(5)
        _ = bench.layout((900, 600))
        _ = bench.notice(6)
        XCTAssertEqual(offers(bench.fire(Self.waking)), 1)
    }

    /// The Mac has its media still to end, and a layout with another size comes
    /// before that. An offer for it would end with them, so it waits for the
    /// Mac's word, or for the end of row 106.
    func testALayoutBeforeTheMacHasEndedItsMedia() {
        for hasWord in [true, false] {
            let bench = Bench()
            bench.show()
            _ = bench.notice(5)
            _ = bench.notice(6)
            bench.now += Self.second / 4
            XCTAssertEqual(offers(bench.layout((1_000, 600))), 0, "\(hasWord)")
            bench.now += Self.second
            let offer = hasWord ? bench.layout((1_000, 600)) + bench.announce(Self.ports) : bench.fire(Self.waking)
            XCTAssertEqual(offers(offer), 1, "\(hasWord)")
            XCTAssertTrue(notes(offer).contains { $0.hasSuffix("for 2000x1200") }, "\(hasWord), \(notes(offer))")
            _ = bench.hear(.firstPicture)
            bench.now += 5 * Self.second
            XCTAssertEqual(offers(bench.fire(Self.waking) + bench.layout((1_000, 600))), 0, "\(hasWord)")
            // A later one is acted on at once, as ever.
            XCTAssertEqual(offers(bench.layout((900, 600))), 1, "\(hasWord)")
        }
    }

    /// The display was dark when the connection began, and nothing said so. It
    /// wakes while the decoder is asked for, and the offer waits all the same.
    func testADisplayThatWakesAndWasNeverSaidToSleep() {
        let bench = Bench()
        bench.start()
        _ = bench.session.pictureShown(bench.context)
        _ = bench.notice(6)
        XCTAssertEqual(offers(bench.hear(.probed(.yes))), 0)
        // A second notice does not make the wait longer.
        XCTAssertEqual(words(bench.notice(6)), [])
        _ = bench.fire(Self.waking)
        XCTAssertEqual(offers(bench.hear(.probed(.yes))), 1)
    }

    /// It wakes before there was any offer, and a layout follows: there is no
    /// media that the Mac could end, so the first offer goes out, and with that
    /// the waking is over.
    func testTheFirstOfferToADisplayThatHasJustWoken() {
        let bench = Bench()
        bench.start()
        _ = bench.session.pictureShown(bench.context)
        _ = bench.notice(6)
        _ = bench.layout((1_440, 900))
        XCTAssertEqual(offers(bench.hear(.probed(.yes))), 1)
        XCTAssertEqual(offers(bench.layout((1_000, 600))), 0, "it waits for the picture of the first")
        XCTAssertEqual(offers(bench.hear(.firstPicture)), 1)
    }

    /// It falls asleep again before the round is done, or with an offer under
    /// way: what the Mac says on waking counts, and not what was before.
    func testADisplayThatFallsAsleepAgain() {
        for isAnswered in [false, true] {
            let bench = Bench()
            if isAnswered { bench.show() } else { bench.offer() }
            _ = bench.notice(5)
            _ = bench.notice(6)
            _ = bench.notice(5)
            XCTAssertEqual(offers(bench.layout((1_440, 900)) + bench.fire(Self.waking)), 0)
            XCTAssertEqual(words(bench.announce(Self.answer)), [])
            _ = bench.notice(6)
            XCTAssertEqual(offers(bench.layout((1_440, 900)) + bench.announce(Self.ports)), 1, "\(isAnswered)")
            // And with that one under way.
            bench.now += 5 * Self.second
            _ = bench.notice(5)
            _ = bench.notice(6)
            XCTAssertEqual(offers(bench.layout((1_440, 900)) + bench.announce(Self.ports)), 1, "\(isAnswered)")
        }
    }

    /// Before any offer: Standard's picture stays, and video follows when it is
    /// awake, whether a layout says so or nothing does.
    func testADisplayThatSleepsBeforeTheFirstOffer() {
        for hasLayout in [false, true] {
            let bench = Bench()
            bench.start()
            _ = bench.session.pictureShown(bench.context)
            _ = bench.notice(5)
            XCTAssertEqual(offers(bench.hear(.probed(.yes))), 0)
            _ = bench.layout((1_440, 900))
            XCTAssertEqual(bench.director.stage, .waiting)
            _ = bench.notice(6)
            _ = hasLayout ? bench.layout((1_440, 900)) : bench.fire(Self.waking)
            XCTAssertEqual(offers(bench.hear(.probed(.yes))), 1, "\(hasLayout)")
            XCTAssertEqual(offers(bench.announce(Self.ports)), 0, "\(hasLayout)")
        }
    }

    /// Row 70 holds for these offers too: one a second, and ten in a minute.
    func testADisplayThatWakesTooOften() {
        let bench = Bench()
        bench.show()
        func wake() -> [SessionEffect] {
            _ = bench.notice(5)
            _ = bench.notice(6)
            return bench.announce(Self.ports)
        }
        XCTAssertEqual(offers(wake()), 1)
        _ = bench.hear(.firstPicture)
        XCTAssertEqual(words(wake()), ["timer \(MediaDirector.Timer.nextRound) 1000"])
        _ = bench.notice(5)
        bench.now += Self.second
        XCTAssertEqual(offers(bench.fire(MediaDirector.Timer.nextRound)), 0, "asleep")
        _ = bench.notice(6)
        XCTAssertEqual(offers(bench.layout((1_440, 900))), 0, "the Mac has not spoken")
        XCTAssertEqual(offers(bench.fire(Self.waking)), 1, "it was owed one")
        for number in 0..<8 {
            _ = bench.hear(.firstPicture)
            bench.now += Self.second
            XCTAssertEqual(offers(wake()), 1, "\(number)")
        }
        _ = bench.hear(.firstPicture)
        bench.now += Self.second
        XCTAssertEqual(words(wake()), ["fail \(ARDFailure.Kind.videoEnded(.stopped))"])
    }

    /// The owner has asked for a display, and the Mac's sleeps before it
    /// answers: the wait for the one does not end the other.
    func testAChoiceBeforeADisplaySleeps() {
        let sizes = ((1_440, 900), (1_000, 600))
        let bench = Bench()
        bench.show(sizes.0, sizes.1)
        _ = bench.session.ownerRequested(.display(2), bench.context)
        _ = bench.notice(5)
        XCTAssertEqual(offers(bench.fire(StandardSession.Timer.displayAnswer)), 0)
        _ = bench.notice(6)
        XCTAssertEqual(offers(bench.layout(sizes.0, sizes.1, current: 2) + bench.announce(Self.ports)), 1)
        XCTAssertEqual(bench.director.stage, .showing)

        // An offer is without its picture, and the answer is still to come.
        let offered = Bench()
        offered.offer(sizes.0, sizes.1)
        _ = offered.session.ownerRequested(.display(2), offered.context)
        _ = offered.notice(5)
        _ = offered.notice(6)
        XCTAssertEqual(offers(offered.fire(Self.waking)), 0)
        XCTAssertEqual(offers(offered.layout(sizes.0, sizes.1, current: 2)), 1)

        // Nothing has been offered yet, and it stays so until it is awake.
        let early = Bench()
        early.start(sizes.0, sizes.1)
        _ = early.session.pictureShown(early.context)
        _ = early.session.ownerRequested(.display(2), early.context)
        _ = early.notice(5)
        XCTAssertEqual(offers(early.hear(.probed(.yes))), 0)
        XCTAssertEqual(offers(early.fire(StandardSession.Timer.displayAnswer) + early.hear(.probed(.yes))), 0)
        _ = early.notice(6)
        XCTAssertEqual(offers(early.fire(Self.waking) + early.hear(.probed(.yes))), 1)
    }

    /// Without video there is nothing to do.
    func testADisplayThatSleepsInAStandardSession() {
        let bench = Bench()
        bench.start()
        _ = bench.session.pictureShown(bench.context)
        _ = bench.hear(.probed(.no(-1)))
        XCTAssertEqual(words(bench.notice(5) + bench.notice(6)), [])
    }

    // MARK: A display of the owner's size

    private static let tall = RemotePixelSize(width: 1_408, height: 2_048)

    func testTheDisplayRequestComesFirstAndTheFirstLayoutGetsItsTime() {
        let bench = Bench(displaySize: Self.tall)
        XCTAssertEqual(words(bench.session.begin(bench.context)),
                       ["send 29", "send 13", "send 0", "send 2", "timer \(StandardSession.Timer.firstLayout) 5000"])
        // One that no Mac can make is left out.
        let odd = Bench(displaySize: RemotePixelSize(width: 1_407, height: 2_048))
        XCTAssertEqual(words(odd.session.begin(odd.context)),
                       ["send 13", "send 0", "send 2", "timer \(StandardSession.Timer.firstLayout) 1000"])
    }

    /// 18.5 and rows 79 and 80: one request without an answer, two in a
    /// second, the last wish of those that wait; and a turn ends the session.
    func testDisplayRequestsHaveTheirPaceAndATurnIsANewConnection() {
        let bench = Bench()
        bench.start()
        func ask(_ width: Int, _ height: Int) -> [String] {
            let size = RemotePixelSize(width: width, height: height)
            return words(bench.session.ownerRequested(.displaySize(size), bench.context))
        }
        bench.now = 10 * Self.second
        XCTAssertEqual(ask(2_880, 1_800), [], "what is there already, whatever the host scale")
        XCTAssertEqual(ask(2_001, 1_408), [], "no size for a display")
        XCTAssertEqual(ask(2_000, 1_408), ["send 29", "timer \(StandardSession.Timer.sizeAnswer) 5000"])
        XCTAssertEqual(ask(1_800, 1_408), [])
        XCTAssertEqual(ask(1_600, 1_152), [])
        bench.now += Self.second / 5
        let layout = words(bench.layout((1_000, 704)))
        XCTAssertTrue(layout.contains("cancel \(StandardSession.Timer.sizeAnswer)"))
        XCTAssertEqual(layout.last, "timer \(StandardSession.Timer.nextSize) 300")
        bench.now += Self.second * 3 / 10
        XCTAssertEqual(words(bench.fire(StandardSession.Timer.nextSize)),
                       ["send 29", "timer \(StandardSession.Timer.sizeAnswer) 5000"])
        XCTAssertEqual(bench.memory.now.displaySize, RemotePixelSize(width: 1_600, height: 1_152))
        // No answer: what is there stays, and the owner is told.
        bench.now += 5 * Self.second
        XCTAssertEqual(words(bench.fire(StandardSession.Timer.sizeAnswer)), ["mode Standard -"])
        XCTAssertEqual(ask(1_152, 1_600), ["fail displayTurns"])
        XCTAssertEqual(bench.memory.now.displaySize, RemotePixelSize(width: 1_152, height: 1_600))
    }

    /// The next connection begins with the display the owner had chosen, if
    /// the Mac still has it.
    func testTheNextSessionBeginsWithTheChosenDisplay() {
        for (choice, expected) in [(SessionMemory.Choice.one(2), [UInt8]([13, 0, 0, 0, 0, 0, 0, 2])),
                                   (.one(9), [13, 0, 0, 0, 0, 0, 0, 1]), (.none, [13, 0, 0, 0, 0, 0, 0, 1]),
                                   (.all, nil)] as [(SessionMemory.Choice, [UInt8]?)] {
            let bench = Bench()
            bench.memory.change { $0.choice = choice }
            _ = bench.session.begin(bench.context)
            let first = bench.layout((1_440, 900), (1_000, 600))
            let sent = first.compactMap { effect -> [UInt8]? in
                if case .send(let bytes) = effect, bytes[0] == 13 { bytes } else { nil }
            }
            XCTAssertEqual(sent, expected.map { [$0] } ?? [], "\(choice)")
        }
    }

    // MARK: What is printed

    func testProposalsShowTheirSizesAndNothingElse() {
        let proposals = MediaPlay.proposals
        var dumped = ""
        dump(proposals, to: &dumped)
        for text in ["\(proposals)", String(reflecting: proposals), dumped] {
            XCTAssertTrue(text.contains("90 and 170 bytes"), text)
            XCTAssertFalse(text.contains("161") || text.contains("178"), text)
            XCTAssertFalse(text.contains("\(MediaPlay.names.sound)"), text)
        }
    }
}
