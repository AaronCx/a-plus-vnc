import Foundation
import RemoteCore
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// Standard mode's session driver, rule by rule (design 4.1 to 4.4, 2.6),
/// driven by hand with a clock of the test's own; then a whole session
/// against the fake Mac.
@MainActor
final class StandardSessionTests: XCTestCase {
    private static let ms: UInt64 = 1_000_000
    private static let second: UInt64 = 1_000_000_000
    private static let retina = RemotePixelSize(width: 2880, height: 1800)
    private static let half = RemotePixelSize(width: 1440, height: 900)

    private func session(_ quality: PlusARDConfiguration.Quality = .balanced,
                         limits: ARDLimits = .standard) -> StandardSession {
        StandardSession(limits: limits, rfbLimits: .standard, quality: quality)
    }

    private func context(_ size: RemotePixelSize = retina, at now: UInt64 = 0) -> SessionContext {
        let serverInit = ServerInit(width: 2880, height: 1800, pixelFormat: .bits32, name: "", announcedMajor: 3,
                                    announcedMinor: 889, agreedMinor: 8)
        return SessionContext(serverInit: serverInit, framebufferSize: size, format: .bits32,
                              encodings: ARDNumbers.standardEncodings, now: now)
    }

    /// Effects as words a test compares.
    private func words(_ effects: [SessionEffect]) -> [String] {
        effects.map { effect in
            switch effect {
            case .send(let bytes): return "send " + bytes.map { String(format: "%02x", $0) }.joined()
            case .sendSecret(let message): return "secret \(message.count)"
            case .listEncodings(let list): return "list \(list.count)"
            case .timer(let timer, _): return "timer \(timer)"
            case .cancelTimer(let timer): return "cancel \(timer)"
            case .flow(let command): return "flow \(command)"
            case .post(.framebufferSize(let size)): return "size \(size.width)x\(size.height)"
            case .post(.pointerSpace(let size)): return "space \(size.width)x\(size.height)"
            case .post(.displays(let displays, let current)): return "displays \(displays.count) \(current.map { "\($0)" } ?? "-")"
            case .post(.established): return "established"
            case .post(.mode(let mode)): return "mode \(mode.notice ?? "")"
            case .post: return "post"
            case .note(let note): return "note \(note.code)"
            case .videoStats: return "stats"
            case .decode: return "decode"
            case .fail(let failure): return "fail \(failure)"
            case .connected: return "connected"
            }
        }
    }

    private func sends(_ effects: [SessionEffect]) -> [[UInt8]] {
        effects.compactMap { if case .send(let bytes) = $0 { return bytes } else { return nil } }
    }

    private let ledger = ChunkLedger()

    private func unit(_ encoding: Int32, _ bytes: [UInt8]) -> SessionItem {
        let header = RectHeader(x: 0, y: 0, width: 0, height: 0, encoding: encoding)
        return .dialect(.extensionUnit(ExtensionUnit(kind: .rectangle(header), bytes: Chunk(Data(bytes), ledger: ledger).whole)))
    }

    /// One Retina display (scale 2), number 1, main, in `pixels`, logical
    /// 1440 by 900, the host scale `host` in its field.
    private func layout(_ pixels: RemotePixelSize = retina, host: Double = 1, current: UInt32 = 0xffff_ffff) -> SessionItem {
        func be16(_ value: Int) -> [UInt8] { [UInt8(value >> 8 & 0xff), UInt8(value & 0xff)] }
        func be32(_ value: UInt32) -> [UInt8] { [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) } }
        func f64(_ value: Double) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: value.bitPattern >> (56 - 8 * $0)) } }
        var body = be16(5) + be16(1440) + be16(900) + be16(pixels.width) + be16(pixels.height)
        body += be32(current) + be32(4) + be16(1)
        body += f64(2) + f64(host) + be32(1) + be16(0) + be16(0) + be16(900) + be16(1440)
        body += be16(0) + be16(0) + be16(pixels.height) + be16(pixels.width) + be32(1) + [UInt8](repeating: 0, count: 16)
        return unit(ARDNumbers.Encoding.layout, be16(body.count) + body)
    }

    private static let armAtHalf = [hex("03 00 0000 0000 05a0 0384"), hex("09 00 0001 00000000 0000 0000 05a0 0384")]

    /// A session started and armed at the half size at time 0.
    private func armed(_ session: StandardSession) -> [SessionEffect] {
        _ = session.begin(context())
        _ = session.framed(layout(), context())
        return session.framed(layout(Self.half, host: 0.5), context(Self.half))
    }

    // MARK: The start

    func testTheStartSendsTheChoiceTheFormatAndTheListAndNoRequest() throws {
        let effects = session().begin(context())
        let sent = sends(effects)
        XCTAssertEqual(sent.first, try Notes.vector("S3", block: 1))
        XCTAssertEqual(sent.map { $0.first }, [13, 0, 2])
        XCTAssertEqual(sent[2].count, 4 + 4 * 13)
        XCTAssertEqual(words(effects).first, "flow hostDrivesUpdates(canStop: false)")
        XCTAssertEqual(words(effects).last, "timer \(StandardSession.Timer.firstLayout)")
    }

    func testTheHostScaleWaitsForItsAnswerAndALayoutInTheOldSizeDoesNotEndTheWait() throws {
        let session = session()
        _ = session.begin(context())
        let first = session.framed(layout(), context())
        XCTAssertEqual(sends(first), [try Notes.vector("S4")])
        XCTAssertTrue(words(first).contains("timer \(StandardSession.Timer.hostScaleAnswer)"))
        // The layout that answers the second SetEncodings, still 2880 by 1800.
        XCTAssertEqual(sends(session.framed(layout(), context(at: 20 * Self.ms))), [])
        XCTAssertNotEqual(session.stage, .armed)
        let answer = session.framed(layout(Self.half, host: 0.5), context(Self.half, at: 40 * Self.ms))
        XCTAssertEqual(sends(answer), Self.armAtHalf)
        let said = words(answer)
        XCTAssertTrue(said.contains("size 1440x900"))
        XCTAssertTrue(said.contains("space 1440x900"))
        XCTAssertEqual(said.suffix(3), ["established", "connected", "timer \(StandardSession.Timer.firstPicture)"])
    }

    func testADesktopSizeInANewSizeAnswersTheHostScale() {
        let session = session()
        _ = session.begin(context())
        _ = session.framed(layout(), context())
        let answer = session.framed(.dialect(.desktopSize(Self.half)), context(Self.half))
        XCTAssertEqual(sends(answer), Self.armAtHalf)
    }

    func testSharpAsksForNoHostScale() {
        let session = session(.sharp)
        _ = session.begin(context())
        let effects = session.framed(layout(), context())
        XCTAssertEqual(sends(effects).map { $0.first }, [3, 9])
        XCTAssertEqual(session.stage, .armed)
    }

    func testSeveralDisplaysChooseTheMainOneAndWaitForItsLayout() throws {
        let session = session()
        _ = session.begin(context())
        let s7 = try Notes.vector("S7")
        var twoShown = Array(s7[12...])
        // All displays shown: the current display ffffffff.
        twoShown.replaceSubrange(12..<16, with: [0xff, 0xff, 0xff, 0xff])
        let size = RemotePixelSize(width: 2560, height: 1600)
        let effects = session.framed(unit(1105, twoShown), context(size))
        XCTAssertEqual(sends(effects), [try Notes.vector("S3")])
        XCTAssertEqual(session.stage, .display(2_773_443, size))
        // Its answer: the main display alone, scale 2, so the host scale.
        let alone = session.framed(unit(1105, Array(s7[12...])), context(size))
        XCTAssertEqual(sends(alone).map { $0.first }, [8])
    }

    func testWithoutALayoutTheFirstArmIsInServerInitsSizeAndNoPointerSpaceIsSet() {
        let session = session()
        _ = session.begin(context())
        let effects = session.timerFired(StandardSession.Timer.firstLayout, context())
        XCTAssertEqual(sends(effects), [hex("03 00 0000 0000 0b40 0708"), hex("09 00 0001 00000000 0000 0000 0b40 0708")])
        XCTAssertFalse(words(effects).contains { $0.hasPrefix("space") })
        XCTAssertTrue(words(effects).contains("connected"))
    }

    func testAHostScaleWithoutAnAnswerArmsAfterRow80sTime() {
        let session = session()
        _ = session.begin(context())
        _ = session.framed(layout(), context())
        let effects = session.timerFired(StandardSession.Timer.hostScaleAnswer, context(at: 3 * Self.second))
        XCTAssertEqual(sends(effects).map { $0.first }, [3, 9])
        XCTAssertTrue(words(effects).contains("note hostscale.unanswered"))
    }

    func testNoFirstPictureEndsTheSessionAndAPictureStopsTheTimer() {
        let late = session()
        _ = armed(late)
        XCTAssertTrue(words(late.timerFired(StandardSession.Timer.firstPicture, context(Self.half))).first?
            .hasPrefix("fail") ?? false)
        let prompt = session()
        _ = armed(prompt)
        XCTAssertEqual(words(prompt.pictureBegan(context(Self.half))), ["cancel \(StandardSession.Timer.firstPicture)"])
        XCTAssertEqual(words(prompt.timerFired(StandardSession.Timer.firstPicture, context(Self.half))), [])
    }

    // MARK: Arming

    func testEveryLayoutAndEveryDesktopSizeAfterTheFirstArmOwesAnArmTheSameSizeIncluded() {
        let session = session()
        _ = armed(session)
        _ = session.pictureBegan(context(Self.half, at: 100 * Self.ms))
        let again = session.framed(.dialect(.desktopSize(Self.half)), context(Self.half, at: 2 * Self.second))
        XCTAssertEqual(sends(again), Self.armAtHalf)
        let layoutAgain = session.framed(layout(Self.half, host: 0.5), context(Self.half, at: 3 * Self.second))
        XCTAssertEqual(sends(layoutAgain), Self.armAtHalf)
    }

    func testTheBrakeHoldsTheFifthArmInASecondAndNeverDropsIt() {
        let session = session()
        _ = armed(session)
        // Three more answers in the same second pass; the next ones wait.
        for step in 1...3 {
            let size = RemotePixelSize(width: 1440, height: 900 - step)
            let effects = session.framed(.dialect(.desktopSize(size)), context(size, at: UInt64(step) * Self.ms))
            XCTAssertEqual(sends(effects).count, 2, "answer \(step)")
        }
        let newest = RemotePixelSize(width: 1000, height: 800)
        let held = session.framed(.dialect(.desktopSize(Self.half)), context(Self.half, at: 10 * Self.ms))
        XCTAssertEqual(words(held), ["timer \(StandardSession.Timer.brake)"])
        XCTAssertEqual(sends(session.framed(.dialect(.desktopSize(newest)), context(newest, at: 20 * Self.ms))), [])
        // A second after the first: one arm, in the newest size.
        let late = session.timerFired(StandardSession.Timer.brake, context(newest, at: Self.second))
        XCTAssertEqual(sends(late), [hex("03 00 0000 0000 03e8 0320"), hex("09 00 0001 00000000 0000 0000 03e8 0320")])
        XCTAssertEqual(sends(session.timerFired(StandardSession.Timer.brake, context(newest, at: 2 * Self.second))), [])
    }

    func testTheFourthAnswerToTheSameLayoutWaitsForAPicture() {
        let session = session()
        _ = armed(session)
        _ = session.pictureBegan(context(Self.half, at: 100 * Self.ms))
        let start = 2 * Self.second
        for step in 0..<3 {
            let at = start + UInt64(step) * 300 * Self.ms
            XCTAssertEqual(sends(session.framed(layout(Self.half, host: 0.5), context(Self.half, at: at))).count, 2)
        }
        let fourth = session.framed(layout(Self.half, host: 0.5), context(Self.half, at: start + 900 * Self.ms))
        XCTAssertEqual(words(fourth).last, "timer \(StandardSession.Timer.brake)")
        XCTAssertEqual(sends(fourth), [])
        XCTAssertEqual(sends(session.pictureBegan(context(Self.half, at: start + 950 * Self.ms))), Self.armAtHalf)
    }

    func testAfterTheFirstPictureTheWatchdogSendsTheArmOnceMoreThenEnds() {
        let session = session()
        _ = armed(session)
        _ = session.pictureBegan(context(Self.half, at: 100 * Self.ms))
        let arm = session.framed(.dialect(.desktopSize(Self.half)), context(Self.half, at: 2 * Self.second))
        XCTAssertTrue(words(arm).contains("timer \(StandardSession.Timer.watchdog)"))
        // Arms in between do not start the count again.
        let between = session.framed(.dialect(.desktopSize(Self.half)), context(Self.half, at: 5 * Self.second))
        XCTAssertFalse(words(between).contains("timer \(StandardSession.Timer.watchdog)"))
        let first = session.timerFired(StandardSession.Timer.watchdog, context(Self.half, at: 12 * Self.second))
        XCTAssertEqual(sends(first), Self.armAtHalf)
        let second = session.timerFired(StandardSession.Timer.watchdog, context(Self.half, at: 22 * Self.second))
        XCTAssertTrue(words(second).first?.hasPrefix("fail") ?? false, "\(words(second))")
    }

    func testAFullRequestOwedGoesOutAfterTheFirstArmOnly() {
        let session = session()
        _ = session.begin(context())
        XCTAssertEqual(sends(session.framed(.dialect(.fullRequestOwed), context())), [])
        _ = session.framed(layout(), context())
        _ = session.framed(layout(Self.half, host: 0.5), context(Self.half))
        let owed = session.framed(.dialect(.fullRequestOwed), context(Self.half, at: Self.ms))
        XCTAssertEqual(sends(owed), [Self.armAtHalf[0]])
    }

    func testThreeUnreadRectanglesInARowEndTheSessionAndAPictureBetweenResetsTheCount() {
        let session = session()
        _ = armed(session)
        let tiles = RectHeader(x: 0, y: 0, width: 16, height: 16, encoding: 1011)
        let skipped = SessionItem.dialect(.extensionSkipped(kind: .rectangle(tiles), bytes: 4))
        let unread = SessionItem.dialect(.recordNote(.unknownEncoding(RectHeader(x: 0, y: 0, width: 4, height: 4,
                                                                                 encoding: 1101))))
        XCTAssertFalse(words(session.framed(skipped, context(Self.half))).contains { $0.hasPrefix("fail") })
        XCTAssertFalse(words(session.framed(unread, context(Self.half))).contains { $0.hasPrefix("fail") })
        _ = session.pictureBegan(context(Self.half))
        XCTAssertFalse(words(session.framed(skipped, context(Self.half))).contains { $0.hasPrefix("fail") })
        XCTAssertFalse(words(session.framed(skipped, context(Self.half))).contains { $0.hasPrefix("fail") })
        XCTAssertTrue(words(session.framed(unread, context(Self.half))).contains { $0.hasPrefix("fail") })
    }

    /// No offer goes out yet, so whatever a Mac says about media is noted,
    /// sends nothing and changes nothing (20.1, 20.7).
    func testWhatAMacSaysAboutMediaIsNotedAndNothingElse() throws {
        let session = session()
        _ = armed(session)
        let ports = hex("0024 0001 0001 00000000 17d4 00000001 17d5 00000001") + [UInt8](repeating: 0, count: 16)
        let answer = MediaAnswerTests.answer([], [])
        let message = SessionItem.dialect(.extensionUnit(
            ExtensionUnit(kind: .message(28), bytes: Chunk(Data([28, 0, 0, 0]), ledger: ledger).whole)))
        var details: [String] = []
        for item in [unit(1010, ports), unit(1010, answer), unit(1010, [0, 0]), message] {
            let effects = session.framed(item, context(Self.half))
            guard effects.count == 1, case .note(let note) = effects[0] else { return XCTFail("\(words(effects))") }
            details.append("\(note.code): \(note.detail)")
        }
        XCTAssertEqual(details, ["media.announcement: ports 6100 and 6101",
                                 "media.announcement: answer, options 1, no sound, no picture",
                                 "media.announcement: unreadable, no version", "media.message: 4 bytes"])
        XCTAssertEqual(session.stage, .armed)
    }

    func testAReducedPictureEndsTheSessionAtOnce() {
        let session = session()
        _ = armed(session)
        let reduced = SessionItem.dialect(.recordNote(.unknownEncoding(RectHeader(x: 0, y: 0, width: 4, height: 4,
                                                                                  encoding: 1002))))
        XCTAssertTrue(words(session.framed(reduced, context(Self.half))).contains { $0.hasPrefix("fail") })
    }

    func testALayoutTooLargeForSeveralDisplaysAsksForTheMainOneOnceThenEnds() throws {
        let session = session()
        _ = session.begin(context())
        var huge = Array(try Notes.vector("S7")[12...])
        huge.replaceSubrange(8..<10, with: [0x40, 0x01])
        huge.replaceSubrange(12..<16, with: [0xff, 0xff, 0xff, 0xff])
        let first = session.framed(unit(1105, huge), context())
        XCTAssertEqual(sends(first), [try Notes.vector("S3")])
        XCTAssertTrue(words(first).contains { $0.hasPrefix("mode This Mac's displays together are too large") })
        // The layout that answers the start's SetEncodings (3.1 step 14) was
        // on its way already: all displays again, and no answer.
        XCTAssertEqual(words(session.framed(unit(1105, huge), context())), ["note layout"])
        // The main display alone, and too large as well: the end.
        var alone = huge
        alone.replaceSubrange(12..<16, with: try Notes.vector("S3")[4...])
        XCTAssertTrue(words(session.framed(unit(1105, alone), context())).contains { $0.hasPrefix("fail") })
    }

    /// Row 80's time is the only wait once the main display alone was asked
    /// for: none of the start's own may arm the session in the old size.
    func testWhileTheMainDisplayAloneIsAwaitedTheStartStandsStill() throws {
        var huge = Array(try Notes.vector("S7")[12...])
        huge.replaceSubrange(8..<10, with: [0x40, 0x01])
        huge.replaceSubrange(12..<16, with: [0xff, 0xff, 0xff, 0xff])
        // At the first layout, and while the host scale's answer is awaited.
        for isAsked in [false, true] {
            let session = session()
            _ = session.begin(context())
            var running: Set<Int> = [StandardSession.Timer.firstLayout]
            func follow(_ effects: [SessionEffect]) {
                for effect in effects {
                    if case .timer(let timer, _) = effect { running.insert(timer) }
                    if case .cancelTimer(let timer) = effect { running.remove(timer) }
                }
            }
            if isAsked {
                follow(session.framed(layout(), context()))
                XCTAssertTrue(running.contains(StandardSession.Timer.hostScaleAnswer))
            }
            follow(session.framed(unit(1105, huge), context()))
            XCTAssertEqual(running, [StandardSession.Timer.mainAloneAnswer], "asked: \(isAsked)")
            // The layout that fits goes on with the start from there.
            let answer = session.framed(layout(current: 1), context())
            follow(answer)
            XCTAssertEqual(sends(answer), [try Notes.vector("S4")], "the host scale of the display shown")
            XCTAssertEqual(running, [StandardSession.Timer.hostScaleAnswer])
        }
    }

    /// The owner's choice of all displays was answered, by a layout too
    /// large: nobody is told that the Mac did not switch.
    func testAChoiceOfAllDisplaysThatIsTooLargeIsNotCalledUnanswered() throws {
        var huge = Array(try Notes.vector("S7")[12...])
        huge.replaceSubrange(8..<10, with: [0x40, 0x01])
        huge.replaceSubrange(12..<16, with: [0xff, 0xff, 0xff, 0xff])
        let session = session()
        _ = armed(session)
        _ = session.framed(layout(Self.half, host: 0.5, current: 1), context(Self.half))
        XCTAssertEqual(sends(session.ownerRequested(.display(nil), context(Self.half))), [try Notes.vector("S3", block: 1)])
        let effects = words(session.framed(unit(1105, huge), context(Self.half)))
        XCTAssertTrue(effects.contains("cancel \(StandardSession.Timer.displayAnswer)"), "\(effects)")
    }

    /// The displays were too large together at the start already, and the
    /// main one came up alone. The owner may choose all of them all the
    /// same, as often as wished: each time the main one is shown again.
    func testEachChoiceOfAllDisplaysThatAreTooLargeShowsTheMainOneAgain() throws {
        var huge = Array(try Notes.vector("S7")[12...])
        huge.replaceSubrange(8..<10, with: [0x40, 0x01])
        huge.replaceSubrange(12..<16, with: [0xff, 0xff, 0xff, 0xff])
        let session = session()
        _ = session.begin(context())
        _ = session.framed(unit(1105, huge), context())
        _ = session.framed(layout(current: 1), context())
        let main = layout(Self.half, host: 0.5, current: 1)
        XCTAssertTrue(words(session.framed(main, context(Self.half))).contains("connected"))
        for choice in 1...3 {
            let now = context(Self.half, at: UInt64(choice) * 10 * Self.second)
            XCTAssertEqual(sends(session.ownerRequested(.display(nil), now)), [try Notes.vector("S3", block: 1)])
            let answer = session.framed(unit(1105, huge), now)
            XCTAssertEqual(sends(answer), [try Notes.vector("S3")], "choice \(choice)")
            XCTAssertTrue(words(answer).contains { $0.hasPrefix("mode This Mac's displays together are too large") })
            // Chosen once more before the main one is there: the answer is
            // known, and row 80's time is for the main one.
            XCTAssertEqual(words(session.ownerRequested(.display(nil), now)), ["note display.tooLarge"])
            let shown = words(session.framed(main, now))
            XCTAssertTrue(shown.contains("cancel \(StandardSession.Timer.mainAloneAnswer)"), "\(shown)")
            XCTAssertFalse(shown.contains { $0.hasPrefix("fail") }, "\(shown)")
        }
        // Without a choice of the owner's between them, once is enough.
        XCTAssertTrue(words(session.framed(unit(1105, huge), context(Self.half))).contains { $0.hasPrefix("fail") })
    }

    func testTheMainDisplayAloneWaitsRow80sTimeThenEndsAndALayoutThatFitsAnswersIt() throws {
        var huge = Array(try Notes.vector("S7")[12...])
        huge.replaceSubrange(8..<10, with: [0x40, 0x01])
        huge.replaceSubrange(12..<16, with: [0xff, 0xff, 0xff, 0xff])
        let unanswered = session()
        _ = unanswered.begin(context())
        let asked = unanswered.framed(unit(1105, huge), context())
        XCTAssertEqual(words(asked).last, "timer \(StandardSession.Timer.mainAloneAnswer)")
        let late = unanswered.timerFired(StandardSession.Timer.mainAloneAnswer, context(at: 3 * Self.second))
        XCTAssertEqual(late.count, 1)
        XCTAssertTrue(words(late).contains { $0.hasPrefix("fail") })
        let answered = session()
        _ = answered.begin(context())
        _ = answered.framed(unit(1105, huge), context())
        let answer = answered.framed(layout(), context())
        XCTAssertTrue(words(answer).contains("cancel \(StandardSession.Timer.mainAloneAnswer)"))
        XCTAssertEqual(words(answered.timerFired(StandardSession.Timer.mainAloneAnswer, context(at: 3 * Self.second))), [])
    }

    /// The session and the dialect of an attempt check a layout against the
    /// options' limits, as the opening, the framer and the decoder do.
    func testAnAttemptsLayoutIsCheckedAgainstTheOptionsLimits() throws {
        var options = RFBOptions.standard
        options.limits.framebufferSide = 2_000
        let configuration = PlusARDConfiguration(host: "example.invalid")
        let parts = ARDAttempts(configuration: configuration, limits: .standard, options: options).first().0
        // 2880 by 1800: within the standard limits, not within these.
        guard case .dialect(.extensionUnit(let unit)) = layout() else { return XCTFail("no layout") }
        let size = unit.bytes.withBytes { raw in parts.dialect.framebufferSize(raw) }
        XCTAssertNil(size)
        let session = parts.makeSession()
        _ = session.begin(context())
        XCTAssertTrue(words(session.framed(layout(), context())).contains { $0.hasPrefix("fail") })
    }

    // MARK: The cursor

    func testTheShapeAPlaceInsideTheFramebufferAndTheLayoutGoToTheDecoder() {
        let session = session()
        XCTAssertTrue(words(armed(session)).contains("decode"), "the layout, for its host scale")
        let shape = RectHeader(x: 1, y: 1, width: 2, height: 2, encoding: 1104)
        let shapeUnit = SessionItem.dialect(.extensionUnit(ExtensionUnit(kind: .rectangle(shape),
                                                                         bytes: Chunk(Data([0, 0, 3, 232, 0, 0, 0, 0]), ledger: ledger).whole)))
        XCTAssertEqual(words(session.framed(shapeUnit, context(Self.half))), ["decode"])
        let inside = unit(1100, [])
        XCTAssertEqual(words(session.framed(inside, context(Self.half))), ["decode"])
        let outside = SessionItem.dialect(.extensionUnit(ExtensionUnit(
            kind: .rectangle(RectHeader(x: 1440, y: 10, width: 0, height: 0, encoding: 1100)),
            bytes: Chunk(Data(), ledger: ledger).whole)))
        XCTAssertEqual(words(session.framed(outside, context(Self.half))), ["note pointer.outside"])
    }

    /// A shape on the wire before a layout that changes the host scale is
    /// drawn at the scale before it, however late the decoder reads it.
    func testTheHostScaleReachesTheShapesInTheOrderOfTheWire() throws {
        let session = session(.sharp)
        _ = session.begin(context())
        _ = session.framed(layout(host: 1), context())
        let s8 = try Notes.vector("S8")
        let header = RectHeader(x: 1, y: 1, width: 2, height: 2, encoding: 1104)
        let shape = SessionItem.dialect(.extensionUnit(ExtensionUnit(kind: .rectangle(header),
                                                                     bytes: Chunk(Data(s8[12...]), ledger: ledger).whole)))
        // The decoding lane is behind: it reads the units only once the
        // session has seen all three.
        var units: [ExtensionUnit] = []
        for effects in [session.framed(shape, context()), session.framed(layout(Self.half, host: 0.5), context(Self.half)),
                        session.framed(shape, context(Self.half))] {
            for case .decode(let unit) in effects { units.append(unit) }
        }
        XCTAssertEqual(units.count, 3)
        let decoder = StandardDecoder(limits: .standard)
        let widths = try units.flatMap { unit in
            try decoder.decode(unit).get().compactMap { output -> Int? in
                guard case .cursor(.pixels(let pixels)) = output else { return nil }
                return pixels.width
            }
        }
        XCTAssertEqual(widths, [2, 1])
    }

    // MARK: Displays

    private func granted(_ effects: [SessionEffect]) -> RemoteBackendCapabilities? {
        for effect in effects { if case .post(.established(let granted, _)) = effect { return granted } }
        return nil
    }

    func testTheDisplayChoiceIsGrantedWithALayoutAndAChoiceWaitsForItsLayout() {
        let session = session()
        XCTAssertEqual(granted(armed(session))?.contains(.displayChoice), true)
        XCTAssertEqual(sends(session.ownerRequested(.display(nil), context(Self.half))), [], "all displays already")
        XCTAssertEqual(words(session.ownerRequested(.display(99), context(Self.half))), ["note display.unknown"])
        let choice = session.ownerRequested(.display(1), context(Self.half))
        XCTAssertEqual(sends(choice), [hex("0d 00 0000 00000001")])
        XCTAssertEqual(words(choice).last, "timer \(StandardSession.Timer.displayAnswer)")
        let late = session.timerFired(StandardSession.Timer.displayAnswer, context(Self.half, at: 3 * Self.second))
        XCTAssertEqual(words(late).last, "mode The Mac did not switch displays")
        _ = session.ownerRequested(.display(1), context(Self.half, at: 4 * Self.second))
        let answer = session.framed(layout(Self.half, host: 0.5, current: 1), context(Self.half, at: 4 * Self.second))
        XCTAssertTrue(words(answer).contains("cancel \(StandardSession.Timer.displayAnswer)"))
        XCTAssertTrue(words(answer).contains("displays 1 1"))
    }

    func testWithoutALayoutThereIsNothingToChoose() {
        let session = session()
        _ = session.begin(context())
        XCTAssertEqual(granted(session.timerFired(StandardSession.Timer.firstLayout, context())),
                       [.updateStatistics])
        XCTAssertEqual(sends(session.ownerRequested(.display(1), context())), [])
    }

    // MARK: The clipboard

    private func message(_ bytes: [UInt8]) -> SessionItem {
        .dialect(.extensionUnit(ExtensionUnit(kind: .message(bytes[0]), bytes: Chunk(Data(bytes), ledger: ledger).whole)))
    }

    func testWithTheClipboardOffNoWatchGoesOutAndTheMacsTextIsDropped() throws {
        let session = session()
        let effects = armed(session)
        XCTAssertFalse(sends(effects).contains { $0.first == 21 })
        XCTAssertTrue(effects.contains { if case .post(.established(let granted, _)) = $0 {
            return !granted.contains(.clipboardReceive) } else { return false } })
        XCTAssertEqual(words(session.framed(message(try Notes.vector("S14")), context(Self.half))), [])
    }

    func testFromTheMacTheWatchGoesBeforeTheFirstRequestAndATextIsDecoded() throws {
        let session = StandardSession(limits: .standard, rfbLimits: .standard, quality: .balanced, clipboard: .fromMac)
        let effects = armed(session)
        XCTAssertEqual(sends(effects).first, try Notes.vector("S5"))
        XCTAssertEqual(sends(effects).map { $0.first }, [21, 3, 9])
        XCTAssertTrue(effects.contains { if case .post(.established(let granted, _)) = $0 {
            return granted.contains(.clipboardReceive) } else { return false } })
        let notice = session.framed(message(try Notes.vector("S13")), context(Self.half))
        XCTAssertEqual(words(notice), ["timer \(StandardSession.Timer.clipboardNotice)"])
        XCTAssertEqual(words(session.framed(message(try Notes.vector("S14")), context(Self.half))),
                       ["cancel \(StandardSession.Timer.clipboardNotice)", "decode"])
        XCTAssertEqual(words(session.timerFired(StandardSession.Timer.clipboardNotice, context(Self.half))),
                       ["note clipboard.ask"])
    }

    func testThePhonesClipboardIsNeverSentAndTheMacsArrivesOnlyWhenAskedFor() {
        for choice in [PlusARDConfiguration.Clipboard.off, .fromMac] {
            let mac = FakeMac()
            let configuration = PlusARDConfiguration(host: "example.invalid", clipboard: choice)
            let backend = PlusARDBackend(configuration: configuration, options: .patient, limits: .patient) { mac }
            let watcher = Watcher()
            backend.delegate = watcher
            backend.connect()
            watcher.wait { (watcher.isConnected && !watcher.cursors.isEmpty) || watcher.end != nil }
            if choice == .fromMac {
                watcher.wait { !watcher.clipboard.isEmpty }
            } else {
                watcher.wait(seconds: 0.5) { !watcher.clipboard.isEmpty }
            }
            XCTAssertEqual(watcher.clipboard, choice == .fromMac ? ["héllo ✓"] : [], "\(choice)")
            XCTAssertEqual(backend.capabilities.contains(.clipboardReceive), choice == .fromMac)
            XCTAssertFalse(backend.capabilities.contains(.clipboardSend))
            XCTAssertFalse(backend.sendClipboard("from the phone"))
            watcher.wait(seconds: 0.2) { false }
            // No ClientCutText, and no message of Apple's that could carry
            // the phone's clipboard (16.2), ever went to the Mac.
            XCTAssertFalse(mac.seen.contains { $0.first == 6 || $0.first == 31 })
            backend.disconnect()
            watcher.wait { watcher.end != nil }
        }
    }

    // MARK: Notices

    func testNoticeElevenArmsAgainWhenNoLayoutFollowsAndALayoutCancelsIt() {
        let session = session()
        _ = armed(session)
        _ = session.pictureBegan(context(Self.half, at: 100 * Self.ms))
        let eleven = message([0x14, 0, 0, 4, 0, 1, 0, 11])
        XCTAssertEqual(words(session.framed(eleven, context(Self.half))), ["timer \(StandardSession.Timer.sessionNotice)"])
        let fired = session.timerFired(StandardSession.Timer.sessionNotice, context(Self.half, at: 3 * Self.second))
        XCTAssertEqual(sends(fired), Self.armAtHalf)
        _ = session.framed(eleven, context(Self.half, at: 5 * Self.second))
        let layout = session.framed(layout(Self.half, host: 0.5), context(Self.half, at: 6 * Self.second))
        XCTAssertTrue(words(layout).contains("cancel \(StandardSession.Timer.sessionNotice)"))
        XCTAssertEqual(words(session.framed(message([0x14, 0, 0, 4, 0, 1, 0, 4]), context(Self.half))), [])
        XCTAssertEqual(words(session.framed(message([0x14, 0, 0, 4, 0, 1, 0, 9]), context(Self.half))),
                       ["note notice.other"])
    }

    // MARK: Against the fake Mac

    private func connect(_ mac: FakeMac, quality: PlusARDConfiguration.Quality = .balanced)
        -> (PlusARDBackend, Watcher) {
        let configuration = PlusARDConfiguration(host: "example.invalid", quality: quality)
        let backend = PlusARDBackend(configuration: configuration, options: .patient, limits: .patient) { mac }
        let watcher = Watcher()
        backend.delegate = watcher
        backend.statsSink = watcher.stats
        backend.connect()
        return (backend, watcher)
    }

    func testAStandardSessionAgainstTheFakeMacShowsAPictureAtTheHalfSize() {
        let mac = FakeMac()
        let (backend, watcher) = connect(mac)
        let half = CGSize(width: 32, height: 24)
        // The size reaches the main actor from the decoding queue, behind
        // the statistics, which do not pass the main actor.
        watcher.wait { (watcher.isConnected && watcher.stats.updates >= 1 && watcher.sizes.last == half)
            || watcher.end != nil }
        XCTAssertTrue(watcher.isConnected, "\(watcher.states)")
        XCTAssertGreaterThanOrEqual(watcher.stats.updates, 1)
        XCTAssertEqual(watcher.modes.first?.name, "Standard")
        XCTAssertEqual(watcher.sizes.last, half)
        // The start of design 4.1, in records, in order, byte for byte.
        watcher.wait { mac.seen.count >= 6 }
        // SetEncodings, 13 of them, 1101 last: 16, 6, 1, 0, 1104, 1100,
        // 1105, 1109, 1107, 1110, -239, -223, 1101.
        var list = hex("02 00 000d 00000010 00000006 00000001 00000000 00000450 0000044c 00000451")
        list += hex("00000455 00000453 00000456 ffffff11 ffffff21 0000044d")
        let start: [[UInt8]] = [
            // All displays.
            hex("0d 01 0000 00000000"),
            // SetPixelFormat: 32 bits, depth 24, little-endian, true colour,
            // each colour to 255, red at 16, green at 8, blue at 0.
            hex("00 000000 20 18 00 01 00ff 00ff 00ff 10 08 00 000000"),
            list,
            // The host scale: 1 / 2, a big-endian double.
            hex("08 00 3fe0000000000000"),
            // A request for everything at the half size, 32 by 24.
            hex("03 00 0000 0000 0020 0018"),
            // Automatic updates for the same area.
            hex("09 00 0001 00000000 0000 0000 0020 0018"),
        ]
        XCTAssertEqual(Array(mac.seen.prefix(6)), start)
        XCTAssertEqual(mac.automaticUpdates, 1)
        // The shape came at the full size and is drawn at the half (13.4).
        watcher.wait { !watcher.cursors.isEmpty && !watcher.pointers.isEmpty }
        XCTAssertEqual(watcher.cursors.last, [1, 1, 0, 0])
        XCTAssertEqual(watcher.pointers.last, CGPoint(x: 5, y: 6))
        backend.disconnect()
        watcher.wait { watcher.end != nil }
    }

    func testAStandardSessionOverALoopbackSocket() throws {
        let mac = FakeMac()
        let loopback = try XCTUnwrap(LoopbackMac(mac: mac))
        defer { loopback.stop() }
        // The public initialiser: PlusRFB's NetworkByteStream to 127.0.0.1.
        let backend = PlusARDBackend(configuration: PlusARDConfiguration(host: "127.0.0.1", port: loopback.port))
        let watcher = Watcher()
        backend.delegate = watcher
        backend.statsSink = watcher.stats
        backend.connect()
        let half = CGSize(width: 32, height: 24)
        watcher.wait { (watcher.isConnected && watcher.stats.updates >= 1 && watcher.sizes.last == half)
            || watcher.end != nil }
        XCTAssertTrue(watcher.isConnected, "\(watcher.states)")
        XCTAssertEqual(watcher.modes.first?.name, "Standard")
        XCTAssertEqual(watcher.sizes.last, half)
        watcher.wait { mac.seen.contains { $0.first == 9 } }
        XCTAssertTrue(mac.seen.contains { $0.first == 9 })
        backend.disconnect()
        watcher.wait { watcher.end != nil }
        XCTAssertEqual(watcher.end, .some(nil))
    }

    /// Two displays that together are too large: the Mac's layouts after the
    /// login and after SetEncodings both say so before it has read the
    /// choice of the main one, and the session comes up all the same.
    func testTwoDisplaysTooLargeTogetherShowTheMainOneAlone() {
        let mac = FakeMac()
        mac.displays = 2
        var options = RFBOptions.patient
        options.limits.framebufferPixels = 5_000
        let configuration = PlusARDConfiguration(host: "example.invalid", quality: .sharp)
        let backend = PlusARDBackend(configuration: configuration, options: options, limits: .patient) { mac }
        let watcher = Watcher()
        backend.delegate = watcher
        backend.statsSink = watcher.stats
        backend.connect()
        watcher.wait { (watcher.isConnected && watcher.stats.updates >= 1) || watcher.end != nil || watcher.modes.count > 2 }
        XCTAssertEqual(watcher.modes.map(\.name), ["Standard", "Standard"], "the same session, with its notice")
        XCTAssertTrue(watcher.isConnected, "\(watcher.states)")
        XCTAssertEqual(watcher.displays.last?.1, 7)
        backend.disconnect()
        watcher.wait { watcher.end != nil }
    }

    /// The same Mac, if it answers the choice of all displays with a layout,
    /// which is not known of a real one (17.2): the session stays Standard,
    /// and shows the main display again after every such choice.
    func testChoosingAllDisplaysThatAreTooLargeKeepsTheSession() {
        let mac = FakeMac()
        mac.displays = 2
        mac.answersAllDisplays = true
        var options = RFBOptions.patient
        options.limits.framebufferPixels = 5_000
        let configuration = PlusARDConfiguration(host: "example.invalid", quality: .sharp)
        let backend = PlusARDBackend(configuration: configuration, options: options, limits: .patient) { mac }
        let watcher = Watcher()
        backend.delegate = watcher
        backend.statsSink = watcher.stats
        backend.connect()
        watcher.wait { (watcher.isConnected && watcher.stats.updates >= 1) || watcher.end != nil }
        let main = hex("0d 00 0000 00000007")
        for choice in 1...2 {
            let updates = watcher.stats.updates
            XCTAssertTrue(backend.chooseDisplay(nil))
            // The notice, the main display asked for, the session armed for
            // it, and a picture. Without the arming a picture still on its
            // way from before would do, and the next choice would come while
            // the main display is awaited.
            watcher.wait { (watcher.modes.count == 2 + choice && mac.seen.filter { $0 == main }.count == 1 + choice
                && mac.automaticUpdates == 1 + choice && watcher.stats.updates > updates) || watcher.end != nil || watcher.modes.last?.name != "Standard" }
            XCTAssertEqual(mac.seen.filter { $0 == main }.count, 1 + choice)
        }
        XCTAssertEqual(watcher.modes.map(\.name), ["Standard", "Standard", "Standard", "Standard"])
        XCTAssertEqual(watcher.modes.last?.notice, "This Mac's displays together are too large for this phone; showing the main one")
        XCTAssertEqual(watcher.states, [.connecting, .connected])
        XCTAssertEqual(watcher.displays.last?.1, 7)
        backend.disconnect()
        watcher.wait { watcher.end != nil }
        XCTAssertEqual(watcher.end, .some(nil))
    }

    func testTwoDisplaysShowTheMainOneAlone() {
        let mac = FakeMac()
        mac.displays = 2
        let (backend, watcher) = connect(mac, quality: .sharp)
        let main = CGSize(width: 64, height: 48)
        watcher.wait { (watcher.isConnected && watcher.stats.updates >= 1 && watcher.sizes.last == main)
            || watcher.end != nil }
        XCTAssertTrue(watcher.isConnected, "\(watcher.states)")
        watcher.wait { mac.seen.count >= 6 }
        XCTAssertEqual(Array(mac.seen.map { $0.first ?? 0 }.prefix(6)), [13, 0, 2, 13, 3, 9])
        XCTAssertEqual(mac.seen[3], hex("0d 00 0000 00000007"))
        XCTAssertEqual(watcher.sizes.last, main)
        // The owner sees both displays, the main one shown, and may choose.
        XCTAssertEqual(watcher.displays.last?.0.map { $0.id }, [7, 8])
        XCTAssertEqual(watcher.displays.last?.1, 7)
        XCTAssertTrue(backend.capabilities.contains(.displayChoice))
        XCTAssertTrue(backend.chooseDisplay(8))
        watcher.wait { watcher.displays.last?.1 == 8 }
        XCTAssertTrue(mac.seen.contains(hex("0d 00 0000 00000008")))
        XCTAssertEqual(watcher.displays.last?.1, 8)
        backend.disconnect()
        watcher.wait { watcher.end != nil }
    }
}
