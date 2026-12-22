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
        var size = RemotePixelSize(width: 1_440, height: 900)
        private let ledger = ChunkLedger()

        init(limits: ARDLimits = .standard, displaySize: RemotePixelSize? = nil) {
            memory = SessionMemory(displaySize: displaySize)
            let tools = MediaTools(loopbackCounts: true, wantedPorts: PerChannel { _ in 0 }, probe: { _ in },
                                   makeDecoder: ScriptedDecoder().maker)
            director = MediaDirector(proposals: MediaPlay.proposals, tools: tools, memory: memory, limits: limits,
                                     rfbLimits: .standard)
            session = StandardSession(limits: limits, rfbLimits: .standard, quality: .balanced, memory: memory,
                                      director: director)
        }

        deinit { session.ended() }

        var context: SessionContext {
            let serverInit = ServerInit(width: 2_880, height: 1_800, pixelFormat: .bits32, name: "", announcedMajor: 3,
                                        announcedMinor: 889, agreedMinor: 8)
            return SessionContext(serverInit: serverInit, framebufferSize: size, format: .bits32,
                                  encodings: ARDNumbers.videoEncodings, now: now, path: LoopbackKind.ipv4.path,
                                  video: lane.screen)
        }

        private func unit(_ encoding: Int32, _ bytes: [UInt8]) -> SessionItem {
            let header = RectHeader(x: 0, y: 0, width: 0, height: 0, encoding: encoding)
            return .dialect(.extensionUnit(ExtensionUnit(kind: .rectangle(header),
                                                         bytes: Chunk(Data(bytes), ledger: ledger).whole)))
        }

        /// Displays of this many points, numbered from 1, the pixels at the
        /// host scale one half.
        func layout(_ points: (Int, Int)..., current: UInt32? = nil) -> [SessionEffect] {
            func be16(_ value: Int) -> [UInt8] { [UInt8(value >> 8 & 0xff), UInt8(value & 0xff)] }
            func be32(_ value: UInt32) -> [UInt8] { [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) } }
            func f64(_ value: Double) -> [UInt8] {
                (0..<8).map { UInt8(truncatingIfNeeded: value.bitPattern >> (56 - 8 * $0)) }
            }
            let shown = current.map { [points[Int($0) - 1]] } ?? points
            let (across, down) = (shown.reduce(0) { $0 + $1.0 }, shown.map(\.1).max()!)
            size = RemotePixelSize(width: across, height: down)
            var body = be16(5) + be16(across) + be16(down) + be16(across) + be16(down)
            body += be32(current ?? 0xffff_ffff) + be32(4) + be16(1)
            for (index, (width, height)) in points.enumerated() {
                body += f64(2) + f64(0.5) + be32(UInt32(index + 1)) + be16(0) + be16(0) + be16(height) + be16(width)
                body += be16(0) + be16(0) + be16(height) + be16(width) + be32(index == 0 ? 1 : 0)
                body += [UInt8](repeating: 0, count: 16)
            }
            return session.framed(unit(ARDNumbers.Encoding.layout, be16(body.count) + body), context)
        }

        func announce(_ data: [UInt8]) -> [SessionEffect] {
            session.framed(unit(ARDNumbers.Encoding.mediaAnnouncement, data), context)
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
        // 36 bytes, four keys of 46, and the proposals.
        XCTAssertEqual(words(offer), ["offer \(36 + 4 * 46 + 90 + 170)"])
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

    /// The end of video, the request and the timer of row 95 in one step, and
    /// the end of video first of all.
    func testTheWayBackAsksForRectanglesAtOnceAndGivesThemTwoSeconds() {
        let bench = Bench()
        bench.show()
        let back = words(bench.hear(.failed(.stopped)))
        XCTAssertEqual(back, ["mode Standard stopped", "cancel \(MediaDirector.Timer.nextRound)",
                              "timer \(MediaDirector.Timer.rectangle) 2000", "send 3", "send 9",
                              "timer \(StandardSession.Timer.watchdog) 10000"])
        XCTAssertEqual(bench.lane.said, ["end"])
        XCTAssertEqual(words(bench.hear(.failed(.stopped))), [], "once")
        // A rectangle ends the wait.
        let began = words(bench.session.pictureBegan(bench.context))
        XCTAssertTrue(began.contains("cancel \(MediaDirector.Timer.rectangle)"))
        XCTAssertEqual(words(bench.fire(MediaDirector.Timer.rectangle)), [])
        XCTAssertEqual(bench.director.stage, .over)
        // And no other offer is made, whatever comes.
        XCTAssertEqual(offers(bench.layout((1_000, 600)) + bench.session.pictureShown(bench.context)), 0)
        XCTAssertEqual(bench.memory.now.videoFailure, .stopped)
    }

    func testWithoutARectangleTheSessionEndsForAnotherOne() {
        let bench = Bench()
        bench.show()
        _ = bench.hear(.failed(.unreadable))
        XCTAssertEqual(words(bench.fire(MediaDirector.Timer.rectangle)),
                       ["fail \(ARDFailure.Kind.videoEnded(.unreadable))"])
    }

    /// Before video was here: nothing is sent to a Mac that has said nothing,
    /// and one that has said anything at all is asked for its rectangles.
    func testAMacIsAskedForRectanglesOnlyWhenItHasSaidSomething() {
        for (said, isAsked) in [([UInt8]?.none, false), (Self.answer, true), (MediaPlay.data(.nonsense), true),
                                (MediaPlay.data(.withoutPicture), true),
                                (MediaPlay(MediaPlay.Habits()).announcement, false)] {
            let bench = Bench()
            bench.offer()
            if let said { XCTAssertEqual(words(bench.announce(said)), []) }
            let back = words(bench.hear(.failed(.noAnswer)))
            XCTAssertEqual(back.contains("send 3"), isAsked, "\(said?.count ?? 0)")
            XCTAssertEqual(back.contains("timer \(MediaDirector.Timer.rectangle) 2000"), isAsked)
        }
        let bench = Bench()
        bench.offer()
        _ = bench.hear(.firstPacket)
        XCTAssertTrue(words(bench.hear(.failed(.noPicture))).contains("send 3"), "a valid packet is an answer")
    }

    /// Row 54: one answer for the offer and four more. Behind that a Mac can
    /// say it as often as it likes.
    func testLateAnswersCountAndTheirNumberHasAnEnd() {
        let bench = Bench()
        XCTAssertEqual(words(bench.announce(Self.answer)), [], "before any offer")
        bench.offer()
        _ = bench.hear(.failed(.noAnswer))
        XCTAssertEqual(bench.director.stage, .over)
        for _ in 0..<5 {
            XCTAssertTrue(words(bench.announce(Self.answer)).contains("send 3"))
            // Another one while rectangles are waited for changes nothing.
            _ = bench.session.pictureBegan(bench.context)
            XCTAssertEqual(bench.director.stage, .over)
        }
        XCTAssertEqual(words(bench.announce(Self.answer)), [])
    }

    func testAnOfferThatCannotBeMadeIsToldAsNotAvailable() {
        // The sink has lost its way to show video meanwhile.
        let bench = Bench()
        bench.start()
        _ = bench.session.pictureShown(bench.context)
        bench.lane.takesVideo.withLock { $0 = false }
        XCTAssertEqual(words(bench.hear(.probed(.yes))).first, "mode Standard unavailable")
        // A proposal that is too long for the message.
        var limits = ARDLimits.standard
        limits.mediaProposalBytes = 100
        let small = Bench(limits: limits)
        small.offer()
        XCTAssertEqual(small.memory.now.videoFailure, .unavailable)
    }

    // MARK: What rests during video

    /// Row 41 and the watchdog count rectangles, of which video needs none;
    /// both are back with the surface.
    func testTheWatchdogAndRow41RestWhileVideoHasTheScreen() {
        let bench = Bench()
        bench.offer()
        // A layout before the first picture of video sets the watchdog going,
        // and that picture calls it off.
        bench.now += 5 * Self.second
        let watchdog = StandardSession.Timer.watchdog
        XCTAssertTrue(words(bench.layout((1_440, 900))).contains("timer \(watchdog) 10000"))
        XCTAssertTrue(words(bench.hear(.firstPicture)).contains("cancel \(watchdog)"))
        XCTAssertEqual(words(bench.fire(watchdog)), [])
        // A layout is still answered, and no picture is waited for.
        bench.now += 5 * Self.second
        let armed = words(bench.layout((1_440, 900)))
        XCTAssertTrue(armed.contains("send 3") && armed.contains("send 9"))
        XCTAssertFalse(armed.contains { $0.hasPrefix("timer \(watchdog)") })
        let unknown = SessionItem.dialect(.recordNote(.unknownEncoding(RectHeader(x: 0, y: 0, width: 1, height: 1,
                                                                                  encoding: 1_011))))
        for _ in 0..<10 { XCTAssertEqual(words(bench.session.framed(unknown, bench.context)), []) }
        _ = bench.hear(.failed(.stopped))
        for _ in 0..<2 { XCTAssertEqual(words(bench.session.framed(unknown, bench.context)), []) }
        XCTAssertTrue(words(bench.session.framed(unknown, bench.context)).first?.hasPrefix("fail") == true)
    }

    // MARK: Another size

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
        XCTAssertEqual(words(bench.layout((700, 400))).filter { $0.hasPrefix("mode") || $0.hasPrefix("offer") },
                       ["mode Standard stopped"])
        XCTAssertEqual(bench.lane.said, ["end"])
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
        // On a display of the same size there is no second offer once video
        // runs.
        bench.now += 5 * Self.second
        _ = bench.session.ownerRequested(.display(1), bench.context)
        XCTAssertEqual(offers(bench.layout((1_000, 600), (1_000, 600), current: 1)), 0)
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
