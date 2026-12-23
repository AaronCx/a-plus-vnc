import Foundation
import RemoteCore
import Synchronization
import VideoToolbox
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// Whole sessions that go over to video and back (docs/protocol/ard.md
/// 29.4 and 29.5): the public backend, a fake Mac with a login, records and
/// rectangles, and its media over UDP on the loopback.
///
/// No test says how fast anything is. One about a wait shortens that wait and
/// no other; where video has to run meanwhile, the wait is long enough for a
/// slow machine to keep it going.
@MainActor
final class HighPerformanceTests: XCTestCase {
    private typealias Habits = MediaPlay.Habits
    private typealias Reason = RemoteSessionMode.VideoFailure

    private static func habits(_ change: (inout Habits) -> Void) -> Habits {
        var habits = Habits()
        change(&habits)
        return habits
    }

    /// Long enough for video to go on on a slow machine, and short enough to
    /// wait for.
    private static func limits(_ wait: WritableKeyPath<ARDLimits, UInt64>, seconds: UInt64) -> ARDLimits {
        var limits = ARDLimits.patient
        limits[keyPath: wait] = seconds * 1_000_000_000
        return limits
    }

    /// The names of the modes and their reasons, in order.
    private func modes(_ session: VideoSession) -> [String] {
        session.watcher.modes.map { $0.name + ($0.videoFailure.map { ": \($0.rawValue)" } ?? "") }
    }

    /// The offers a Mac got.
    private func offers(_ mac: FakeMac) -> Int { mac.seen.filter { $0.first == 28 }.count }
    private func requests(_ mac: FakeMac) -> Int { mac.seen.filter { $0.first == 3 }.count }
    /// The first eight bytes of every list it got in a record: how many
    /// numbers, and the first of them.
    private func lists(_ mac: FakeMac) -> [[UInt8]] { mac.seen.filter { $0.first == 2 }.map { Array($0.prefix(8)) } }
    private static let standardList: [UInt8] = [2, 0, 0, 13, 0, 0, 0, 16]
    private static let videoList: [UInt8] = [2, 0, 0, 14, 0, 0, 0x03, 0xf2]

    /// The way back as it is after every offer (29.5): one more connection, in
    /// which there is no word of video; the owner knows why, and hears of no
    /// end; and what was on the screen stays until the new connection has a
    /// picture.
    private func assertTheWayBack(_ session: VideoSession, _ reason: Reason, _ sentence: String, _ name: String = "",
                                  file: StaticString = #filePath, line: UInt = #line) {
        session.wait(name, file: file, line: line) { session in
            let calls = session.screen.recorded
            return session.macs.count == 2 && calls[(calls.lastIndex(of: .attach) ?? 0)...].contains(.end)
                && session.watcher.states == [.connecting, .connected, .connecting, .connected]
        }
        guard session.macs.count == 2 else { return }
        XCTAssertEqual(session.watcher.modes.last, RemoteSessionMode(name: "Standard", isEncrypted: true, notice: sentence,
                                                                     videoFailure: reason), name, file: file, line: line)
        let calls = session.screen.recorded
        XCTAssertEqual(calls.filter { $0 == .attach }.count, 2, name, file: file, line: line)
        XCTAssertFalse(calls.contains(.detach) || calls.contains(.videoEnd), name, file: file, line: line)
        // Between the last picture of the one and the first of the other the
        // sink has heard nothing but whose it is.
        if let last = calls.lastIndex(of: .video(128, 128)) {
            XCTAssertEqual(calls[last + 1], .attach, name, file: file, line: line)
        }
        XCTAssertEqual(session.watcher.requests, 2, "\(name): asked once for each login", file: file, line: line)
        XCTAssertEqual(lists(session.macs[1]), [Self.standardList], name, file: file, line: line)
        // And it goes on, without another offer.
        let updates = session.watcher.stats.updates
        session.macs[1].paint()
        session.wait(name, file: file, line: line) { $0.watcher.stats.updates > updates && $0.screen.isShowingSurface }
        XCTAssertEqual(offers(session.macs[1]), 0, name, file: file, line: line)
        XCTAssertEqual(session.macs.count, 2, name, file: file, line: line)
    }

    // MARK: Over

    func testASessionGoesOverToVideoOnceItsScreenIsShown() throws {
        let session = VideoSession()
        session.connectWithVideo()
        session.watch(30)
        XCTAssertEqual(modes(session), ["Standard", "High Performance"])
        XCTAssertEqual(session.watcher.modes.last, RemoteSessionMode(name: "High Performance", isEncrypted: true,
                                                                     notice: nil))
        XCTAssertEqual(session.screen.shown, .video(width: 128, height: 128))
        // The surface was whole before the first picture of video, and nothing
        // was said of it afterwards.
        let calls = session.screen.recorded
        let first = try XCTUnwrap(calls.firstIndex(of: .video(128, 128)))
        XCTAssertTrue(calls[..<first].contains(.end))
        XCTAssertTrue(calls[first...].allSatisfy { $0 == .video(128, 128) })
        // The first list is Standard's. The one that 1010 leads comes behind
        // the first request for a picture, and right behind it the one offer.
        let seen = session.mac.seen
        XCTAssertEqual(lists(session.mac), [Self.standardList, Self.videoList])
        XCTAssertEqual(offers(session.mac), 1)
        let firstRequest = try XCTUnwrap(seen.firstIndex { $0.first == 3 })
        let secondList = try XCTUnwrap(seen.lastIndex { $0.first == 2 })
        XCTAssertGreaterThan(secondList, firstRequest)
        XCTAssertEqual(seen[secondList + 1].first, 28)
        // The rest of the list is the same.
        XCTAssertEqual(seen[secondList][8...], try XCTUnwrap(seen.first { $0.first == 2 })[4...])
        XCTAssertEqual(session.shared.questions, 1)
        XCTAssertEqual(session.macs.count, 1)
        session.finish()
    }

    /// The diagnostics of a whole session with video hold sizes and words:
    /// no byte of a proposal or a key, no identifier and no port.
    func testTheNotesNameNoKeyNoIdentifierAndNoPort() throws {
        let session = VideoSession()
        session.connectWithVideo()
        session.watch(70)
        let offer = try XCTUnwrap(session.mac.seen.first { $0.first == 28 })
        let receiver = try XCTUnwrap(session.shared.receivers.first)
        let texts = session.watcher.stats.notes.filter { $0.code.hasPrefix("media") }.map(\.detail)
        XCTAssertGreaterThanOrEqual(texts.count, 5)
        var secrets = [receiver.localPort(.sound), receiver.localPort(.picture), session.play.fake.sound.port,
                       session.play.fake.picture.port].map { "\($0)" }
        secrets += [MediaPlay.names.sound, MediaPlay.names.picture].flatMap { ["\($0)", String($0, radix: 16)] }
        secrets += stride(from: 20, to: offer.count - 4, by: 4).map { at in
            offer[at..<(at + 4)].map { String(format: "%02x", $0) }.joined()
        }
        // The first note names the ports the Mac announced: those are no
        // secret, and a live test wants to see them.
        for text in texts where !text.hasPrefix("ports") {
            for secret in secrets { XCTAssertFalse(text.contains(secret), "\(text) has \(secret)") }
        }
        session.finish()
    }

    /// What an app gets: nothing is handed in, and the client proposes what
    /// it has made itself. The Mac here reads it with the tests' own reader,
    /// listens to the two identifiers it finds, and answers in the short form.
    func testAClientWithNoProposalsFromOutsideMakesItsOwn() throws {
        XCTAssertNil(PlusARDConfiguration(host: "mac.example.invalid").mediaProposals)
        let session = VideoSession(MediaPlay.own, proposals: nil, prepare: { mac, _ in
            mac.displays = 2
            mac.pointsOfTheOthers = (64, 96)
        })
        session.connectWithVideo()
        session.waitUntilTheMacHearsUs()
        XCTAssertTrue(session.watcher.stats.notes.contains {
            $0.code == "media.announcement" && $0.detail == "answer, options 1, sound 145 bytes, picture 187 bytes"
        }, "\(session.watcher.stats.notes)")
        XCTAssertEqual(lists(session.mac), [Self.standardList, Self.videoList])
        // Another size is another offer with the same two proposals (27).
        XCTAssertTrue(session.backend.chooseDisplay(8))
        session.wait { $0.screen.shown == .video(width: 128, height: 192) }
        let proposals = session.play.proposals
        XCTAssertEqual(proposals.count, 2)
        let (first, second) = (try XCTUnwrap(proposals.first), try XCTUnwrap(proposals.last))
        XCTAssertNotEqual(first.sound.source, first.picture.source)
        XCTAssertNotEqual(first.sound.call, first.picture.call)
        XCTAssertEqual([first.sound.source, first.picture.source], [second.sound.source, second.picture.source])
        XCTAssertEqual([first.sound.call, first.picture.call], [second.sound.call, second.picture.call])
        // Neither the identifiers nor the calls are in what is logged.
        for text in session.watcher.stats.notes.map(\.detail) {
            for secret in ["\(first.sound.source)", "\(first.picture.source)", first.sound.call, first.picture.call] {
                XCTAssertFalse(text.contains(secret), text)
            }
        }
        session.finish()
    }

    /// Another connection of the same client is another client to the Mac.
    func testAConnectionMadeAnewProposesUnderOtherIdentifiers() throws {
        let session = VideoSession(MediaPlay.own, proposals: nil, displaySize: Self.tall)
        session.connect { $0.isVideoOn && $0.screen.shown == .video(width: 128, height: 192) }
        // 18.5: a turn is a new connection.
        XCTAssertTrue(session.backend.askForDisplay(Self.wide))
        session.wait { $0.macs.count == 2 && $0.play.offers == 1 }
        let made = try session.macs.map { try XCTUnwrap($0.media?.proposals.first) }
        XCTAssertEqual(Set(made.flatMap { [$0.sound.source, $0.picture.source] }).count, 4)
        XCTAssertEqual(Set(made.flatMap { [$0.sound.call, $0.picture.call] }).count, 4)
        session.finish()
    }

    /// What is handed in goes before what the client could make, and a client
    /// that wants no video makes nothing.
    func testProposalsAreMadeOnlyWhenTheyAreNeeded() {
        let made = Mutex(0)
        let propose: @Sendable () -> MediaProposals? = {
            made.withLock { $0 += 1 }
            return .own()
        }
        let handed = VideoSession(propose: propose)
        handed.connectWithVideo()
        handed.finish()
        let off = VideoSession(proposals: nil, propose: propose, isOn: false)
        off.connect { $0.screen.isShowingSurface }
        off.finish()
        XCTAssertEqual(made.withLock { $0 }, 0)
        let own = VideoSession(MediaPlay.own, proposals: nil, propose: propose)
        own.connectWithVideo()
        own.finish()
        XCTAssertEqual(made.withLock { $0 }, 1)
    }

    func testWithoutIdentifiersTheyAreLearnedFromTheMac() {
        var proposals = MediaPlay.proposals
        proposals.names = nil
        let session = VideoSession(Self.habits { $0.names = nil }, proposals: proposals)
        session.connectWithVideo()
        // Our reports go to it under the names it knows.
        session.wait { !$0.play.fake.mac.heard.isEmpty }
        session.finish()
    }

    /// Rectangles that come during video are decoded, because one that was
    /// left out would spoil the next, and the sink hears nothing of them.
    func testRectanglesDuringVideoAreDecodedAndNotShown() {
        let session = VideoSession()
        session.connectWithVideo()
        let updates = session.watcher.stats.updates
        for _ in 0..<5 { session.mac.paint() }
        session.wait { $0.watcher.stats.updates >= updates + 5 }
        session.watch()
        session.finish()
        XCTAssertFalse(session.screen.recorded.contains(.videoEnd))
    }

    /// The sink takes its time over an update, and video waits for it, not
    /// the media: of what came meanwhile the newest is shown.
    func testASlowSinkSeesTheNewestPicture() {
        let screen = ScreenRecorder(duringVideo: { usleep(60_000) })
        let session = VideoSession(screen: screen)
        session.connectWithVideo()
        session.watch(5)
        // Sixty a second come, and it takes at most seventeen.
        session.wait { ($0.shared.receivers.first?.counts.pictures ?? 0) > 2 * $0.screen.videoCount }
        session.finish()
    }

    // MARK: No offer at all

    func testNothingIsOfferedWhenNobodyAskedForVideo() {
        let session = VideoSession(isOn: false)
        session.connect { $0.watcher.stats.updates > 0 && $0.watcher.isConnected }
        session.mac.paint()
        session.wait { $0.watcher.stats.updates > 1 }
        XCTAssertEqual(lists(session.mac), [Self.standardList])
        XCTAssertEqual(offers(session.mac), 0)
        XCTAssertEqual(modes(session), ["Standard"])
        XCTAssertEqual(session.shared.receivers.count + session.shared.questions + session.screen.questions, 0)
        session.finish()
    }

    func testASinkThatCannotShowVideoGetsNoneAndNothingIsSaid() {
        let session = VideoSession(screen: ScreenRecorder(takesVideo: false))
        session.connect { $0.codes.contains("media.none") }
        session.mac.paint()
        session.wait { $0.watcher.stats.updates > 1 }
        XCTAssertEqual(offers(session.mac), 0)
        XCTAssertEqual(modes(session), ["Standard"])
        XCTAssertEqual(session.shared.receivers.count, 0)
        session.finish()
    }

    /// Everything that says no before an offer: the reason, the sentence of
    /// 29.4, no offer, no 1010 on any list, no socket, and a session that goes
    /// on as it was.
    func testEveryNoBeforeTheOfferIsToldAndChangesNothing() {
        let relay = RemoteStreamPath(address: LoopbackKind.ipv4.address, ownAddress: LoopbackKind.ipv4.address,
                                     usesProxy: true)
        let cases: [(String, Reason, String, () -> VideoSession)] = [
            ("no path", .needsDirectConnection, "High Performance needs a direct connection; using Standard",
             { VideoSession(path: nil) }),
            ("a proxy", .needsDirectConnection, "High Performance needs a direct connection; using Standard",
             { VideoSession(path: relay) }),
            ("no decoder", .cannotDecode, "This device cannot decode High Performance video; using Standard",
             { VideoSession(answer: .no(-12_906)) }),
            ("not now", .unavailable, "High Performance is not available at the moment; using Standard",
             { VideoSession(answer: .notNow(-12_903)) }),
            ("no proposals", .unavailable, "High Performance is not available at the moment; using Standard",
             { VideoSession(proposals: nil, propose: { nil }) }),
        ]
        for (name, reason, sentence, make) in cases {
            let session = make()
            session.connect(name) { $0.failure != nil }
            XCTAssertEqual(session.watcher.modes.last, RemoteSessionMode(name: "Standard", isEncrypted: true,
                                                                         notice: sentence, videoFailure: reason), name)
            let requests = requests(session.mac)
            session.mac.paint()
            session.wait(name) { $0.watcher.stats.updates > 1 && $0.screen.isShowingSurface }
            XCTAssertEqual(offers(session.mac), 0, name)
            XCTAssertEqual(lists(session.mac), [Self.standardList], name)
            XCTAssertEqual(self.requests(session.mac), requests, "\(name): nothing is asked for again")
            XCTAssertEqual(session.shared.receivers.count, 0, name)
            XCTAssertEqual(session.macs.count, 1, name)
            session.finish()
        }
    }

    /// The real rule, without the switch that lets tests through: a
    /// connection to this machine is an SSH forward as far as anybody knows.
    func testAForwardedPortIsNoDirectConnection() {
        let backend = MediaTools()
        XCTAssertFalse(backend.loopbackCounts)
        XCTAssertEqual(LoopbackKind.ipv4.path.isDirect(loopbackCounts: backend.loopbackCounts), false)
    }

    func testAPortThatIsTakenIsNotedAndTheOfferGoesOutAllTheSame() throws {
        // Both ports are the system's choice in these tests, so the first
        // question is answered by the note of a free one.
        let session = VideoSession()
        session.connectWithVideo()
        XCTAssertTrue(session.watcher.stats.notes.contains { $0.code == "media.open" })
        session.finish()
    }

    // MARK: Back, before anything was shown

    private let didNotOffer = "This Mac did not offer High Performance; using Standard"

    /// Row "did not answer": 10 seconds without an answer that can be read and
    /// has a picture in it, and without a packet. The Mac has 1010 on its list
    /// and sends no rectangles any more, whether it has said anything or not.
    func testAMacThatDoesNotAnswerIsConnectedToAgainWithoutVideo() {
        for replies in [[], [MediaPlay.Reply.nonsense], [.withoutPicture]] {
            let session = VideoSession(Self.habits { ($0.replies, $0.sendsVideo) = (replies, false) },
                                       limits: .impatient(\.mediaAnswerWait))
            session.connect("\(replies)") { $0.failure != nil }
            assertTheWayBack(session, .notOffered, didNotOffer, "\(replies)")
            XCTAssertEqual(offers(session.macs[0]), 1, "\(replies)")
            XCTAssertFalse(session.screen.recorded.contains(.video(128, 128)), "\(replies)")
            session.finish()
        }
    }

    /// The Mac says that it will not (20.7). Nobody waits for the ten minutes
    /// that this test gives it for an answer.
    func testARefusalEndsTheWaitAtOnce() {
        let session = VideoSession(Self.habits { ($0.replies, $0.sendsVideo) = ([.refusal], false) })
        session.connect { $0.failure != nil }
        assertTheWayBack(session, .notOffered, didNotOffer)
        XCTAssertTrue(session.watcher.stats.notes.contains { $0.code == "media.over" && $0.detail == "notOffered: refused" })
        session.finish()
    }

    /// The second offer is refused: the first picture of its display cannot
    /// come any more.
    func testARefusalOfAnotherDisplayEndsVideo() {
        let session = VideoSession(Self.habits { $0.offersTaken = 1 })
        session.connectWithVideo()
        session.mac.sendLayoutAgain(points: (64, 96))
        session.wait { $0.play.offers == 2 }
        session.mac.announce(MediaPlay.data(.refusal))
        assertTheWayBack(session, .notOffered, didNotOffer)
        session.finish()
    }

    /// One that comes when nothing is waited for refuses nothing.
    func testARefusalWhileVideoRunsIsPassedOver() {
        let session = VideoSession()
        session.connectWithVideo()
        session.mac.announce(MediaPlay.data(.refusal))
        session.wait { $0.watcher.stats.notes.contains { $0.detail.hasPrefix("refused") } }
        session.watch()
        XCTAssertTrue(session.isVideoOn)
        session.finish()
    }

    /// Packets under our keys count for more than an answer that cannot be
    /// read (29.4).
    func testVideoWithoutAReadableAnswerIsVideo() {
        for replies in [[], [MediaPlay.Reply.nonsense], [.withoutPicture]] {
            let session = VideoSession(Self.habits { $0.replies = replies })
            session.connectWithVideo()
            session.watch()
            session.finish()
        }
    }

    /// Row "answered, and no packet came".
    func testAnAnswerWithoutPacketsSaysThatThePortsAreClosed() {
        let session = VideoSession(Self.habits { $0.sendsVideo = false }, limits: .impatient(\.firstMediaPacketWait))
        session.connect { $0.failure != nil }
        assertTheWayBack(session, .portsClosed, "High Performance needs UDP ports 5900 and 5901; using Standard")
        session.finish()
    }

    /// Row "packets came and none passed its check".
    func testPacketsUnderOtherKeysSayThatTheProtocolHasChanged() {
        // Long enough that some have come when it is over.
        let session = VideoSession(Self.habits { $0.hasWrongKeys = true },
                                   limits: Self.limits(\.firstMediaPacketWait, seconds: 2))
        session.connect { $0.failure != nil }
        assertTheWayBack(session, .protocolChanged, "High Performance did not start (protocol change); using Standard")
        // It hears us no better than we it: that is what was arranged.
        for mac in session.macs { mac.media?.stop() }
        session.backend.disconnect()
        session.watcher.wait { session.watcher.end != nil }
        XCTAssertEqual(session.screen.problems, [])
    }

    /// Row "packets passed, and no picture could be decoded".
    func testPacketsWithoutAPictureCannotBeRead() {
        let session = VideoSession(limits: .impatient(\.firstVideoPictureWait))
        session.decoder.answer(nil)
        session.connect { $0.failure != nil }
        assertTheWayBack(session, .unreadable, "High Performance video could not be read; using Standard")
        XCTAssertFalse(session.screen.recorded.contains(.video(128, 128)))
        session.decoder.finishAll()
        session.finish()
    }

    /// The two rows about this device, found out only when video is here.
    func testADecoderThatIsMissingAfterAllIsToldAsWhatItIs() {
        for (status, reason, sentence) in [
            (kVTCouldNotFindVideoDecoderErr, Reason.cannotDecode,
             "This device cannot decode High Performance video; using Standard"),
            (kVTVideoDecoderNotAvailableNowErr, .unavailable,
             "High Performance is not available at the moment; using Standard"),
        ] {
            let session = VideoSession()
            session.decoder.refuse(status, status, status, status, status, status, status, status)
            session.connect("\(status)") { $0.failure != nil }
            assertTheWayBack(session, reason, sentence, "\(status)")
            session.finish()
        }
    }

    // MARK: Back from video

    /// Row "worked and stopped". The old surface has a picture in it that came
    /// during video; nobody sees that one, nor the old one behind the video,
    /// when the last picture of video goes.
    func testVideoThatStopsGivesWayToAConnectionWithoutIt() {
        let session = VideoSession(limits: Self.limits(\.mediaSilenceWait, seconds: 3))
        session.connectWithVideo()
        session.mac.paint()
        session.watch()
        session.play.fake.change { $0.isSilent = { _ in true } }
        assertTheWayBack(session, .stopped, "High Performance stopped; using Standard")
        XCTAssertEqual(modes(session), ["Standard", "High Performance", "Standard: stopped"])
        session.finish()
    }

    /// The picture's flow dies, and the sound's packets and its reports go on
    /// (row 96).
    func testAPictureThatStopsAloneGivesWayToo() {
        let session = VideoSession(limits: Self.limits(\.pictureSilenceWait, seconds: 3))
        session.connectWithVideo()
        session.waitUntilTheMacHearsUs()
        session.play.fake.loses { $0.flow == .picture }
        assertTheWayBack(session, .stopped, "High Performance stopped; using Standard")
        session.finish()
    }

    /// Every picture lacks a strip, and the Mac sends no key picture for it
    /// (row 97).
    func testAKeyPictureThatNeverComesGivesWayToo() {
        let session = VideoSession(limits: Self.limits(\.keyPictureWait, seconds: 3))
        session.connectWithVideo()
        session.play.fake.change { $0.answers = { _ in nil } }
        session.play.fake.loses { if case .strip(_, 1, _, _, _) = $0.label { true } else { false } }
        assertTheWayBack(session, .stopped, "High Performance stopped; using Standard")
        session.finish()
    }

    /// The system stops the app for longer than video waits for anything.
    /// That time does not count (row 93), so nothing connects again.
    func testAPauseOfTheClientIsNoEndOfVideo() throws {
        var limits = Self.limits(\.mediaSilenceWait, seconds: 3)
        (limits.pictureSilenceWait, limits.keyPictureWait) = (limits.mediaSilenceWait, limits.mediaSilenceWait)
        let session = VideoSession(limits: limits)
        session.connectWithVideo()
        session.waitUntilTheMacHearsUs()
        let goOn = MediaReceiverTests.hold(try XCTUnwrap(session.shared.receivers.first))
        session.watcher.wait(seconds: 5) { session.watcher.end != nil }
        goOn()
        session.watch(60)
        XCTAssertEqual(modes(session), ["Standard", "High Performance"])
        XCTAssertEqual(session.shared.connections, 1)
        XCTAssertEqual(offers(session.mac), 1)
        session.finish()
    }

    /// Row "decoding fails again and again" (row 68).
    func testStripsThatCannotBeDecodedAnyMoreCannotBeRead() {
        let session = VideoSession(limits: Self.limits(\.undecodedWait, seconds: 1))
        session.connectWithVideo()
        session.decoder.answer { _ in .failed(-12_909) }
        assertTheWayBack(session, .unreadable, "High Performance video could not be read; using Standard")
        session.finish()
    }

    /// The logins a client makes have an end: three, the one behind video
    /// included.
    func testTheEndOfVideoIsALoginLikeAnyOther() {
        let session = VideoSession(Self.habits { $0.sendsVideo = false }, limits: .impatient(\.firstMediaPacketWait),
                                   makeMac: { FakeMac(fault: $0 > 0 ? .garbageAfterPicture : .none) })
        session.connect { $0.watcher.end != nil }
        XCTAssertEqual(session.macs.count, 3, "Standard, Standard without video, and the basic session")
        XCTAssertNotNil(session.watcher.end ?? nil)
        // The basic session follows a broken one, as ever, not video.
        session.finish(detaches: 2)
    }

    // MARK: The brake, the watchdog and row 41 during video

    /// Layout after layout, and no rectangle for any of them: the watchdog
    /// would have ended the session twice over.
    func testLayoutsWithoutRectanglesDoNotEndAGoodVideoSession() {
        var limits = ARDLimits.patient
        limits.armWatchdog = 50_000_000
        // The Mac answers the list that comes with the offer with a layout, so
        // the watchdog would have its first chance before video is there.
        let session = VideoSession(limits: limits)
        session.connectWithVideo()
        let armed = session.mac.automaticUpdates
        for _ in 0..<4 { session.mac.sendLayoutAgain() }
        session.wait { $0.mac.automaticUpdates > armed }
        session.watcher.wait(seconds: 0.5) { session.watcher.end != nil }
        session.watch()
        XCTAssertNil(session.watcher.end ?? nil)
        XCTAssertEqual(session.macs.count, 1)
        XCTAssertTrue(session.isVideoOn)
        XCTAssertEqual(offers(session.mac), 1, "the size of the video has not changed")
        session.finish()
    }

    /// The host scale has changed the framebuffer to a quarter of the video's
    /// pixels before the offer, and it is the video that has them all.
    func testTheVideoHasTheDisplaysOwnSizeWhateverTheHostScale() {
        let session = VideoSession()
        session.connectWithVideo()
        XCTAssertEqual(session.watcher.sizes.last, CGSize(width: 64, height: 64))
        XCTAssertEqual(session.screen.shown, .video(width: 128, height: 128))
        session.finish()
    }

    // MARK: Another display

    func testADisplayOfAnotherSizeGetsAnOfferOfItsOwn() throws {
        let session = VideoSession(prepare: { mac, _ in
            mac.displays = 2
            mac.pointsOfTheOthers = (64, 96)
        })
        session.connectWithVideo()
        XCTAssertEqual(session.screen.shown, .video(width: 128, height: 128))
        XCTAssertTrue(session.backend.chooseDisplay(8))
        session.wait { $0.screen.shown == .video(width: 128, height: 192) }
        session.watch()
        XCTAssertEqual(session.play.offers, 2)
        XCTAssertEqual(modes(session), ["Standard", "High Performance"], "the mode has not changed")
        XCTAssertFalse(session.screen.recorded.contains(.videoEnd))
        // And back.
        XCTAssertTrue(session.backend.chooseDisplay(7))
        session.wait { $0.screen.shown == .video(width: 128, height: 128) }
        XCTAssertEqual(session.play.offers, 3)
        // Only the first offer of a connection brings a list.
        XCTAssertEqual(lists(session.mac), [Self.standardList, Self.videoList])
        session.finish()
    }

    /// 27: the size of the video says nothing about whose it is, and this Mac
    /// has ended its video with the display it was of.
    func testAnotherDisplayOfTheSameSizeGetsAnOfferOfItsOwnToo() {
        let session = VideoSession(prepare: { mac, _ in mac.displays = 2 })
        session.connectWithVideo()
        for (number, display) in [8, 7].enumerated() as EnumeratedSequence<[UInt32]> {
            XCTAssertTrue(session.backend.chooseDisplay(display))
            session.wait("\(display)") { $0.play.offers == number + 2 }
            session.wait("\(display)") { $0.codes.filter { $0 == "media.picture" }.count == number + 2 }
            session.watch()
        }
        XCTAssertEqual(session.macs.count, 1)
        XCTAssertEqual(modes(session), ["Standard", "High Performance"])
        session.finish()
    }

    /// Somebody changes the resolution at the Mac.
    func testALayoutThatNobodyAskedForIsFollowedToo() {
        let session = VideoSession()
        session.connectWithVideo()
        session.mac.sendLayoutAgain(points: (64, 96))
        session.wait { $0.screen.shown == .video(width: 128, height: 192) }
        XCTAssertEqual(session.play.offers, 2)
        session.finish()
    }

    /// Row 74: no picture of the new size, and no packet either.
    func testANewSizeThatIsNeverShownEndsVideo() {
        let session = VideoSession(Self.habits { $0.offersTaken = 1 },
                                   limits: Self.limits(\.firstVideoPictureWait, seconds: 3))
        session.connectWithVideo()
        session.waitUntilTheMacHearsUs()
        session.mac.sendLayoutAgain(points: (64, 96))
        assertTheWayBack(session, .stopped, "High Performance stopped; using Standard")
        XCTAssertEqual(session.macs[0].media?.offers, 2)
        session.finish()
    }

    /// Row 80: the Mac does not switch. Video goes on, and the mode that
    /// says so is still that of video.
    func testAChoiceTheMacIgnoresLeavesTheVideoAlone() {
        let session = VideoSession(limits: .impatient(\.displayAnswerWait), prepare: { mac, _ in mac.displays = 2 })
        // The choices at the start run into the short wait too, or do not.
        session.connectWithVideo()
        // All displays bring no layout from this Mac.
        XCTAssertTrue(session.backend.chooseDisplay(nil))
        session.wait { $0.watcher.modes.last?.notice == "The Mac did not switch displays" }
        XCTAssertEqual(session.watcher.modes.last?.name, "High Performance")
        session.finish()
    }

    /// The same Mac, which has ended its video all the same: from the end of
    /// row 80's time on its silence counts again.
    func testAfterAChoiceTheMacIgnoresVideoThatStopsIsNoticed() {
        var limits = Self.limits(\.mediaSilenceWait, seconds: 3)
        limits.displayAnswerWait = 100_000_000
        let session = VideoSession(limits: limits, prepare: { mac, _ in mac.displays = 2 })
        session.connectWithVideo()
        XCTAssertTrue(session.backend.chooseDisplay(nil))
        session.wait { $0.watcher.modes.last?.notice == "The Mac did not switch displays" }
        assertTheWayBack(session, .stopped, "High Performance stopped; using Standard")
        session.finish()
    }

    // MARK: A display of the owner's size

    private static let square = RemotePixelSize(width: 128, height: 128)
    private static let tall = RemotePixelSize(width: 128, height: 192)
    private static let taller = RemotePixelSize(width: 128, height: 256)
    private static let wide = RemotePixelSize(width: 192, height: 128)

    func testADisplayRequestLeadsTheSessionAndAnotherSizeFollowsInIt() throws {
        let session = VideoSession(displaySize: Self.tall)
        session.connect { $0.isVideoOn && $0.screen.shown == .video(width: 128, height: 192) }
        // In front of the display choice, the format and the list.
        XCTAssertEqual(session.mac.seen.prefix(4).map { $0.first }, [29, 13, 0, 2])
        XCTAssertEqual(session.mac.points.width, 64)
        XCTAssertEqual(session.mac.points.height, 96)
        // A square is no turn, whichever way round.
        XCTAssertTrue(session.backend.askForDisplay(Self.square))
        session.wait { $0.screen.shown == .video(width: 128, height: 128) }
        XCTAssertEqual(session.macs.count, 1)
        XCTAssertEqual(session.play.offers, 2)
        session.finish()
    }

    /// 18.5: a turn is a new connection, with video, that keeps the picture.
    func testATurnIsANewConnectionThatShowsVideoAgain() throws {
        let session = VideoSession(displaySize: Self.tall)
        session.connect { $0.isVideoOn && $0.screen.shown == .video(width: 128, height: 192) }
        XCTAssertTrue(session.backend.askForDisplay(Self.wide))
        session.wait { $0.macs.count == 2 && $0.watcher.states.filter { $0 == .connected }.count == 2 }
        let mode = try XCTUnwrap(session.watcher.modes.last { $0.name == "Standard" })
        XCTAssertNil(mode.videoFailure)
        XCTAssertNil(mode.notice)
        let second = session.macs[1]
        XCTAssertEqual(second.seen.first?.first, 29)
        XCTAssertEqual(second.points.width, 96)
        XCTAssertEqual(second.points.height, 64)
        session.wait { $0.play.offers == 1 }
        XCTAssertFalse(session.screen.recorded.contains(.detach))
        session.finish()
    }

    /// Row 79: one request at a time, and of those that wait the last one.
    func testOfSeveralSizesTheLastOneIsAskedFor() {
        let session = VideoSession(displaySize: Self.tall)
        session.connect { $0.isVideoOn && $0.screen.shown == .video(width: 128, height: 192) }
        // Of the first of these the Mac has no video. It may get its request
        // or be passed over: that depends on when the last one went out.
        XCTAssertTrue(session.backend.askForDisplay(Self.taller))
        XCTAssertTrue(session.backend.askForDisplay(Self.tall))
        XCTAssertTrue(session.backend.askForDisplay(Self.square))
        session.wait { $0.screen.shown == .video(width: 128, height: 128) }
        session.watch()
        XCTAssertLessThanOrEqual(session.mac.seen.filter { $0.first == 29 }.count, 3)
        XCTAssertEqual(session.macs.count, 1)
        session.finish()
    }

    func testADisplayRequestThatIsNotAnsweredChangesNothing() {
        var limits = ARDLimits.patient
        limits.displayRequestWait = 100_000_000
        let session = VideoSession(limits: limits, prepare: { mac, _ in mac.makesDisplays = false })
        session.connectWithVideo()
        XCTAssertTrue(session.backend.askForDisplay(Self.tall))
        session.wait { $0.watcher.modes.last?.notice == "The Mac did not change its display" }
        XCTAssertEqual(session.watcher.modes.last?.name, "High Performance")
        session.watch()
        XCTAssertEqual(session.play.offers, 1)
        session.finish()
    }

    /// The same once more, and video stops behind it: its silence counts.
    func testAfterARequestTheMacIgnoresVideoThatStopsIsNoticed() {
        var limits = Self.limits(\.mediaSilenceWait, seconds: 3)
        limits.displayRequestWait = 100_000_000
        let session = VideoSession(limits: limits, prepare: { mac, _ in mac.makesDisplays = false })
        session.connectWithVideo()
        XCTAssertTrue(session.backend.askForDisplay(Self.tall))
        session.wait { $0.watcher.modes.last?.notice == "The Mac did not change its display" }
        session.play.fake.change { $0.isSilent = { _ in true } }
        session.wait { $0.failure == .stopped }
        session.finish()
    }

    /// 29.5 and row 81: a session with a display of its own whose video ends
    /// asks for that display once more, in the one connection that follows,
    /// and stays there.
    func testADisplayOfItsOwnAndNoVideoMakeNoLoop() {
        let session = VideoSession(Self.habits { $0.sendsVideo = false }, limits: .impatient(\.firstMediaPacketWait),
                                   displaySize: Self.tall)
        session.connect { $0.failure != nil }
        assertTheWayBack(session, .portsClosed, "High Performance needs UDP ports 5900 and 5901; using Standard")
        XCTAssertEqual(session.macs.map { $0.seen.filter { $0.first == 29 }.count }, [1, 1])
        guard case .surface(width: 64, height: 96, _) = session.screen.shown else {
            return XCTFail("\(session.screen.shown)")
        }
        session.finish()
    }

    /// What the person had chosen is asked for again behind a reconnect.
    func testTheChosenDisplayIsAskedForAgain() {
        let session = VideoSession(limits: Self.limits(\.mediaSilenceWait, seconds: 3),
                                   prepare: { mac, _ in mac.displays = 2 })
        session.connectWithVideo()
        XCTAssertTrue(session.backend.chooseDisplay(8))
        // Video of that display is here: before, another wait would run.
        session.wait { $0.codes.filter { $0 == "media.picture" }.count == 2 }
        session.play.fake.change { $0.isSilent = { _ in true } }
        session.wait { $0.macs.count == 2 && $0.watcher.states.filter { $0 == .connected }.count == 2 }
        guard session.macs.count == 2 else { return session.finish() }
        session.wait { $0.watcher.displays.last?.1 == 8 }
        XCTAssertEqual(session.macs[1].seen.filter { $0.first == 13 }.last, [13, 0, 0, 0, 0, 0, 0, 8])
        session.finish()
    }

    // MARK: Closing at every moment

    /// The owner closes, or the Mac hangs up, wherever the session stands:
    /// nothing is told afterwards, and no socket stays open. A Mac that hangs
    /// up between an offer and its first picture is connected to once more
    /// (29.5), and at no other moment.
    func testClosingAtEveryMomentLeavesNothingBehind() {
        // The connections: more than one count where the client may not yet
        // have got as far as the test has seen, or have got further.
        let moments: [(String, ClosedRange<Int>, (VideoSession) -> Bool)] = [
            ("connected", 1...2, { $0.watcher.isConnected }),
            ("asking for a decoder", 1...2, { $0.shared.questions > 0 }),
            ("sockets open", 1...2, { !$0.shared.receivers.isEmpty }),
            ("offered", 1...2, { $0.macs.last.map { $0.media!.offers > 0 } ?? false }),
            ("first packet", 1...2, { $0.codes.contains("media.firstPacket") }),
            ("first picture", 1...2, { $0.screen.isShowingVideo }),
            ("told", 1...1, { $0.isVideoOn }),
        ]
        for (name, connections, moment) in moments {
            for macHangsUp in [false, true] {
                let session = VideoSession()
                session.connect(name, until: moment)
                if macHangsUp {
                    session.mac.hangUp()
                    session.watcher.wait {
                        session.watcher.end != nil || session.failure != nil && session.watcher.states.last == .connected
                    }
                    XCTAssertTrue(connections.contains(session.macs.count), "\(name): \(session.macs.count)")
                    XCTAssertEqual(session.macs.count == 2, session.watcher.end == nil, name)
                    XCTAssertEqual(session.macs.count == 2, session.failure != nil, name)
                }
                session.finish()
            }
        }
    }

}
