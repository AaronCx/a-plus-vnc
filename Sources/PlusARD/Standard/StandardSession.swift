import Foundation
import PlusRFB
import RemoteCore

/// Standard mode's session (docs/protocol/ard.md 3.4, 11, 17; design 4.1 to
/// 4.4 and 2.6): Apple's start, the answer to the host scale, the display
/// choice of the main display, and arming, with the brake that holds and
/// the watchdog.
///
/// The start, step by step (design 4.1):
///
/// 1. In records: the choice of all displays, our pixel format, the list of
///    step 8 once more. The flow controller leaves requests to this driver
///    from here on: a request in the old size would be void (17.3).
/// 2. At the first layout, or after row 88's second without one: the main
///    display alone when the layout names several, and its answer (row 80);
///    then the host scale 1/scale when the display shown has a scale above
///    1 and the quality is not Sharp.
/// 3. Its answer: a new size in pixels, or a layout that names the scale
///    asked for; or row 80's time.
/// 4. The first arm (a request for everything, then automatic updates),
///    and `.connected`. No picture within row 81's time: the session ends.
///
/// After the first arm every layout and every DesktopSize owes an arm,
/// under the brake of row 78 (held, never dropped) and the watchdog of
/// 11.3. Rectangles that cannot be read (1011, 1101, any unknown encoding)
/// are counted; the third in a row with no picture between ends the
/// session (row 41).
///
/// With a `MediaDirector` the session offers video once it shows a picture,
/// and ends when video does (29.5). From the first offer on the watchdog and
/// row 41 rest, because no rectangle comes any more, and the client says
/// something now and then, because it has nothing else to say (row 105);
/// everything else goes on as before.
final class StandardSession: SessionDriver {
    enum Timer {
        static let firstLayout = 1
        static let displayAnswer = 2
        static let hostScaleAnswer = 3
        static let firstPicture = 4
        static let brake = 5
        static let watchdog = 6
        static let clipboardNotice = 7
        static let sessionNotice = 8
        static let mainAloneAnswer = 9
        static let sizeAnswer = 10
        static let nextSize = 11
        static let word = 12
        // From 21 on they are the director's.
    }

    enum Stage: Equatable {
        case firstLayout
        /// A display choice went out; its answer names this display or has
        /// this size.
        case display(UInt32, RemotePixelSize)
        /// A host scale went out, in this size.
        case hostScale(before: RemotePixelSize, asked: Double)
        case armed
    }

    private let limits: ARDLimits
    private let rfbLimits: RFBLimits
    private let quality: PlusARDConfiguration.Quality
    private let clipboard: PlusARDConfiguration.Clipboard
    private let memory: SessionMemory
    /// Nil when nobody asked for video, or it has failed before.
    let director: MediaDirector?
    private(set) var stage = Stage.firstLayout
    /// The newest layout read.
    private(set) var layout: DisplayLayout?
    private var lastLayoutBytes: [UInt8]?
    private var lastSizeTold: RemotePixelSize?
    /// The main display alone was asked for because all displays together
    /// were too large (row 22): once, and once more after each choice of all
    /// displays the owner makes.
    private var mainAloneAsked = false
    /// The main display alone was asked for after a layout of this size,
    /// too large for row 22, and no layout that fits has come since.
    private var mainAloneWaiting: RemotePixelSize?
    /// The owner's display choice waits for its layout (row 80).
    private var choicePending = false
    /// A display request waits for its layout (row 80), and with it the
    /// size the owner asked for since (row 79).
    private var sizePending = false
    private var sizeWaiting: RemotePixelSize?
    private var lastSizeAt: UInt64?
    /// What `.established` granted last.
    private var granted: RemoteBackendCapabilities = []
    private(set) var hadPicture = false
    // What the owner was told last.
    private var toldSpace: RemotePixelSize?
    private var toldDisplays: ([RemoteDisplay], UInt32?)?
    // The brake (row 78).
    private var armTimes: [UInt64] = []
    private var lastArmAt: UInt64?
    private var heldArm = false
    private var heldRequest = false
    private var sameInARow = 0
    // The watchdog (11.3) and the count of unread rectangles (row 41).
    private var watching = false
    private var watchResent = false
    private var unreadInARow = 0

    init(limits: ARDLimits, rfbLimits: RFBLimits, quality: PlusARDConfiguration.Quality,
         clipboard: PlusARDConfiguration.Clipboard = .off, memory: SessionMemory = SessionMemory(),
         director: MediaDirector? = nil) {
        self.limits = limits
        self.memory = memory
        self.director = director
        self.clipboard = clipboard
        self.rfbLimits = rfbLimits
        self.quality = quality
    }

    private func failure(_ reason: String) -> SessionEffect {
        .fail(ARDFailure(.session(reason), .hostProved).rfb)
    }

    private static func note(_ code: String, _ detail: String) -> SessionEffect {
        .note(RemoteDiagnostic(code: code, detail: detail))
    }

    /// The session's kind as it is now, with something to say.
    private func mode(notice: String) -> SessionEffect {
        .post(.mode(RemoteSessionMode(name: director?.isShowing == true ? MediaDirector.modeName : "Standard",
                                      isEncrypted: true, notice: notice, videoFailure: memory.now.videoFailure)))
    }

    /// Lets the director do something. With its first offer rectangles cease
    /// to count (29.5).
    private func direct(_ context: SessionContext, _ body: (MediaDirector) -> [SessionEffect]) -> [SessionEffect] {
        guard let director else { return [] }
        let hadOffered = director.hasOffered
        var effects = body(director)
        guard director.hasOffered, !hadOffered else { return effects }
        effects.append(.timer(Timer.word, afterNanoseconds: limits.clientWordSpacing))
        if watching {
            watching = false
            effects.append(.cancelTimer(Timer.watchdog))
        }
        return effects
    }

    // MARK: SessionDriver

    func begin(_ context: SessionContext) -> [SessionEffect] {
        guard let list = ClientMessage.setEncodings(context.encodings) else { return [.fail(.internalError)] }
        var effects: [SessionEffect] = [.flow(.hostDrivesUpdates(canStop: false))]
        var wait = limits.firstLayoutWait
        // A display of the owner's size is asked for in front of all else
        // (3.1 step 13), and the first layout takes as long as the Mac needs
        // to make it.
        if let size = memory.now.displaySize {
            if let request = DisplayRequest(modes: [DisplayRequest.Mode(pixels: size)]).message(limits: limits) {
                effects.append(.send(request))
                lastSizeAt = context.now
                wait = limits.displayRequestWait
            } else {
                effects.append(Self.note("display.badSize", "\(size.width)x\(size.height)"))
            }
        }
        return effects + [
            .send(StandardMessages.allDisplays), .send(ClientMessage.setPixelFormat(context.format)), .send(list),
            .timer(Timer.firstLayout, afterNanoseconds: wait),
        ]
    }

    func framed(_ item: SessionItem, _ context: SessionContext) -> [SessionEffect] {
        director?.macSpoke()
        switch item {
        case .framed:
            // `.resize`: the context has the newest size already.
            return []
        case .dialect(.desktopSize(let size)):
            return sizeTold(size, context)
        case .dialect(.extensionUnit(let unit)):
            return unitArrived(unit, context)
        case .dialect(.fullRequestOwed):
            guard stage == .armed else { return [] }
            heldRequest = true
            return release(context)
        case .dialect(.extensionSkipped(let kind, let bytes)):
            var effects = [Self.note("record.skipped", "\(kind), \(bytes) bytes")]
            if case .rectangle(let header) = kind, header.encoding == ARDNumbers.Encoding.adaptiveTiles {
                effects += unread(header.encoding)
            }
            return effects
        case .dialect(.recordNote(let note)):
            var effects: [SessionEffect] = [.note(BasicSession.diagnostic(note))]
            if case .unknownEncoding(let header) = note {
                // Row 42: where 1000 to 1002 stop is not known.
                if (1_000...1_002).contains(header.encoding) {
                    return effects + [failure("encoding \(header.encoding), unasked")]
                }
                effects += unread(header.encoding)
            }
            return effects
        }
    }

    func pictureBegan(_ context: SessionContext) -> [SessionEffect] {
        director?.macSpoke()
        unreadInARow = 0
        sameInARow = 0
        var effects: [SessionEffect] = []
        if stage == .armed, !hadPicture {
            hadPicture = true
            memory.change { $0.hasPicture = true }
            effects.append(.cancelTimer(Timer.firstPicture))
        }
        if watching {
            watching = false
            effects.append(.cancelTimer(Timer.watchdog))
        }
        return effects + release(context)
    }

    func pictureShown(_ context: SessionContext) -> [SessionEffect] {
        // Not for one that the Mac sent before it was asked.
        guard stage == .armed, hadPicture else { return [] }
        return direct(context) { $0.pictureShown(context) }
    }

    func heard(_ news: any Sendable, _ context: SessionContext) -> [SessionEffect] {
        guard let news = news as? MediaDirector.News else { return [] }
        let effects = direct(context) { $0.heard(news, context) }
        // In front: whoever hears of another mode finds the capabilities that
        // go with it.
        return grant() + effects
    }

    func streamEnded(_ end: RemoteByteStreamEnd, _ context: SessionContext) -> [SessionEffect] {
        direct(context) { $0.streamEnded(end, context) }
    }

    func ended() { director?.ended() }

    func timerFired(_ timer: Int, _ context: SessionContext) -> [SessionEffect] {
        switch timer {
        case Timer.firstLayout where stage == .firstLayout:
            return [Self.note("layout.none", "no layout within row 88's time")] + afterFirstLayout(context)
        case Timer.displayAnswer where stage == .armed && choicePending:
            // Design 4.3: the session keeps what it shows.
            choicePending = false
            let notice = "The Mac did not switch displays"
            return [Self.note("display.unanswered", notice), mode(notice: notice)] + displayStays(context)
        case Timer.sizeAnswer where sizePending:
            // 18.5 step 6: what is shown stays, and a layout that comes later
            // counts like every other.
            sizePending = false
            let notice = "The Mac did not change its display"
            return [Self.note("display.sizeUnanswered", notice), mode(notice: notice)] + displayStays(context)
                + askForWaitingSize(context)
        case Timer.nextSize:
            return askForWaitingSize(context)
        case Timer.displayAnswer:
            guard case .display = stage else { return [] }
            return [Self.note("display.unanswered", "the Mac did not switch displays")] + hostScaleStep(context)
        case Timer.hostScaleAnswer:
            guard case .hostScale = stage else { return [] }
            return [Self.note("hostscale.unanswered", "the Mac did not change the size")] + firstArm(context)
        case Timer.firstPicture where stage == .armed && !hadPicture:
            return [.fail(ARDFailure(.noPicture, .hostProved).rfb)]
        case Timer.brake:
            return release(context)
        case Timer.sessionNotice where stage == .armed:
            // 10.5: notice 11 with no layout within 2 seconds arms again.
            return [Self.note("notice.11", "no layout followed")] + oweArm(same: false, context)
        case Timer.clipboardNotice:
            // 16.3 step 3: nothing is sent; the clipboard request has no
            // layout in the notes.
            return [Self.note("clipboard.ask", "notice 2 without a message 31: this Mac wants to be asked")]
        case Timer.mainAloneAnswer:
            // Row 80's time, as for the owner's choice; then the end of a
            // layout too large a second time.
            guard let size = mainAloneWaiting else { return [] }
            return [failure("a display layout of \(size.width)x\(size.height) pixels, the main display not shown alone")]
        case Timer.watchdog where watching:
            guard !watchResent else { return [failure("no picture after an arm, sent twice")] }
            // Once more, and the count goes on (11.3).
            watchResent = true
            return arm(context, automatic: true) + [.timer(Timer.watchdog, afterNanoseconds: limits.armWatchdog)]
        case Timer.word:
            // Row 105. What it asks for the Mac does by itself (11.2), and no
            // rectangle comes during video (19.1).
            let size = context.framebufferSize
            return [.send(ClientMessage.framebufferUpdateRequest(incremental: true, x: 0, y: 0,
                                                                 width: UInt16(clamping: size.width),
                                                                 height: UInt16(clamping: size.height))),
                    .timer(Timer.word, afterNanoseconds: limits.clientWordSpacing)]
        case MediaDirector.Timer.nextRound:
            return direct(context) { $0.nextRoundIsDue(context) }
        case MediaDirector.Timer.waking:
            return direct(context) { $0.wakingIsOver(isAnswerDue: choicePending || sizePending, context) }
        default:
            return []
        }
    }

    /// Nothing that was asked for changes the display any more.
    private func displayStays(_ context: SessionContext) -> [SessionEffect] {
        choicePending || sizePending ? [] : direct(context) { $0.displayStays(context) }
    }

    // MARK: The start

    private func afterFirstLayout(_ context: SessionContext) -> [SessionEffect] {
        if let layout, let first = firstDisplay(of: layout), first.id != layout.current {
            stage = .display(first.id, first.pixelSize)
            return [.send(StandardMessages.displayChoice(first.id)),
                    .timer(Timer.displayAnswer, afterNanoseconds: limits.displayAnswerWait)]
        }
        return hostScaleStep(context)
    }

    /// The display to begin with, or nil for what the layout shows: the one
    /// the owner chose in the connection before this one, else the main
    /// display alone when there are several.
    private func firstDisplay(of layout: DisplayLayout) -> LayoutDisplay? {
        switch memory.now.choice {
        case .all: return nil
        case .one(let id):
            if let chosen = layout.displays.first(where: { $0.id == id }) { return chosen }
        case .none: break
        }
        return layout.current == nil && layout.displays.count > 1 ? layout.main : nil
    }

    private func hostScaleStep(_ context: SessionContext) -> [SessionEffect] {
        guard quality != .sharp, let shown = layout?.shown, shown.scale > 1, shown.scale.isFinite else {
            return firstArm(context)
        }
        let scale = 1 / shown.scale
        stage = .hostScale(before: context.framebufferSize, asked: scale)
        return [Self.note("hostscale.asked", "\(scale)"), .send(StandardMessages.hostScale(scale)),
                .timer(Timer.hostScaleAnswer, afterNanoseconds: limits.displayAnswerWait)]
    }

    private func firstArm(_ context: SessionContext) -> [SessionEffect] {
        stage = .armed
        heldArm = true
        heldRequest = false
        // The clipboard watch before the first request (16.3), and only
        // when the owner asked for the Mac's clipboard (design 4.9).
        var effects: [SessionEffect] = clipboard == .fromMac ? [.send(StandardMessages.clipboardWatch)] : []
        effects += sendHeld(context)
        effects.append(.post(.framebufferSize(context.framebufferSize)))
        effects += told()
        effects += grant() + [
            .connected,
            .timer(Timer.firstPicture, afterNanoseconds: limits.firstPictureWait),
        ]
        return effects
    }

    // MARK: What the Mac says

    private func unitArrived(_ unit: ExtensionUnit, _ context: SessionContext) -> [SessionEffect] {
        guard case .rectangle(let header) = unit.kind else { return messageArrived(unit, context) }
        let bytes = unit.bytes.withBytes { Array($0) }
        switch header.encoding {
        case ARDNumbers.Encoding.layout:
            return layoutArrived(unit, bytes, context)
        case ARDNumbers.Encoding.keyChange:
            // A second key change is not followed (8.2, row 21).
            let number = bytes.count >= 4 ? bytes[0..<4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } : 0
            return [Self.note("keychange.second", "number \(number)"),
                    .fail(ARDFailure(.secondKeyChange(number: number), .hostProved).rfb)]
        case ARDNumbers.Encoding.extraKeysyms, ARDNumbers.Encoding.inputSource, ARDNumbers.Encoding.hostModel:
            return [extras(header.encoding, bytes)]
        case ARDNumbers.Encoding.mediaAnnouncement:
            // It is on our list only behind a director's first offer (29.5).
            let said = bytes.withUnsafeBytes { MediaAnnouncement.read($0, limits: limits) }
            return [Self.note("media.announcement", "\(said)")] + direct(context) { $0.announced(said, context) }
        case ARDNumbers.Encoding.cursorShape:
            return [.decode(unit)]
        case ARDNumbers.Encoding.pointerPlace:
            // Only a place inside the framebuffer (13.3).
            let size = context.framebufferSize
            guard header.x < size.width, header.y < size.height else {
                return [Self.note("pointer.outside", "\(header.x), \(header.y)")]
            }
            return [.decode(unit)]
        default:
            return []
        }
    }

    /// The status notice (10.5) and the pasteboard (16.4). With the
    /// clipboard off, message 31 was read to stay in step and is dropped.
    private func messageArrived(_ unit: ExtensionUnit, _ context: SessionContext) -> [SessionEffect] {
        guard case .message(let type) = unit.kind else { return [] }
        switch type {
        case ARDNumbers.Message.pasteboard where clipboard == .fromMac:
            return [.cancelTimer(Timer.clipboardNotice), .decode(unit)]
        case ARDNumbers.Message.media:
            return [Self.note("media.message", "\(unit.bytes.count) bytes")]
        case ARDNumbers.Message.statusNotice:
            let number = unit.bytes.withBytes { raw in raw.count >= 8 ? Int(raw[6]) << 8 | Int(raw[7]) : 0 }
            switch number {
            case 2 where clipboard == .fromMac:
                return [.timer(Timer.clipboardNotice, afterNanoseconds: limits.clipboardNoticeWait)]
            case 2, 4, 12:
                // The clipboard, and signs of life (10.5).
                return []
            case 5:
                director?.displaySleeps()
                return [Self.note("notice.5", "the display goes to sleep")]
            case 6:
                return [Self.note("notice.6", "the display is awake")] + direct(context) { $0.displayWakes(context) }
            case 11:
                // Another user session is in front: a layout is expected.
                return [.timer(Timer.sessionNotice, afterNanoseconds: limits.sessionNoticeWait)]
            default:
                return [Self.note("notice.other", "\(number)")]
            }
        default:
            return []
        }
    }

    private func layoutArrived(_ unit: ExtensionUnit, _ bytes: [UInt8], _ context: SessionContext) -> [SessionEffect] {
        guard let read = bytes.withUnsafeBytes({ LayoutReader.read($0, limits: limits) }) else {
            return [Self.note("layout.short", "\(bytes.count) bytes")]
        }
        let size = read.pixelSize
        var effects = [Self.note("layout", "version \(read.version), \(read.displays.count) displays, "
                                 + "\(size.width)x\(size.height)")]
        // Row 22, before anything else is done with it (17.1 step 1).
        guard (try? rfbLimits.checkFramebuffer(width: size.width, height: size.height)) != nil else {
            // All displays together once more: sent before the Mac had read
            // the choice, as the layout that answers the start's SetEncodings
            // is (3.1 step 14). Row 80's time goes on.
            if mainAloneWaiting != nil, read.current == nil { return effects }
            guard !mainAloneAsked, read.current == nil, read.displays.count > 1, let main = read.main else {
                return effects + [failure("a display layout of \(size.width)x\(size.height) pixels")]
            }
            mainAloneAsked = true
            mainAloneWaiting = size
            effects.append(mode(notice: "This Mac's displays together are too large for this phone; "
                                + "showing the main one"))
            if stage != .armed {
                // The start goes on from the layout that fits; none of its
                // own waits may arm the session in the old size meanwhile.
                stage = .firstLayout
                effects += [.cancelTimer(Timer.firstLayout), .cancelTimer(Timer.displayAnswer),
                            .cancelTimer(Timer.hostScaleAnswer)]
            }
            if choicePending {
                // The owner's choice was answered, if not as wished.
                choicePending = false
                effects.append(.cancelTimer(Timer.displayAnswer))
            }
            // At the start no offer is near.
            if stage == .armed { director?.displayWillChange() }
            return effects + [.send(StandardMessages.displayChoice(main.id)),
                              .timer(Timer.mainAloneAnswer, afterNanoseconds: limits.displayAnswerWait)]
        }
        if mainAloneWaiting != nil {
            // A layout that fits answers the choice.
            mainAloneWaiting = nil
            effects.append(.cancelTimer(Timer.mainAloneAnswer))
        }
        let same = bytes == lastLayoutBytes
        lastLayoutBytes = bytes
        layout = read
        director?.layout = read
        // The cursor is drawn smaller with the picture (13.4): the decoder
        // takes the host scale from the layout, after the shapes before it.
        effects.append(.decode(unit))
        switch stage {
        case .firstLayout:
            return effects + [.cancelTimer(Timer.firstLayout)] + afterFirstLayout(context)
        case .display(let id, let expected):
            guard read.current == id || size == expected else { return effects }
            return effects + [.cancelTimer(Timer.displayAnswer)] + hostScaleStep(context)
        case .hostScale(let before, let asked):
            // A layout in the old size does not end the wait (step 3).
            guard size != before || read.shown?.hostScale == asked else { return effects }
            let answered = Self.note("hostscale.answered", "\(size.width)x\(size.height)")
            return effects + [answered, .cancelTimer(Timer.hostScaleAnswer)] + firstArm(context)
        case .armed:
            effects.append(.cancelTimer(Timer.sessionNotice))
            if choicePending {
                choicePending = false
                effects.append(.cancelTimer(Timer.displayAnswer))
            }
            if sizePending {
                sizePending = false
                effects.append(.cancelTimer(Timer.sizeAnswer))
            }
            effects += told() + grant() + oweArm(same: same, context) + direct(context) { $0.layoutCame(context) }
            return effects + askForWaitingSize(context)
        }
    }

    /// What the session grants (design 6.3): statistics; the Mac's
    /// clipboard when asked for; the display choice once a layout has come;
    /// the sound while video has the screen. Again whenever that changes.
    private func grant() -> [SessionEffect] {
        var capabilities: RemoteBackendCapabilities = [.updateStatistics]
        if clipboard == .fromMac { capabilities.insert(.clipboardReceive) }
        if layout != nil { capabilities.insert(.displayChoice) }
        if director?.hasSound == true { capabilities.insert(.sound) }
        guard capabilities != granted else { return [] }
        granted = capabilities
        return [.post(.established(capabilities, isAppleHost: true))]
    }

    // MARK: The owner's display choice (17.2; design 4.3) and size (18.5)

    func ownerRequested(_ request: OwnerRequest, _ context: SessionContext) -> [SessionEffect] {
        guard stage == .armed else { return [] }
        switch request {
        case .display(let id): return choose(id)
        case .displaySize(let size): return askForDisplay(size, context)
        }
    }

    /// Another display request, or a new connection for a turn. One request
    /// waits for its answer at a time, and of the sizes asked for meanwhile
    /// the newest is kept (row 79).
    private func askForDisplay(_ size: RemotePixelSize, _ context: SessionContext) -> [SessionEffect] {
        guard let request = DisplayRequest(modes: [DisplayRequest.Mode(pixels: size)]).message(limits: limits) else {
            return [Self.note("display.badSize", "\(size.width)x\(size.height)")]
        }
        guard !sizePending else {
            sizeWaiting = size
            return []
        }
        sizeWaiting = nil
        // The framebuffer follows the host scale, and this does not.
        let shown = layout.flatMap(MediaDirector.videoSize(of:)) ?? context.framebufferSize
        guard size != shown else { return [] }
        memory.change { $0.displaySize = size }
        if shown.width > shown.height && size.width < size.height
            || shown.width < shown.height && size.width > size.height {
            return [.fail(ARDFailure(.displayTurns, .hostProved).rfb)]
        }
        if let lastSizeAt, context.now < lastSizeAt &+ limits.displayRequestSpacing {
            sizeWaiting = size
            return [.timer(Timer.nextSize,
                           afterNanoseconds: lastSizeAt &+ limits.displayRequestSpacing &- context.now)]
        }
        lastSizeAt = context.now
        sizePending = true
        director?.displayWillChange()
        return [Self.note("display.asked", "\(size.width)x\(size.height)"), .send(request),
                .timer(Timer.sizeAnswer, afterNanoseconds: limits.displayRequestWait)]
    }

    private func askForWaitingSize(_ context: SessionContext) -> [SessionEffect] {
        sizeWaiting.map { askForDisplay($0, context) } ?? []
    }

    private func choose(_ id: UInt32?) -> [SessionEffect] {
        guard let layout else { return [] }
        // A choice that changes nothing sends nothing.
        guard id != layout.current else { return [] }
        if let id, !layout.displays.contains(where: { $0.id == id }) {
            return [Self.note("display.unknown", "\(id)")]
        }
        if id == nil {
            // The Mac has just said that all of them are too large, and the
            // main one is on its way: the notice that says so stands.
            guard mainAloneWaiting == nil else { return [Self.note("display.tooLarge", "all displays")] }
            mainAloneAsked = false
        }
        memory.change { $0.choice = id.map { .one($0) } ?? .all }
        director?.displayWillChange()
        choicePending = true
        let message = id.map { StandardMessages.displayChoice($0) } ?? StandardMessages.allDisplays
        return [.send(message), .timer(Timer.displayAnswer, afterNanoseconds: limits.displayAnswerWait)]
    }

    private func sizeTold(_ size: RemotePixelSize, _ context: SessionContext) -> [SessionEffect] {
        let same = size == lastSizeTold
        lastSizeTold = size
        switch stage {
        case .hostScale(let before, _) where size != before:
            return [.cancelTimer(Timer.hostScaleAnswer)] + firstArm(context)
        case .armed:
            return oweArm(same: same, context)
        default:
            return []
        }
    }

    private func extras(_ encoding: Int32, _ bytes: [UInt8]) -> SessionEffect {
        bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> SessionEffect in
            switch encoding {
            case ARDNumbers.Encoding.extraKeysyms:
                guard let keysyms = ExtrasReader.keysyms(raw, kept: limits.keysymsKept) else { break }
                let list = keysyms.map { String($0, radix: 16) }.joined(separator: " ")
                return Self.note("extras.keysyms", list)
            case ARDNumbers.Encoding.inputSource:
                guard let source = ExtrasReader.inputSource(raw, nameKept: limits.inputSourceNameKept) else { break }
                return Self.note("extras.inputSource", "\(source.name), protected \(source.isProtected)")
            default:
                guard let model = ExtrasReader.model(raw, nameKept: limits.modelNameKept) else { break }
                return Self.note("extras.model", model.name)
            }
            return Self.note("extras.dropped", "encoding \(encoding), \(bytes.count) bytes")
        }
    }

    /// Row 41: a rectangle that cannot be read; the third in a row with no
    /// picture between ends the session.
    private func unread(_ encoding: Int32) -> [SessionEffect] {
        // Once video is offered none that can be read need come between.
        guard director?.hasOffered != true else { return [] }
        unreadInARow += 1
        guard unreadInARow >= limits.unreadInARow else { return [] }
        return [failure("\(unreadInARow) rectangles in a row that cannot be read, the last \(encoding)")]
    }

    /// The displays and the pointer space, when they changed.
    private func told() -> [SessionEffect] {
        guard let layout else { return [] }
        var effects: [SessionEffect] = []
        let space = layout.logicalSize
        if space.width > 0, space.height > 0, space != toldSpace {
            toldSpace = space
            effects.append(.post(.pointerSpace(space)))
        }
        let displays = layout.remoteDisplays
        if toldDisplays.map({ $0.0 != displays || $0.1 != layout.current }) ?? true {
            toldDisplays = (displays, layout.current)
            effects.append(.post(.displays(displays, current: layout.current)))
        }
        return effects
    }

    // MARK: Arming, the brake and the watchdog

    /// A layout or a DesktopSize came after the first arm: an arm is owed.
    private func oweArm(same: Bool, _ context: SessionContext) -> [SessionEffect] {
        sameInARow = same ? sameInARow + 1 : 1
        heldArm = true
        return release(context)
    }

    /// Sends what is held once row 78 allows it, else asks to be called
    /// when it will: at most four in a second, and after three answers to
    /// the same content with no picture between, one a second.
    private func release(_ context: SessionContext) -> [SessionEffect] {
        guard heldArm || heldRequest else { return [] }
        let now = context.now
        let spacing = limits.armSpacing
        armTimes.removeAll { now >= $0 &+ spacing }
        var wait: UInt64 = 0
        if armTimes.count >= limits.armsPerSecond, let oldest = armTimes.first {
            wait = oldest &+ spacing &- now
        }
        if heldArm, sameInARow > limits.sameLayoutAnswered, let last = lastArmAt, now < last &+ spacing {
            wait = max(wait, last &+ spacing &- now)
        }
        guard wait == 0 else { return [.timer(Timer.brake, afterNanoseconds: wait)] }
        return sendHeld(context)
    }

    private func sendHeld(_ context: SessionContext) -> [SessionEffect] {
        let automatic = heldArm
        heldArm = false
        heldRequest = false
        return arm(context, automatic: automatic)
    }

    /// A request for everything in the newest size, then, for an arm,
    /// automatic updates (11.3).
    private func arm(_ context: SessionContext, automatic: Bool) -> [SessionEffect] {
        let size = context.framebufferSize
        let request = ClientMessage.framebufferUpdateRequest(incremental: false, x: 0, y: 0,
                                                             width: UInt16(clamping: size.width),
                                                             height: UInt16(clamping: size.height))
        var effects: [SessionEffect] = [.send(request)]
        armTimes.append(context.now)
        if automatic {
            effects.append(.send(StandardMessages.automaticUpdates(width: size.width, height: size.height)))
            lastArmAt = context.now
        }
        // After the first picture the watchdog counts from the first arm
        // that no picture has followed; later arms do not restart it. Once
        // video is offered no rectangle need follow one.
        if hadPicture, !watching, director?.hasOffered != true {
            watching = true
            watchResent = false
            effects.append(.timer(Timer.watchdog, afterNanoseconds: limits.armWatchdog))
        }
        return effects
    }
}
