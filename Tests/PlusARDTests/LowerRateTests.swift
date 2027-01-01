import Foundation
import RemoteCore
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// Whole sessions on a network that loses too much (docs/protocol/ard.md 26.4
/// and 29.5): the public backend, which asks for the picture's lower limit by
/// itself, and what the fake Mac may make of it.
///
/// The fake Mac's video is thin, so a second is crowded sooner here, and none is
/// left out at the start. Everything else is as it ships.
@MainActor
final class LowerRateTests: XCTestCase {
    private typealias Further = MediaPlay.Further

    private static let usual: [UInt64] = [60_000_000, 20_000_000, 40_000_000, 6_000_000, 100_000_000, 75_000_000]
    private static let low: [UInt64] = [8_000_000, 8_000_000, 8_000_000, 6_000_000, 8_000_000, 8_000_000]

    private static func limits(_ change: (inout ARDLimits) -> Void = { _ in }) -> ARDLimits {
        var limits = ARDLimits.patient
        (limits.crowdedSecondPackets, limits.rateSecondsToSettle) = (20, 0)
        change(&limits)
        return limits
    }

    /// A Mac that reads the client's own proposals.
    private static func habits(_ further: Further) -> MediaPlay.Habits {
        var habits = MediaPlay.own
        habits.further = further
        return habits
    }

    private func session(_ further: Further, limits: ARDLimits = limits()) -> VideoSession {
        VideoSession(Self.habits(further), limits: limits, proposals: nil)
    }

    /// Of every other picture that is no key picture only the first strip comes:
    /// some 90 packets a second are lost, and video goes on.
    private func crowd(_ session: VideoSession, _ isCrowded: Bool = true) {
        session.play.fake.loses { datagram in
            guard isCrowded, case .strip(let picture, let place, _, _, let isKey) = datagram.label else { return false }
            return place > 0 && !isKey && picture % 2 == 0
        }
    }

    /// Until the client has asked for the lower limit; from then on nothing is
    /// lost any more.
    private func connectAndCrowd(_ session: VideoSession, file: StaticString = #filePath, line: UInt = #line) {
        session.connectWithVideo(file: file, line: line)
        crowd(session)
        session.wait("no other offer", file: file, line: line) { $0.play.offers == 2 }
        crowd(session, false)
    }

    private func notes(_ session: VideoSession) -> [String] {
        session.watcher.stats.notes.filter { $0.code == "media.rate" }.map(\.detail)
    }
    private static let asked = "asked for 8000000 bits a second"

    private func isLowered(_ session: VideoSession) -> Bool { session.watcher.stats.video.last?.isRateLowered == true }

    /// So many more seconds of figures, in each of which too much was lost.
    private func moreTrouble(_ session: VideoSession, file: StaticString = #filePath, line: UInt = #line) {
        let lost = session.watcher.stats.video.last?.packetsLost ?? 0
        let seconds = session.watcher.stats.video.count
        crowd(session)
        session.wait("no trouble", file: file, line: line) {
            $0.watcher.stats.video.count >= seconds + 4 && $0.watcher.stats.video.last!.packetsLost >= lost + 100
        }
        crowd(session, false)
    }

    /// The video goes on in the same connection, and the owner has heard of
    /// nothing but the first time it began.
    private func assertVideoGoesOn(_ session: VideoSession, file: StaticString = #filePath, line: UInt = #line) {
        session.watch(20, file: file, line: line)
        XCTAssertEqual(session.macs.count, 1, file: file, line: line)
        XCTAssertEqual(session.watcher.modes.map(\.name), ["Standard", "High Performance"], file: file, line: line)
        XCTAssertEqual(session.watcher.states, [.connecting, .connected], file: file, line: line)
        XCTAssertFalse(session.screen.recorded.contains(.videoEnd), file: file, line: line)
    }

    /// The identifier of each offer, behind its fixed part (20.3).
    private func identifiers(_ mac: FakeMac) -> [[UInt8]] {
        typealias Place = ARDNumbers.MediaExchange
        return mac.seen.filter { $0.first == ARDNumbers.Message.media }
            .map { Array($0[Place.offerHeadBytes..<(Place.offerHeadBytes + Place.identifierBytes)]) }
    }

    /// Those of the last offer.
    private func newestKeys(_ session: VideoSession) throws -> MediaMac.Keys {
        let offer = try XCTUnwrap(session.mac.seen.last { $0.first == ARDNumbers.Message.media })
        return try XCTUnwrap(MediaMac.Keys(offer: offer))
    }

    // MARK: What the Mac makes of it

    /// It takes it: one more offer, with keys and an identifier of its own (that
    /// no key comes twice, `finish` checks) and everything else as it was, and the
    /// video that follows has the screen. More trouble brings nothing more.
    func testAMacThatTakesIt() throws {
        let session = session(.takes)
        connectAndCrowd(session)
        session.wait("the figures do not say it") { self.isLowered($0) }
        session.wait("no picture of it") { $0.play.fake.mac.round == 1 && $0.screen.videoCount > 0 }
        assertVideoGoesOn(session)
        XCTAssertEqual(notes(session), [Self.asked, "taken"])
        XCTAssertEqual(session.codes.filter { $0 == "media.picture" }.count, 1, "no new display")
        XCTAssertEqual(session.mac.seen.filter { $0.first == 2 }.count, 2, "no other list of encodings")
        let proposals = session.play.proposals
        for part in [proposals.map(\.sound), proposals.map(\.picture)] {
            XCTAssertEqual(try part.map(MediaPlay.rates), [Self.usual, Self.low])
            XCTAssertEqual(Set(part.map(\.source)).count, 1)
            XCTAssertEqual(Set(part.map(\.call)).count, 1)
        }
        XCTAssertEqual(Set(identifiers(session.mac)).count, 2)
        moreTrouble(session)
        assertVideoGoesOn(session)
        XCTAssertEqual(session.play.offers, 2)
        XCTAssertTrue(isLowered(session))
        session.finish()
    }

    /// It refuses, or its answer lacks the picture: nothing ends, and nothing more
    /// is asked for.
    func testAMacThatWillNotHaveIt() throws {
        for further in [Further.refuses, .answersWithoutPicture] {
            let session = session(further)
            connectAndCrowd(session)
            session.wait("\(further)") { self.notes($0).count == 2 }
            assertVideoGoesOn(session)
            XCTAssertEqual(notes(session), [Self.asked, "refused"], "\(further)")
            moreTrouble(session)
            assertVideoGoesOn(session)
            XCTAssertEqual(session.play.offers, 2, "\(further)")
            XCTAssertFalse(isLowered(session), "\(further)")
            // The keys of that offer are gone: nothing under them is believed.
            let keys = try newestKeys(session)
            let refused = session.shared.receivers[0].counts.refused
            session.play.fake.change { $0.restart(film: MediaPlay.film, seed: 9, at: FakeMediaMac.now(), keys: keys) }
            session.wait("\(further)") { $0.shared.receivers[0].counts.refused > refused + 50 }
            session.finish()
        }
    }

    /// Not a word: the video goes on, whatever is lost of it. A refusal that comes
    /// after all that is one like any other, and so is an offer for another display.
    func testAMacThatPassesItOver() throws {
        for isRefused in [false, true] {
            let session = session(.ignores)
            connectAndCrowd(session)
            moreTrouble(session)
            assertVideoGoesOn(session)
            XCTAssertEqual(notes(session), [Self.asked])
            XCTAssertFalse(isLowered(session))
            if isRefused {
                session.mac.announce(MediaPlay.data(.refusal))
                session.wait { self.notes($0).count == 2 }
                XCTAssertEqual(notes(session), [Self.asked, "refused"])
                assertVideoGoesOn(session)
            }
            XCTAssertEqual(session.play.offers, 2)
            session.mac.sendLayoutAgain(points: (64, 96))
            session.wait("\(isRefused)") { $0.screen.shown == .video(width: 128, height: 192) }
            assertVideoGoesOn(session)
            XCTAssertEqual(try MediaPlay.rates(XCTUnwrap(session.play.proposals.last).picture),
                           isRefused ? Self.usual : Self.low)
            session.finish()
        }
    }

    /// It sends the old video on for four seconds and more, and then takes the
    /// offer.
    func testAMacThatTakesItLate() throws {
        let session = session(.ignores)
        connectAndCrowd(session)
        moreTrouble(session)
        XCTAssertEqual(notes(session), [Self.asked])
        let keys = try newestKeys(session)
        session.play.fake.change { $0.restart(film: MediaPlay.film, seed: 9, at: FakeMediaMac.now(), keys: keys) }
        session.wait { self.notes($0).count == 2 && self.isLowered($0) }
        XCTAssertEqual(notes(session), [Self.asked, "taken"])
        assertVideoGoesOn(session)
        XCTAssertEqual(session.play.offers, 2)
        session.finish()
    }

    /// It ends its video for it and says nothing: then things go as they go for
    /// any video that stops.
    func testAMacThatEndsItsVideoForIt() {
        let session = session(.ends, limits: Self.limits { $0.mediaSilenceWait = 3_000_000_000 })
        connectAndCrowd(session)
        session.wait { $0.macs.count == 2 && $0.watcher.states.last == .connected && $0.screen.isShowingSurface }
        XCTAssertEqual(session.failure, .stopped)
        XCTAssertEqual(session.play.offers, 0)
        XCTAssertEqual(notes(session), [Self.asked])
        session.finish()
    }

    // MARK: What else can happen meanwhile

    /// Its display changes while it owes the answer. The offer for that display
    /// wins; and the refusal that comes first is not to that one.
    func testAnotherDisplayMeanwhile() throws {
        let session = session(.refusesLate)
        connectAndCrowd(session)
        session.mac.sendLayoutAgain(points: (64, 96))
        session.wait { $0.screen.shown == .video(width: 128, height: 192) }
        // The ports and an answer at the start, and now the refusal and an answer.
        session.wait { $0.codes.filter { $0 == "media.announcement" }.count == 4 }
        assertVideoGoesOn(session)
        XCTAssertEqual(try session.play.proposals.map { try MediaPlay.rates($0.picture) }, [Self.usual, Self.low, Self.low])
        XCTAssertEqual(notes(session), [Self.asked])
        session.wait { self.isLowered($0) }
        moreTrouble(session)
        XCTAssertEqual(session.play.offers, 3)
        assertVideoGoesOn(session)
        session.finish()
    }

    /// Its display sleeps, and wakes with an offer of its own to be made; or
    /// everything goes on, and the offer is still out.
    func testADisplayThatSleepsMeanwhile() throws {
        for goesOn in [false, true] {
            let session = session(.ignores, limits: Self.limits { $0.displayWakeWait = 300_000_000 })
            connectAndCrowd(session)
            session.mac.sleep(true)
            session.wait { $0.codes.contains("notice.5") }
            session.mac.sleep(false, goesOn: goesOn)
            if goesOn {
                // Past the end of the wait for a word of the display.
                session.watch(60)
                XCTAssertEqual(notes(session), [Self.asked])
                session.mac.announce(MediaPlay.data(.refusal))
                session.wait { self.notes($0).count == 2 }
            }
            session.wait("\(goesOn)") { $0.play.offers == (goesOn ? 2 : 3) }
            assertVideoGoesOn(session)
            XCTAssertEqual(notes(session), goesOn ? [Self.asked, "refused"] : [Self.asked])
            XCTAssertEqual(try MediaPlay.rates(XCTUnwrap(session.play.proposals.last).picture), Self.low)
            session.finish()
        }
    }

    /// The person closes the session while the offer is out, and right behind
    /// it: `finish` looks for what is left.
    func testClosingMeanwhile() {
        for further in [Further.ignores, .takes] {
            let session = session(further)
            connectAndCrowd(session)
            session.finish()
        }
    }

    // MARK: The next connection

    /// Video that worked and stopped is offered again by the same backend, from
    /// the first offer on with the lower limit; and there is no lower one. A new
    /// backend begins at the usual one.
    func testTheNextConnectionBeginsWithTheLowerLimit() throws {
        let limits = Self.limits {
            $0.undecodedWait = 1_000_000_000
            $0.videoThatWorked = 100_000_000
            $0.mediaSilenceWait = 3_000_000_000
        }
        let session = session(.takes, limits: limits)
        connectAndCrowd(session)
        session.wait { self.isLowered($0) }
        session.watch()
        session.play.fake.change { $0.isSilent = { _ in true } }
        session.wait { $0.macs.count == 2 && $0.isVideoOn && $0.play.offers == 1 }
        session.watch()
        XCTAssertEqual(try session.play.proposals.map { try MediaPlay.rates($0.picture) }, [Self.low])
        XCTAssertEqual(try session.play.proposals.map { try MediaPlay.rates($0.sound) }, [Self.low])
        let seconds = session.watcher.stats.video.count
        session.wait { $0.watcher.stats.video.count > seconds + 1 }
        XCTAssertTrue(isLowered(session))
        moreTrouble(session)
        XCTAssertEqual(session.play.offers, 1)
        XCTAssertEqual(notes(session), [Self.asked, "taken"])
        session.finish()

        let other = self.session(.takes, limits: limits)
        other.connectWithVideo()
        XCTAssertEqual(try other.play.proposals.map { try MediaPlay.rates($0.picture) }, [Self.usual])
        other.finish()
    }

    /// Proposals from outside have no lower limit, and nothing is done.
    func testProposalsFromOutsideAreLeftAlone() {
        let session = VideoSession(limits: Self.limits())
        session.connectWithVideo()
        moreTrouble(session)
        assertVideoGoesOn(session)
        XCTAssertEqual(session.play.offers, 1)
        XCTAssertEqual(notes(session), [])
        session.finish()
    }
}
