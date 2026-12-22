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
    var probe: @Sendable (@escaping @Sendable (DecoderProbe.Answer) -> Void) -> Void = { DecoderProbe.shared.ask($0) }
    var makeDecoder: DecoderMaker = VideoToolboxSession.hardware
    /// Is told of each receiver, before its first offer leaves.
    var opened: @Sendable (MediaReceiver) -> Void = { _ in }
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
        /// Why there is no more video, once that is so.
        var videoFailure: RemoteSessionMode.VideoFailure?
        /// The display the owner chose last.
        var choice = Choice.none
        /// The size the owner asked for last, in pixels.
        var displaySize: RemotePixelSize?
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
/// Confined to the link's queue. The receiver and the probe report from
/// queues of their own, through `SessionContext.tell`; pictures go straight to
/// the frame sink's lane.
final class MediaDirector {
    enum Timer {
        /// Row 95.
        static let rectangle = 21
        /// Row 70: a new size that came too soon after the last.
        static let nextRound = 22
    }

    enum News: Sendable {
        case probed(DecoderProbe.Answer)
        case firstPacket
        /// The first picture of a round, on its way to the sink.
        case firstPicture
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
        /// No more video. Rectangles have been asked for, and none has come.
        case returning(RemoteSessionMode.VideoFailure)
        /// No video in this connection, or no more.
        case over
    }

    private let proposals: MediaProposals?
    private let tools: MediaTools
    private let limits: ARDLimits
    private let rfbLimits: RFBLimits
    private let memory: SessionMemory

    private(set) var stage = Stage.waiting
    /// The newest one the session has read.
    var layout: DisplayLayout?
    private var hasPicture = false
    /// The Mac's: those it names, else the usual ones (20.1).
    private var ports = ARDNumbers.MediaExchange.ports
    private var receiver: MediaReceiver?
    /// The size of the video that the last offer was for.
    private var size = RemotePixelSize(width: 0, height: 0)
    private var offers = 0
    private var answers = 0
    /// The Mac has said something to an offer, readable or not, or one of its
    /// packets has passed its check: from here on it may have stopped its
    /// rectangles.
    private var isAccepted = false
    /// An offer for another size is out, and no picture has come.
    private var isChanging = false
    /// A layout came meanwhile.
    private var hasLayoutWaiting = false
    /// The receiver was told that the display changes, and since then neither
    /// that it stays nor of a new offer.
    private var isNewDisplayExpected = false
    /// When offers for a display that changed were made, for row 70.
    private var rounds: [UInt64] = []

    init(proposals: MediaProposals?, tools: MediaTools, memory: SessionMemory, limits: ARDLimits,
         rfbLimits: RFBLimits) {
        self.proposals = proposals
        self.tools = tools
        self.memory = memory
        self.limits = limits
        self.rfbLimits = rfbLimits
    }

    /// Video has the screen, so rectangles say nothing about the session.
    var isShowing: Bool { stage == .showing }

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
        // The layout can have become one without a size meanwhile.
        guard let size = videoSize else {
            stage = .waiting
            return []
        }
        guard let path = context.path, let screen = context.video else {
            return giveUp(.unavailable, "nowhere to send", context)
        }
        let tell = context.tell
        do {
            let receiver = try MediaReceiver(path: path, ports: ports, wantedPorts: tools.wantedPorts, limits: limits,
                                             make: tools.makeDecoder) { event in
                switch event {
                case .firstPacket:
                    tell(News.firstPacket)
                case .picture(let picture, let isFirst):
                    // Before the news, so that the end of video, which
                    // follows from later news, finds it shown.
                    screen.show(picture)
                    if isFirst { tell(News.firstPicture) }
                case .failed(let failure):
                    tell(News.failed(failure))
                }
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

    /// A media offer with keys of its own. The bytes that leave are wiped
    /// by the link, and the keys by the receiver.
    private func offer(_ size: RemotePixelSize, _ context: SessionContext) -> [SessionEffect] {
        guard let receiver, let proposals, context.video?.canShow() == true,
              let offer = MediaOffer(soundProposal: proposals.sound, pictureProposal: proposals.picture,
                                     limits: limits) else {
            return giveUp(.unavailable, "no offer could be made", context)
        }
        // First the bytes: the receiver wipes the keys they are made of.
        let message = SecretBytes(offer.message())
        let names = proposals.names.map { names in PerChannel { $0 == .picture ? names.picture : names.sound } }
        receiver.begin(MediaReceiver.Round(keys: offer.keys, size: size, names: names))
        offers += 1
        self.size = size
        isNewDisplayExpected = false
        return [Self.note("media.offer", "\(offer), for \(size.width)x\(size.height)"), .sendSecret(message)]
    }

    // MARK: What the Mac says

    /// Encoding 1010: the Mac's ports, or its answer.
    func announced(_ said: MediaAnnouncement) -> [SessionEffect] {
        let isAnswer: Bool
        switch said {
        case .ports(let sound, let picture):
            // Never from below row 55, which leaves them out.
            if let sound { ports.sound = sound }
            if let picture { ports.picture = picture }
            return []
        case .answer(let answer):
            // Without a picture it is no answer to what was asked.
            isAnswer = answer.picture != nil
        case .unreadable:
            // Rows 51 to 53: nothing is taken from it.
            isAnswer = false
        }
        guard offers > 0 else { return [] }
        answers += 1
        // Row 54.
        guard answers <= offers + limits.mediaAnswersBeyond else { return [] }
        if let receiver {
            isAccepted = true
            if isAnswer { receiver.answered() }
        } else if stage == .over, let reason = memory.now.videoFailure {
            // Too late: the Mac sends video to ports that are closed, and
            // most likely nothing else.
            return [Self.note("media.late", "an answer after video was given up")] + awaitRectangles(reason)
        }
        return []
    }

    /// The session has read a layout, after its first arm.
    func layoutCame(_ context: SessionContext) -> [SessionEffect] {
        switch stage {
        case .waiting:
            return consider(context)
        case .offered, .showing:
            // While an offer is without its picture a layout only waits,
            // but for one that we asked for: with the display the Mac has
            // ended what that offer was for.
            guard isWithoutPicture, !isNewDisplayExpected else { return follow(context) }
            hasLayoutWaiting = true
            return []
        case .probing, .returning, .over:
            return []
        }
    }

    /// The last offer has brought no picture yet.
    private var isWithoutPicture: Bool { stage == .offered || isChanging }

    /// Video in the size of the newest layout (27).
    private func follow(_ context: SessionContext) -> [SessionEffect] {
        hasLayoutWaiting = false
        guard let wanted = videoSize else {
            displayStays()
            return []
        }
        guard wanted != size || isWithoutPicture && isNewDisplayExpected else {
            displayStays()
            return [.cancelTimer(Timer.nextRound)]
        }
        // From here to the picture of the new size nothing has to come.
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
        guard let receiver, !isNewDisplayExpected else { return }
        isNewDisplayExpected = true
        receiver.expectNewDisplay()
    }

    /// It has sent no layout in time, or one that changes nothing for the
    /// video.
    func displayStays() {
        guard isNewDisplayExpected else { return }
        isNewDisplayExpected = false
        receiver?.keepDisplay()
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
            isAccepted = true
            return [Self.note("media.firstPacket", "a packet passed its check")]
        case .firstPicture:
            guard receiver != nil else { return [] }
            var effects = [Self.note("media.picture", "\(size.width)x\(size.height)")]
            if stage == .offered {
                stage = .showing
                effects.append(.post(.mode(RemoteSessionMode(name: Self.modeName, isEncrypted: true, notice: nil))))
            }
            isChanging = false
            return hasLayoutWaiting ? effects + follow(context) : effects
        case .failed(let failure):
            guard receiver != nil else { return [] }
            return giveUp(Self.reason(for: failure, wasShowing: isShowing), "\(failure)", context)
        }
    }

    /// Row 70's second is over.
    func nextRoundIsDue(_ context: SessionContext) -> [SessionEffect] {
        stage == .offered || stage == .showing ? follow(context) : []
    }

    /// No more video in this connection. A Mac that has accepted an offer may
    /// have stopped its rectangles, so the session asks for them, whether
    /// video had the screen or not.
    private func giveUp(_ reason: RemoteSessionMode.VideoFailure, _ detail: String,
                        _ context: SessionContext) -> [SessionEffect] {
        memory.change { $0.videoFailure = reason }
        stage = .over
        ended()
        context.video?.end()
        let mode = RemoteSessionMode(name: "Standard", isEncrypted: true, notice: reason.notice, videoFailure: reason)
        let effects: [SessionEffect] = [Self.note("media.over", "\(reason.rawValue): \(detail)"), .post(.mode(mode)),
                                        .cancelTimer(Timer.nextRound)]
        return isAccepted ? effects + awaitRectangles(reason) : effects
    }

    /// Row 95. The session sends the request when it sees the stage.
    private func awaitRectangles(_ reason: RemoteSessionMode.VideoFailure) -> [SessionEffect] {
        stage = .returning(reason)
        return [.timer(Timer.rectangle, afterNanoseconds: limits.rectangleAfterVideoWait)]
    }

    /// The session has to ask for rectangles.
    var isReturning: Bool {
        if case .returning = stage { true } else { false }
    }

    /// A rectangle with pixels has begun.
    func rectangleBegan() -> [SessionEffect] {
        guard case .returning = stage else { return [] }
        stage = .over
        return [.cancelTimer(Timer.rectangle), Self.note("media.rectangles", "they came back")]
    }

    /// Row 95: the way back is a connection without video.
    func noRectangleCame() -> [SessionEffect] {
        guard case .returning(let reason) = stage else { return [] }
        return [.fail(ARDFailure(.videoEnded(reason), .hostProved).rfb)]
    }

    /// The link closes, or video is given up: the sockets and the keys go.
    func ended() {
        receiver?.end()
        receiver = nil
    }

    // MARK: Words

    static let modeName = "High Performance"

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
