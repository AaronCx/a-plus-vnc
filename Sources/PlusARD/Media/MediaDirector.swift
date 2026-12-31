import Foundation
import PlusRFB
import RemoteCore
import Synchronization

/// What video is made with beside the proposals. A test, or a run against a
/// real Mac, brings its own; an app cannot see any of it.
struct MediaTools: Sendable {
    /// Whether a connection to this device itself counts as direct.
    var loopbackCounts = false
    /// Our ports. The Mac sends to these and to no others (docs/protocol/
    /// ard.md 21.2).
    var wantedPorts = ARDNumbers.MediaExchange.ports
    /// The Mac's, from which it sends and on which it listens. One that a
    /// test plays has others, because these belong to somebody else here.
    var macPorts: @Sendable () -> PerChannel<UInt16> = { ARDNumbers.MediaExchange.ports }
    var probe: @Sendable (@escaping @Sendable (DecoderProbe.Answer) -> Void) -> Void = { DecoderProbe.shared.ask($0) }
    var makeDecoder: DecoderMaker = VideoToolboxSession.hardware
    var makeSound: SoundDecoderMaker = SoundConverter.make
    /// Is told of each receiver, before its first offer leaves.
    var opened: @Sendable (MediaReceiver) -> Void = { _ in }
    /// For how long the video has run, in nanoseconds (29.5, row 99).
    var running: @Sendable (MediaReceiver) -> UInt64 = { $0.counts.running }
    /// Makes the proposals of a connection when none are handed in.
    var propose: @Sendable () -> MediaProposals? = { .own() }
}

/// What a Standard session leaves for the next one of the same backend, so
/// that a connection made anew looks like the one before it (29.5).
final class SessionMemory: Sendable {
    enum Choice: Sendable, Equatable {
        case none
        case all
        case one(UInt32)
    }

    struct Content: Sendable {
        /// Why there is no video, once that is so and until it is on the
        /// screen again.
        var videoFailure: RemoteSessionMode.VideoFailure?
        /// Whether a session may still offer it.
        var offersVideo = true
        /// A connection has had a picture since the last one was given up.
        var hasPicture = false
        /// The display the owner chose last.
        var choice = Choice.none
        /// The size the owner asked for last, in pixels.
        var displaySize: RemotePixelSize?
        /// The lower limit of the picture has been asked for, because the network
        /// lost too much, and the Mac has not refused it: every offer has it from
        /// then on (26.4).
        var isRateLow = false
    }

    private let content: Mutex<Content>

    init(displaySize: RemotePixelSize? = nil) { content = Mutex(Content(displaySize: displaySize)) }

    var now: Content { content.withLock { $0 } }
    func change(_ body: (inout Content) -> Void) { content.withLock { body(&$0) } }
}

/// Takes a Standard session over to video and back (docs/protocol/ard.md
/// 29.5, with 20, 27 and 29.4): it asks whether video can be had, makes the
/// offers, and owns the receiver. The session tells it what happens and does
/// what it answers; whatever concerns rectangles stays with the session.
///
/// The way back depends on one thing, whether an offer has left. Before that
/// the session simply stays Standard. After it a Mac sends no rectangles any
/// more in this connection, so every end of video ends the session, for a new
/// one without video.
///
/// Confined to the link's queue. The receiver and the probe report from
/// queues of their own, through `SessionContext.tell`; pictures go straight to
/// the frame sink's lane.
final class MediaDirector {
    enum Timer {
        /// Row 70: another display that came too soon after the last.
        static let nextRound = 21
        /// Row 106: the display is awake, and nothing has followed.
        static let waking = 22
    }

    enum News: Sendable {
        case probed(DecoderProbe.Answer)
        case firstPacket
        /// The first picture of a round, on its way to the sink.
        case firstPicture
        /// The Mac has taken the offer for the lower limit.
        case rateLowered
        /// The decoder does not go on behind a loss.
        case waitsBehindLoss(StripDecoder.Trouble)
        case stats(RemoteVideoStats)
        case soundFailed(SoundTrack.Failure)
        case failed(MediaReceiver.Failure)
    }

    enum Stage: Equatable {
        /// For the first picture of Standard, and a layout.
        case waiting
        case probing
        /// The first offer is out, and no picture has come.
        case offered
        /// Video is on the screen.
        case showing
        /// No video in this connection, or no more.
        case over
    }

    /// What the Mac has said of its display last (10.5).
    private enum Rest {
        case none
        /// No picture comes, and none is owed.
        case asleep
        /// It is awake. Now the Mac ends its media and says that it waits for
        /// another offer, or it does neither (27).
        case waking
    }

    /// The two of this connection, and the same with the picture's lower limit:
    /// nil for those from outside, which cannot be limited.
    private let usual: MediaProposals?
    private let lower: MediaProposals?
    /// Every offer has these.
    private var proposals: MediaProposals? { isRateLow ? lower : usual }
    private let tools: MediaTools
    private let limits: ARDLimits
    private let rfbLimits: RFBLimits
    private let memory: SessionMemory
    private let sound: SoundOutlet

    private(set) var stage = Stage.waiting
    /// The newest one the session has read.
    var layout: DisplayLayout?
    private var hasPicture = false
    private var receiver: MediaReceiver?
    /// What the last offer was for: the size of the video, and the display it
    /// shows, nil for all of them.
    private var size = RemotePixelSize(width: 0, height: 0)
    private var display: UInt32?
    private var offers = 0
    private var answers = 0
    /// An offer for another display is out, and no picture has come.
    private var isChanging = false
    /// A layout came meanwhile.
    private var hasLayoutWaiting = false
    /// The Mac was asked for another display, or another size, and has not
    /// answered: the receiver knows, if there is one, and the first offer
    /// waits.
    private var isNewDisplayExpected = false
    /// When offers for a display that changed were made, for row 70.
    private var rounds: [UInt64] = []
    private var rest = Rest.none
    /// The display has woken since the last offer, so an announcement of the
    /// ports says that the Mac waits for one. At any other time it says nothing,
    /// or a Mac that repeats it would get offer after offer.
    private var mayWaitForOffer = false
    /// It does.
    private var waitsForOffer = false
    /// It could not be decoded.
    private var isSoundOver = false
    private var rate: PictureRate
    /// Every offer has the picture's lower limit.
    private var isRateLow: Bool
    /// The one that was made for it is out, and nothing has decided it.
    private var isRateOffered = false
    /// Its number among the offers, as long as the Mac has not answered it: the
    /// next answer is to that one, whatever else has been offered since.
    private var rateAnswerDue: Int?
    /// Its picture has come, so the limit is in force.
    private var isRateTaken = false

    init(proposals: MediaProposals?, tools: MediaTools, memory: SessionMemory, sound: SoundOutlet = SoundOutlet(),
         limits: ARDLimits, rfbLimits: RFBLimits) {
        self.tools = tools
        self.memory = memory
        self.sound = sound
        self.limits = limits
        self.rfbLimits = rfbLimits
        usual = proposals
        lower = proposals?.limited(to: limits.lowPictureBits)
        isRateLow = memory.now.isRateLow && lower != nil
        rate = PictureRate(limits: limits, isLow: isRateLow)
    }

    /// Video has the screen.
    var isShowing: Bool { stage == .showing }
    /// The Mac's sound reaches the app's buffer, if there is one (28.5).
    var hasSound: Bool { isShowing && !isSoundOver }
    /// An offer has left, and with it the list that stops the rectangles: they
    /// say nothing about the session any more.
    var hasOffered: Bool { offers > 0 }

    private static func note(_ code: String, _ detail: String) -> SessionEffect {
        .note(RemoteDiagnostic(code: code, detail: detail))
    }

    // MARK: Before the first offer

    /// The screen shows an update that had pixels.
    func pictureShown(_ context: SessionContext) -> [SessionEffect] {
        hasPicture = true
        return consider(context)
    }

    /// The questions of 29.5, up to the probe, whose answer takes a while.
    private func consider(_ context: SessionContext) -> [SessionEffect] {
        guard stage == .waiting, hasPicture else { return [] }
        guard proposals != nil else { return giveUp(.unavailable, "no proposals", context) }
        guard context.video?.canShow() == true else {
            stage = .over
            return [Self.note("media.none", "the frame sink shows no video")]
        }
        guard context.path?.isDirect(loopbackCounts: tools.loopbackCounts) == true else {
            return giveUp(.needsDirectConnection, "the path is not direct", context)
        }
        guard videoSize != nil else { return [] }
        stage = .probing
        let tell = context.tell
        tools.probe { tell(News.probed($0)) }
        return []
    }

    /// The size of the video for the newest layout (24.3), if there is one
    /// that row 67 allows.
    private var videoSize: RemotePixelSize? {
        guard let layout, let size = Self.videoSize(of: layout),
              (try? rfbLimits.checkFramebuffer(width: size.width, height: size.height)) != nil else { return nil }
        return size
    }

    /// The logical size times the display's own scale, whatever the host
    /// scale; nil when that is no size.
    static func videoSize(of layout: DisplayLayout) -> RemotePixelSize? {
        guard let scale = layout.shown?.scale, scale.isFinite, scale > 0, scale <= 16 else { return nil }
        let (width, height) = (Double(layout.logicalSize.width) * scale, Double(layout.logicalSize.height) * scale)
        guard width >= 1, height >= 1 else { return nil }
        return RemotePixelSize(width: Int(width.rounded()), height: Int(height.rounded()))
    }

    /// Both sockets, and then the offer (21.2, item 2).
    private func open(_ context: SessionContext) -> [SessionEffect] {
        // The layout can have become one without a size meanwhile. And with a
        // display that goes the Mac would end the video of it (27).
        guard let size = videoSize, !isNewDisplayExpected else {
            stage = .waiting
            return []
        }
        guard let path = context.path, let screen = context.video else {
            return giveUp(.unavailable, "nowhere to send", context)
        }
        let tell = context.tell
        do {
            let receiver = try MediaReceiver(path: path, ports: tools.macPorts(), wantedPorts: tools.wantedPorts,
                                             limits: limits, make: tools.makeDecoder, outlet: sound,
                                             makeSound: tools.makeSound) { event in
                Self.pass(event, to: screen, tell)
            }
            self.receiver = receiver
            stage = .offered
            tools.opened(receiver)
            let found = receiver.hasWantedPorts ? "with the ports the Mac sends to" : "a port the Mac sends to is taken"
            return [Self.note("media.open", found)] + offer(size, context)
        } catch {
            return giveUp(.unavailable, "no socket, step \(error.step), error \(error.code)", context)
        }
    }

    /// What the receiver says, on its queue.
    static func pass(_ event: MediaReceiver.Event, to screen: VideoScreen, _ tell: @Sendable (any Sendable) -> Void) {
        switch event {
        case .firstPacket:
            tell(News.firstPacket)
        case .picture(let picture, let isFirst):
            // Before the news, so that the owner who hears of video finds it
            // on its way to the screen.
            screen.show(picture)
            if isFirst { tell(News.firstPicture) }
        case .rateLowered:
            tell(News.rateLowered)
        case .waitsBehindLoss(let trouble):
            tell(News.waitsBehindLoss(trouble))
        case .stats(let stats):
            tell(News.stats(stats))
        case .soundFailed(let failure):
            tell(News.soundFailed(failure))
        case .failed(let failure):
            tell(News.failed(failure))
        }
    }

    /// A media offer with keys of its own, the first one right behind the
    /// list that has 1010 (20.1). The bytes that leave are wiped by the link,
    /// and the keys by the receiver.
    private func offer(_ size: RemotePixelSize, _ context: SessionContext) -> [SessionEffect] {
        guard let receiver, let proposals, context.video?.canShow() == true,
              let offer = MediaOffer(soundProposal: proposals.sound, pictureProposal: proposals.picture,
                                     limits: limits) else {
            return giveUp(.unavailable, "no offer could be made", context)
        }
        // First the bytes: the receiver wipes the keys they are made of.
        let message = SecretBytes(offer.message())
        let names = proposals.names.map { names in PerChannel { $0 == .picture ? names.picture : names.sound } }
        receiver.begin(MediaReceiver.Round(keys: offer.keys, size: size, names: names, isLow: isRateLow))
        // The Mac's video follows its newest offer, and this one has the lower
        // limit as well.
        isRateOffered = false
        let list: [SessionEffect] = hasOffered ? [] : [.listEncodings(ARDNumbers.videoEncodings)]
        offers += 1
        self.size = size
        display = shownDisplay
        isNewDisplayExpected = false
        (rest, mayWaitForOffer, waitsForOffer) = (.none, false, false)
        return [Self.note("media.offer", "\(offer), for \(size.width)x\(size.height)")] + list + [.sendSecret(message)]
    }

    // MARK: The picture's lower limit (26.4)

    /// A second of the video is over. Those that say nothing about the network:
    /// there is no video on the screen, the display changes or is about to, as it
    /// is while it sleeps, or the Mac has not answered every offer.
    private func secondPassed(_ stats: RemoteVideoStats, _ context: SessionContext) -> [SessionEffect] {
        let isCalm = stage == .showing && !isChanging && !isNewDisplayExpected && answers >= offers
        return rate.second(packetsLost: stats.packetsLost, isShown: isCalm) ? offerLowerRate(context) : []
    }

    /// One more offer for the video that runs, with new keys and the lower
    /// limit. Until its picture comes everything stays as it is: this is no
    /// other display, and nothing waits for it. With proposals that cannot be
    /// limited nothing is done.
    private func offerLowerRate(_ context: SessionContext) -> [SessionEffect] {
        guard let receiver, let lower,
              let offer = MediaOffer(soundProposal: lower.sound, pictureProposal: lower.picture, limits: limits) else {
            return []
        }
        let message = SecretBytes(offer.message())
        receiver.begin(MediaReceiver.Round(keys: offer.keys, size: size, isLow: true, isForRate: true))
        limitOffers(true)
        offers += 1
        (isRateOffered, rateAnswerDue) = (true, offers)
        return [Self.note("media.rate", "asked for \(limits.lowPictureBits) bits a second"),
                Self.note("media.offer", "\(offer), for \(size.width)x\(size.height)"), .sendSecret(message)]
    }

    /// Whether the next offers have the lower limit, in this connection and in
    /// those the same backend makes after it.
    private func limitOffers(_ isLow: Bool) {
        isRateLow = isLow
        memory.change { $0.isRateLow = isLow }
    }

    /// The Mac's answer to that offer, which had this number. Whatever it is, the
    /// session goes on.
    private func rateAnswered(_ said: MediaAnnouncement, _ number: Int) -> [SessionEffect] {
        rateAnswerDue = nil
        if case .answer(let answer) = said, answer.picture != nil {
            receiver?.answered()
            return []
        }
        // What it will not have here it might not have for another display either,
        // and there a refusal ends video. The limit was never in force, so this
        // raises none. If another offer has gone out with it since, that one
        // decides.
        if number == offers, !isRateTaken { limitOffers(false) }
        guard isRateOffered else { return [] }
        isRateOffered = false
        receiver?.rateRefused()
        return [Self.note("media.rate", "refused")]
    }

    /// The display that the newest layout shows, nil for all of them. The only
    /// one there is counts as the one, named or not (27).
    private var shownDisplay: UInt32? {
        layout.flatMap { $0.current ?? ($0.displays.count == 1 ? $0.displays[0].id : nil) }
    }

    // MARK: What the Mac says

    /// Encoding 1010: the Mac's answer to an offer. The session has noted it.
    func announced(_ said: MediaAnnouncement, _ context: SessionContext) -> [SessionEffect] {
        // The ports are too late for the sockets, which are open (20.1). Behind
        // a display that has woken they are the Mac's word that it waits (27).
        if case .ports = said {
            guard mayWaitForOffer, stage == .offered || stage == .showing else { return [] }
            waitsForOffer = true
            // What it had to end on waking is over.
            if rest == .waking { rest = .none }
            return follow(context)
        }
        guard let receiver else { return [] }
        answers += 1
        // Row 54.
        guard answers <= offers + limits.mediaAnswersBeyond else { return [] }
        // A Mac answers one offer after the other. If the first answer behind the
        // one for the lower limit is a refusal, it refuses that one, and not
        // another display that was offered for meanwhile.
        if let rateAnswerDue {
            switch said {
            case .answer, .refusal: return rateAnswered(said, rateAnswerDue)
            case .ports, .unreadable: break
            }
        }
        switch said {
        case .answer(let answer) where answer.picture != nil:
            receiver.answered()
        case .refusal where isWithoutPicture:
            return giveUp(.notOffered, "refused", context)
        case .ports, .answer, .refusal, .unreadable:
            // Rows 51 to 53: nothing is taken from it. Without a picture an
            // answer is none to what was asked, and what has its picture
            // cannot be refused any more.
            break
        }
        return []
    }

    /// The session has read a layout, after its first arm.
    func layoutCame(_ context: SessionContext) -> [SessionEffect] {
        switch stage {
        case .waiting, .probing:
            // To a display that sleeps nothing is offered.
            guard rest != .asleep else { return [] }
            isNewDisplayExpected = false
            return consider(context)
        case .offered, .showing:
            // While an offer is without its picture a layout only waits,
            // but for one that we asked for: with the display the Mac has
            // ended what that offer was for.
            guard isWithoutPicture, !isNewDisplayExpected else { return follow(context) }
            hasLayoutWaiting = true
            return []
        case .over:
            return []
        }
    }

    /// The last offer has brought no picture yet.
    private var isWithoutPicture: Bool { stage == .offered || isChanging }

    /// Video of the display in the newest layout (27).
    private func follow(_ context: SessionContext) -> [SessionEffect] {
        // Not before it is awake, and has said that it waits for an offer: one
        // that goes out sooner ends with the media that the Mac still has to
        // end. This comes again then, or with the end of row 106.
        guard rest == .none else { return [] }
        hasLayoutWaiting = false
        guard let wanted = videoSize else { return displayStays(context) }
        // The same size says nothing: with its display the Mac ends its video.
        guard wanted != size || shownDisplay != display || waitsForOffer
            || isWithoutPicture && isNewDisplayExpected else {
            return displayStays(context) + [.cancelTimer(Timer.nextRound)]
        }
        // From here to the picture of the new display nothing has to come.
        displayWillChange()
        // Row 70.
        let now = context.now
        rounds.removeAll { now >= $0 &+ 60_000_000_000 }
        guard rounds.count < limits.mediaRoundsPerMinute else {
            return giveUp(.stopped, "\(rounds.count) other displays in a minute", context)
        }
        if let last = rounds.last, now < last &+ limits.mediaRoundSpacing {
            return [.timer(Timer.nextRound, afterNanoseconds: last &+ limits.mediaRoundSpacing &- now)]
        }
        rounds.append(now)
        isChanging = true
        return offer(wanted, context)
    }

    /// The Mac is about to be asked for another display, or another size.
    func displayWillChange() {
        guard !isNewDisplayExpected else { return }
        isNewDisplayExpected = true
        receiver?.expectNewDisplay()
    }

    /// It has sent no layout in time, or one that changes nothing for the
    /// video. While the display sleeps or wakes that says nothing.
    func displayStays(_ context: SessionContext) -> [SessionEffect] {
        guard isNewDisplayExpected, rest == .none else { return [] }
        isNewDisplayExpected = false
        receiver?.keepDisplay()
        return consider(context)
    }

    /// The Mac's display goes to sleep. Until it is awake no picture comes, and
    /// no request for one is answered.
    func displaySleeps() {
        guard stage != .over else { return }
        rest = .asleep
        displayWillChange()
    }

    /// It is awake. The Mac ends its media now, sends a layout, and says that it
    /// waits for an offer; or it goes on as before.
    func displayWakes(_ context: SessionContext) -> [SessionEffect] {
        guard stage != .over, rest != .waking else { return [] }
        rest = .waking
        mayWaitForOffer = hasOffered
        displayWillChange()
        return [.timer(Timer.waking, afterNanoseconds: limits.displayWakeWait)]
    }

    /// Row 106: neither has followed in time. `isAnswerDue`: the Mac owes the
    /// session a display, and the end of that wait is this one's too.
    func wakingIsOver(isAnswerDue: Bool, _ context: SessionContext) -> [SessionEffect] {
        guard rest == .waking else { return [] }
        rest = .none
        guard !isAnswerDue else { return [] }
        return stage == .offered || stage == .showing ? follow(context) : displayStays(context)
    }

    // MARK: The main connection

    /// Something has come on it. During video that says whether the network is
    /// there (29.4).
    func macSpoke() { receiver?.macSpoke() }

    /// It has ended by itself. Before any picture of video the offer may be
    /// why, whoever ended it. After one a Mac that closes means the session,
    /// unless the network is gone, or the video has just been away: a Mac gives
    /// up a client that did not run for a while (29.5).
    func streamEnded(_ end: RemoteByteStreamEnd, _ context: SessionContext) -> [SessionEffect] {
        let isNetwork = if case .failed = end { true } else { false }
        switch stage {
        case .offered:
            let isSilent = answers == 0 && receiver?.counts.packets == 0
            return giveUp(isSilent && !isNetwork ? .notOffered : .stopped, "the connection ended", context)
        case .showing where isNetwork || receiver?.hasJustBeenAway == true:
            return giveUp(.stopped, isNetwork ? "the network is gone" : "the connection ended in a pause", context)
        case .waiting, .probing, .showing, .over:
            return []
        }
    }

    // MARK: What comes back

    func heard(_ news: News, _ context: SessionContext) -> [SessionEffect] {
        switch news {
        case .probed(let answer):
            guard stage == .probing else { return [] }
            switch answer {
            case .yes: return open(context)
            case .no(let status): return giveUp(.cannotDecode, "the probe says no, error \(status)", context)
            case .notNow(let status): return giveUp(.unavailable, "the probe says not now, error \(status)", context)
            }
        case .firstPacket:
            guard receiver != nil else { return [] }
            return [Self.note("media.firstPacket", "a packet passed its check")]
        case .firstPicture:
            guard receiver != nil else { return [] }
            var effects = [Self.note("media.picture", "\(size.width)x\(size.height)")]
            if stage == .offered {
                stage = .showing
                memory.change { $0.videoFailure = nil }
                effects.append(.post(.mode(RemoteSessionMode(name: Self.modeName, isEncrypted: true, notice: nil))))
            }
            isChanging = false
            rate.videoBegan()
            return hasLayoutWaiting ? effects + follow(context) : effects
        case .rateLowered:
            guard receiver != nil else { return [] }
            (isRateOffered, isRateTaken) = (false, true)
            // It may have come behind a refusal.
            limitOffers(true)
            return [Self.note("media.rate", "taken")]
        case .waitsBehindLoss(let trouble):
            guard receiver != nil else { return [] }
            return [Self.note("media.loss", "a strip behind it was refused, \(trouble): from now on all of them wait")]
        case .stats(let stats):
            return receiver == nil ? [] : [.videoStats(stats)] + secondPassed(stats, context)
        case .soundFailed(let failure):
            guard receiver != nil else { return [] }
            isSoundOver = true
            return [Self.note("media.sound", "\(failure)"),
                    .post(.mode(RemoteSessionMode(name: Self.modeName, isEncrypted: true, notice: Self.noSound)))]
        case .failed(let failure):
            guard receiver != nil else { return [] }
            return giveUp(Self.reason(for: failure, wasShowing: isShowing), "\(failure)", context)
        }
    }

    /// Row 70's second is over.
    func nextRoundIsDue(_ context: SessionContext) -> [SessionEffect] {
        stage == .offered || stage == .showing ? follow(context) : []
    }

    /// No more video in this connection. After an offer that is the end of the
    /// session (29.5): the attempt policy makes the next one, and tells the
    /// owner. The frame sink hears nothing, so that the last picture stays.
    private func giveUp(_ reason: RemoteSessionMode.VideoFailure, _ detail: String,
                        _ context: SessionContext) -> [SessionEffect] {
        // Row 99.
        let hasWorked = reason == .stopped && isShowing
            && receiver.map(tools.running) ?? 0 >= limits.videoThatWorked
        memory.change { ($0.videoFailure, $0.offersVideo) = (reason, hasWorked) }
        stage = .over
        ended()
        let note = Self.note("media.over", "\(reason.rawValue): \(detail)")
        guard !hasOffered else { return [note, .fail(ARDFailure(.videoEnded(reason), .hostProved).rfb)] }
        return [note, .post(.mode(RemoteSessionMode(name: "Standard", isEncrypted: true, notice: reason.notice,
                                                    videoFailure: reason)))]
    }

    /// The link closes, or video is given up: the sockets and the keys go.
    func ended() {
        receiver?.end()
        receiver = nil
    }

    // MARK: Words

    static let modeName = "High Performance"
    static let noSound = "The Mac's sound cannot be played"

    /// The row of 29.4's table that a failure of the receiver's belongs to
    /// (29.5).
    static func reason(for failure: MediaReceiver.Failure, wasShowing: Bool) -> RemoteSessionMode.VideoFailure {
        switch failure {
        case .noAnswer: .notOffered
        case .nothingCame: .portsClosed
        case .noneValid: .protocolChanged
        case .noPicture, .unreadable, .newSizeNotShown, .wrongSize: .unreadable
        case .stopped: .stopped
        case .cannotDecode: .cannotDecode
        case .decoderUnavailable, .noCipher: .unavailable
        case .flowEnded: wasShowing ? .stopped : .portsClosed
        }
    }
}

extension RemoteSessionMode.VideoFailure {
    /// The sentence of 29.4's table.
    var notice: String {
        switch self {
        case .needsDirectConnection: "High Performance needs a direct connection; using Standard"
        case .cannotDecode: "This device cannot decode High Performance video; using Standard"
        case .unavailable: "High Performance is not available at the moment; using Standard"
        case .notOffered: "This Mac did not offer High Performance; using Standard"
        case .portsClosed: "High Performance needs UDP ports 5900 and 5901; using Standard"
        case .protocolChanged: "High Performance did not start (protocol change); using Standard"
        case .unreadable: "High Performance video could not be read; using Standard"
        case .stopped: "High Performance stopped; using Standard"
        }
    }
}
