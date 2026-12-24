import Foundation
import RemoteCore

/// The link of one connection: an actor on a serial queue of its own, which
/// is also the queue the byte stream reports on.
///
/// It owns the stream. It reads, runs the handshake, finds the messages in
/// what the host sends, decides when to ask for more, and writes every byte
/// the client sends. It never decodes a pixel and never waits for the code
/// that does: between the two lies the `Inbox`, and when decoding falls
/// behind, the link stops asking the stream for bytes and TCP holds the host
/// back (docs/protocol/rfb.md, section 19, rows 24 and 25).
///
/// Work reaches it through `post`, which keeps the order in which it was
/// handed over, and never through a task: the order in which tasks start is
/// not promised.
///
/// It ends once. Whatever ends it, the first reason counts, and `.ended`
/// is posted with it when the stream has said that it is over; the backend
/// turns that into the final state, or into another attempt.
package actor RFBLink {
    /// Opens the stream, or says why there can be none.
    package typealias StreamFactory = @Sendable () throws(RFBFailure) -> any RemoteByteStream
    /// Makes the connection's opening.
    package typealias OpeningFactory = @Sendable (RFBOptions) -> any ConnectionOpening

    /// Makes the connection's session driver.
    package typealias SessionFactory = @Sendable () -> any SessionDriver

    /// The RFB handshake.
    package static let plainOpening: OpeningFactory = { PlainOpening(options: $0) }
    /// RFB's session.
    package static let plainSession: SessionFactory = { PlainSession() }

    private enum Phase {
        /// Not started.
        case idle
        /// The stream is being opened.
        case connecting
        case handshake
        /// ServerInit has arrived: updates come, input goes.
        case running
        /// The stream was told to stop and has not said that it has.
        case closing
        case closed
    }

    private enum Outcome {
        /// Without an error: the owner closed the connection, or the host
        /// did, between two messages.
        case ended
        case failed(RFBFailure)
    }

    nonisolated let queue = DispatchSerialQueue(label: "plusrfb.link", qos: .userInitiated)
    /// Where the opening's computation runs, off the link's queue.
    private nonisolated let loginQueue = DispatchQueue(label: "plusrfb.login", qos: .userInitiated)
    /// Set when the connection closes, for the computation under way.
    private nonisolated let closeFlag = StopFlag()
    package nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let configuration: PlusRFBConfiguration
    private let options: RFBOptions
    private let limits: RFBLimits
    private let makeStream: StreamFactory
    private let delivery: Delivery
    private let inbox = Inbox()
    private let ledger = ChunkLedger()

    private var phase = Phase.idle
    private var outcome: Outcome?
    private var stream: (any RemoteByteStream)?

    // Reading.
    /// The stream has been asked for a piece and has not answered.
    private var isAwaitingBytes = false
    /// How many bytes the host has sent.
    private var receivedBytes = 0
    /// Reading stopped because too much waits for the decoder.
    private var isReadingStopped = false

    // The handshake.
    private let opening: any ConnectionOpening
    /// The opening's computation has begun and its result is not yet in.
    private var isComputing = false
    /// Names the computation under way; a result that finds another number
    /// here is not the one awaited.
    private var computation = 0
    /// The request for a credential that is open.
    private var openTicket: Int?
    private var lastTicket = 0
    /// What arrived while the owner is asked for a credential, or while the
    /// opening's computation, the account login made from the answer for
    /// one, is under way: the rest of the piece the challenge came in, and
    /// what came after it. The handshake
    /// reads it once the answer, or the login, is sent. A host has nothing
    /// to send then, so this is empty unless the host does not wait.
    private var unread: [ChunkSlice] = []
    /// What is left of the handshake's time, in nanoseconds, and since when
    /// it runs.
    private var handshakeTimeLeft: UInt64
    private var handshakeRunsSince: UInt64 = 0
    /// Names the timer that is armed. One that was called off finds another
    /// number here when it fires.
    private var handshakeTimer = 0
    private var isHandshakeTimerRunning = false
    /// Names the timer of the opening's step in hand, the same way.
    private var stepTimer = 0

    // The session.
    /// The opening's record layer, if it brought one: from ServerInit on,
    /// every byte both ways is in its records.
    private var records: (any RecordLayer)?
    private let dialect: FramerDialect
    private let session: any SessionDriver
    /// The ServerInit the session began with.
    private var serverInit: ServerInit?
    /// The session driver's ways to the frame sink and back to itself, made
    /// once for all its contexts (docs/protocol/ard.md 29.5).
    private var video: VideoScreen?
    private var tellSession: @Sendable (any Sendable) -> Void = { _ in }
    /// The pixel format and the list of encodings the session uses.
    private var format = RFBPixelFormat.bits32
    private var encodings: [Int32] = []
    /// The open update has had a pixel rectangle.
    private var pictureInUpdate = false
    /// When each of the session driver's timers is due.
    private var sessionTimers: [Int: DispatchTime] = [:]
    /// The wake-ups that are armed for them: one for each timer, and another
    /// only when it is armed again for an earlier moment.
    private(set) var sessionWakeUps: [(timer: Int, due: DispatchTime)] = []
    private var framer: ServerMessageFramer?
    private var flow: FlowController
    private(set) var decoder: RFBDecoder?
    /// The framebuffer's size as requests name it.
    private var size = RemotePixelSize(width: 0, height: 0)
    /// When the wake-ups that are armed come: one or two in ordinary
    /// running, and a few more after a silence, one for each longer wait.
    private(set) var wakeUps: [DispatchTime] = []

    // Writing.
    /// One whole message the client sends.
    private struct Outgoing {
        var bytes: [UInt8]
        /// Goes to the stream in a `send` of its own, with nothing before or
        /// after it in the same piece.
        var isAlone: Bool
        /// Appended after the opening brought records: sealed in one of its
        /// own when it is given to the stream.
        var isSealed: Bool
        /// In place of `bytes`: wiped when it has been sealed, or when the
        /// link lets go of it unsent.
        var secret: SecretBytes? = nil

        var count: Int { secret?.count ?? bytes.count }
    }
    /// Whole messages that wait for the send in flight to be taken, in the
    /// order they leave.
    private var waiting: [Outgoing] = []
    /// The bytes of `waiting`, together.
    private var waitingBytes = 0
    /// Bytes given to the stream and not yet reported as sent.
    private var inFlight = 0
    /// Which message of `waiting` is its last, when that message only moves
    /// the pointer: the next move takes its place.
    private var lastMove: Int?
    /// The buttons of the last PointerEvent that was written.
    private var lastMask: UInt8 = 0

    init(configuration: PlusRFBConfiguration, options: RFBOptions, delivery: Delivery,
         makeStream: @escaping StreamFactory, makeOpening: OpeningFactory = RFBLink.plainOpening,
         dialect: FramerDialect = .plain, makeSession: SessionFactory = RFBLink.plainSession) {
        self.configuration = configuration
        self.options = options
        self.delivery = delivery
        self.makeStream = makeStream
        limits = options.limits
        opening = makeOpening(options)
        self.dialect = dialect
        session = makeSession()
        flow = FlowController(limits: options.limits)
        handshakeTimeLeft = UInt64(max(0, options.limits.handshakeSeconds)) * 1_000_000_000
    }

    /// Hands work to the link from any thread, after all work handed over
    /// before. The link lives at least until the work is done.
    nonisolated func post(_ work: @escaping @Sendable (isolated RFBLink) -> Void) {
        queue.async { self.assumeIsolated { work($0) } }
    }

    // MARK: Beginning and ending

    func start() {
        guard phase == .idle else { return }
        do {
            let stream = try makeStream()
            self.stream = stream
            phase = .connecting
            stream.start(queue: queue) { [weak self] event in
                // Already on this actor's queue.
                self?.assumeIsolated { $0.streamReported(event) }
            }
        } catch {
            outcome = .failed(error)
            finish()
        }
    }

    /// The owner's request, for the session driver to send if it can.
    func ownerRequested(_ request: OwnerRequest) {
        guard phase == .running else { return }
        carryOut(session.ownerRequested(request, context))
        write()
    }

    /// The owner closes the connection. Nothing here waits: the final state
    /// follows when the stream has ended.
    func stop() {
        if outcome == nil { outcome = .ended }
        // What the owner did before the close is given to the stream now,
        // not when the write before it has been taken: the releases of held
        // keys, for one, which the close in order (rfb.md 19, row 36) then
        // brings to the host. Not in the handshake: a login that is given
        // up says no more.
        while phase == .running, !waiting.isEmpty {
            inFlight = 0
            write()
        }
        close()
    }

    /// Something broke. Only the first failure counts, and one that is found
    /// after the connection was over changes nothing.
    func fail(_ failure: RFBFailure) {
        if outcome == nil { outcome = .failed(failure) }
        close()
    }

    private func close() {
        switch phase {
        case .closing, .closed: return
        case .idle, .connecting, .handshake, .running: break
        }
        let hadSession = phase == .running
        phase = .closing
        if hadSession { session.ended() }
        closeFlag.set()
        opening.cancel()
        handshakeTimer += 1
        stepTimer += 1
        sessionTimers = [:]
        openTicket = nil
        unread = []
        waiting = []
        waitingBytes = 0
        lastMove = nil
        // Behind everything that was framed: updates that are whole are
        // still shown, unless the owner has closed the connection, and then
        // the decoder lets go of everything it owns.
        push(.shutdown)
        stream?.cancel()
        if stream == nil { finish() }
    }

    /// The stream is over, or there never was one: the last event of the
    /// connection.
    private func finish() {
        guard phase != .closed else { return }
        phase = .closed
        stream = nil
        framer = nil
        records = nil
        switch outcome {
        case .failed(let failure):
            delivery.post(.ended(failure))
        case .ended, nil:
            delivery.post(.ended(nil))
        }
    }

    // MARK: The stream

    private func streamReported(_ event: RemoteByteStreamEvent) {
        switch event {
        case .ready:
            guard phase == .connecting else { return }
            phase = .handshake
            startHandshakeTimer()
            armStepTimer()
            readOn()
        case .bytes(let data):
            isAwaitingBytes = false
            receivedBytes += data.count
            received(data)
            // What has just been read is held only by what still needs it,
            // so the marks are compared with that.
            readOn()
        case .sent(let count):
            inFlight = max(0, inFlight - count)
            write()
        case .ended(let end):
            // The session may know what this end is about (docs/protocol/
            // ard.md 29.5).
            if phase == .running { carryOut(session.streamEnded(end, context)) }
            if outcome == nil { outcome = meaning(of: end) }
            close()
            finish()
        }
    }

    /// The host has sent nothing, or its greeting and not one byte after
    /// it, as a Mac does right after a session (ard.md 33.10). At most our
    /// own version has gone to it by then.
    private var isUnanswered: Bool {
        receivedBytes == 0 || (receivedBytes == RFBNumbers.Version.messageLength && opening.awaiting == .security)
    }

    /// What it says about the connection that the stream ended by itself.
    private func meaning(of end: RemoteByteStreamEnd) -> Outcome {
        switch (end, phase) {
        case (.cancelled, _):
            return .ended
        case (.refused, _):
            return .failed(.transport(.refused))
        case (.unreachable(let reason), _):
            return .failed(.transport(.unreachable(reason)))
        case (.closedByPeer, .handshake) where isUnanswered, (.reset, .handshake) where isUnanswered,
             (.reset, .connecting):
            // Closed or reset: how a host ends a connection it has not
            // answered says nothing more about it (ard.md 33.10).
            return .failed(.closedUnanswered)
        case (.failed(let reason), .handshake):
            // A refusal that was already on its way is the better answer. A
            // network that breaks is no close, which can be a host's word on
            // the login (rfb.md 3.12, ard.md 29.2).
            return .failed(opening.streamBroke() ?? .transport(.failed(reason)))
        case (.reset(let reason), .handshake):
            let found = opening.streamEnded()
            if case .closedDuringHandshake = found { return .failed(.transport(.failed(reason))) }
            return .failed(found)
        case (.failed(let reason), _), (.reset(let reason), _):
            return .failed(.transport(.failed(reason)))
        case (.closedByPeer, .handshake):
            return .failed(opening.streamEnded())
        case (.closedByPeer, .running):
            let between = framer?.isBetweenMessages == true && (records?.bufferedBytes ?? 0) == 0
            return between ? .ended : .failed(.closedMidMessage)
        case (.closedByPeer, _):
            // Closed before the stream was ever ready.
            return .failed(.closedUnanswered)
        }
    }

    // MARK: Reading

    private func received(_ data: Data) {
        let chunk = Chunk(data, ledger: ledger)
        do {
            try take(chunk.whole)
        } catch {
            return fail(error)
        }
        if phase == .running { perform(flow.bytesArrived(now: options.clock())) }
        write()
    }

    /// Gives bytes to whatever reads them in the phase the connection is
    /// in.
    private func take(_ bytes: ChunkSlice) throws(RFBFailure) {
        switch phase {
        case .handshake:
            if openTicket != nil || isComputing {
                // The answer to the host's question is not in yet, or the
                // computation, the login made from it, has not come back,
                // and the handshake reads nothing before it has.
                if !bytes.isEmpty { unread.append(bytes) }
            } else {
                try continueHandshake(bytes)
            }
        case .running:
            try frame(bytes)
        case .idle, .connecting, .closing, .closed:
            return
        }
    }

    /// Asks for the next piece, unless one is due already or too much waits
    /// for the decoder. This is the only place that asks.
    private func readOn() {
        guard !isAwaitingBytes else { return }
        var room = max(1, limits.receiveChunk)
        switch phase {
        case .handshake:
            // While the owner is asked more is always asked for, so that a
            // host that closes meanwhile is noticed and ends the wait
            // (rfb.md 3.12). A host that does not wait can have a piece's
            // worth kept unread and no more: all of it is framed at once
            // when the answer is in, and the bound of rfb.md 19, row 25,
            // counts on one piece at a time.
            room -= unread.reduce(0) { $0 + $1.count }
            guard room > 0 else { return }
        case .running:
            guard !isReadingStopped else { return }
            if ledger.retained >= limits.inboxHighWater || inbox.count >= limits.inboxItemHighWater {
                // What waits is with the decoder, or on its way to it: the
                // report it makes when it has taken everything comes after
                // this, and `bytesWereReleased` then goes on.
                isReadingStopped = true
                inbox.readerStopped()
                perform(flow.readerPaused(now: options.clock()))
                return write()
            }
        case .idle, .connecting, .closing, .closed:
            return
        }
        isAwaitingBytes = true
        stream?.receive(maximumLength: room)
    }

    /// The decoder has taken items, and bytes may have been let go.
    func bytesWereReleased() {
        guard phase == .running, isReadingStopped, ledger.retained < max(1, limits.inboxLowWater),
              inbox.count < max(1, limits.inboxItemLowWater) else { return }
        isReadingStopped = false
        readOn()
    }

    // MARK: The handshake

    private func continueHandshake(_ bytes: ChunkSlice) throws(RFBFailure) {
        try carryOut(opening.consume(bytes.bytes).get(), piece: bytes, newStep: false)
    }

    /// Does what the opening asked for, in order. `piece` is what the
    /// actions' `used` counts refer to: the bytes just consumed, or nil
    /// after an answer or a computation. `newStep` says that the opening
    /// was just given something, so that its next wait for the host is a
    /// step of its own. Returns false when the link stays still for a
    /// computation or an answer.
    @discardableResult
    private func carryOut(_ actions: [OpeningAction], piece: ChunkSlice?,
                          newStep: Bool) throws(RFBFailure) -> Bool {
        var sent = false
        for (index, action) in actions.enumerated() {
            switch action {
            case .send(let message):
                append(message)
                sent = true
            case .sendAlone(let message):
                // A piece of its own (docs/protocol/ard.md 5.2).
                append(message, alone: true)
                sent = true
            case .askCredential(let form, let used):
                guard let piece else { throw .internalError }
                // The time a person takes is not the host's.
                stopHandshakeTimer()
                stepTimer += 1
                let rest = piece.sub(used..<piece.count)
                unread = rest.isEmpty ? [] : [rest]
                lastTicket += 1
                openTicket = lastTicket
                delivery.post(.credentialNeeded(RemoteCredentialRequest(form: form), ticket: lastTicket))
            case .compute(let job, let used):
                guard index == actions.count - 1 else { throw .internalError }
                if let piece {
                    let rest = piece.sub(used..<piece.count)
                    unread = rest.isEmpty ? [] : [rest]
                }
                compute(job)
                return false
            case .event(let event):
                delivery.post(event)
            case .fail(let failure):
                throw failure
            case .finished(let result, let used):
                // The rest of the piece is the session's, and with records
                // the first bytes of the first record (docs/protocol/ard.md
                // 3.2, rules 1 to 4).
                guard let piece else { throw .internalError }
                stepTimer += 1
                try begin(result, rest: piece.sub(used..<piece.count))
            }
        }
        if (sent || newStep) && phase == .handshake && openTicket == nil { armStepTimer() }
        return true
    }

    /// The owner's answer, or nil when there is none. The buffers are wiped
    /// whether or not the answer was still wanted.
    func credentialArrived(_ credential: CredentialBytes?, ticket: Int) {
        guard phase == .handshake, openTicket == ticket else {
            credential?.wipe()
            return
        }
        openTicket = nil
        do throws(RFBFailure) {
            guard try carryOut(opening.credentialArrived(credential).get(), piece: nil, newStep: true) else { return }
            try resumeHandshake()
        } catch {
            return fail(error)
        }
        write()
        readOn()
    }

    /// The opening's computation, run on the login queue and not here, so
    /// that the link goes on while it runs: the stream's events are taken
    /// (what the host sends waits in `unread`), and a `disconnect()` or a
    /// host that closes ends the connection at once. The stop flag is the
    /// owner's or the link's own close; a computation reads it where it can
    /// (the account login once for every 4 bits of each power), but a step
    /// that cannot be stopped, such as a stretching of a password, runs to
    /// its end, and its result then finds the connection over and is wiped
    /// unseen. Its time is not the host's: the handshake's timer stands still
    /// from here until the result is taken. The result is taken in a turn of
    /// its own on the link's queue, behind whatever the stream reported
    /// meanwhile: a host that closed meanwhile never saw what is sent from it
    /// and has not refused it (rfb.md 3.12). This is the login queue of
    /// docs/protocol/ard.md 5.7 and 32, row 87.
    private func compute(_ job: any OpeningComputation) {
        stopHandshakeTimer()
        stepTimer += 1
        isComputing = true
        computation += 1
        let ticket = computation
        let owner = delivery.stop
        let closed = closeFlag
        loginQueue.async {
            let outcome = job.run(shouldStop: { owner.isSet || closed.isSet })
            // The link lives until the outcome is taken.
            self.post { $0.computationEnded(outcome, ticket: ticket) }
        }
    }

    /// What the computation came to: taken unless the connection ended, or
    /// moved on, while it ran; then a result is wiped and dropped.
    private func computationEnded(_ outcome: Result<(any OpeningComputationResult)?, RFBFailure>, ticket: Int) {
        guard phase == .handshake, isComputing, ticket == computation else {
            if case .success(let result?) = outcome { result.wipe() }
            return
        }
        switch outcome {
        case .failure(let failure):
            isComputing = false
            fail(failure)
        case .success(nil):
            // The owner closed the connection meanwhile; its stop is on its
            // way, and this one is the same.
            isComputing = false
            stop()
        case .success(let result?):
            computationFinished(result)
        }
    }

    /// The computation's result.
    private func computationFinished(_ result: any OpeningComputationResult) {
        isComputing = false
        do throws(RFBFailure) {
            guard try carryOut(opening.computed(result).get(), piece: nil, newStep: true) else { return }
            try resumeHandshake()
        } catch {
            return fail(error)
        }
        write()
        readOn()
    }

    /// The handshake goes on after the owner's answer, and after the
    /// computation made from it.
    private func resumeHandshake() throws(RFBFailure) {
        // Neither the time the owner took nor the time of the arithmetic is
        // the host's (rfb.md 19, row 34).
        startHandshakeTimer()
        // What arrived meanwhile, in order: the handshake may end inside it,
        // and then the rest belongs to the session.
        let kept = unread
        unread = []
        for bytes in kept { try take(bytes) }
        // The session may have begun in them, and nothing may follow.
        if phase == .running { perform(flow.bytesArrived(now: options.clock())) }
    }

    private func startHandshakeTimer() {
        handshakeTimer += 1
        isHandshakeTimerRunning = true
        handshakeRunsSince = options.clock()
        let timer = handshakeTimer
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(clamping: handshakeTimeLeft))) { [weak self] in
            self?.assumeIsolated { $0.handshakeTimeIsUp(timer) }
        }
    }

    private func stopHandshakeTimer() {
        handshakeTimer += 1
        guard isHandshakeTimerRunning else { return }
        isHandshakeTimerRunning = false
        let now = options.clock()
        let ran = now > handshakeRunsSince ? now - handshakeRunsSince : 0
        handshakeTimeLeft = handshakeTimeLeft > ran ? handshakeTimeLeft - ran : 0
    }

    private func handshakeTimeIsUp(_ timer: Int) {
        guard timer == handshakeTimer, phase == .handshake else { return }
        fail(.handshakeTimeout(opening.awaiting))
    }

    /// Starts the wait of the opening's next step, when the opening limits
    /// it; calls off the one before.
    private func armStepTimer() {
        stepTimer += 1
        guard let limit = opening.waitLimit else { return }
        let timer = stepTimer
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(clamping: limit))) { [weak self] in
            self?.assumeIsolated { $0.stepTimeIsUp(timer) }
        }
    }

    private func stepTimeIsUp(_ timer: Int) {
        guard timer == stepTimer, phase == .handshake else { return }
        fail(opening.timeIsUp())
    }

    /// ServerInit has arrived (rfb.md 3.11). `rest` is what came behind it
    /// in the same piece: with records, the first bytes of the first record.
    private func begin(_ result: OpeningResult, rest: ChunkSlice) throws(RFBFailure) {
        let serverInit = result.serverInit
        self.serverInit = serverInit
        // From here every message the client appends is sealed.
        records = result.records
        stopHandshakeTimer()
        let preset = configuration.quality.preset
        format = RFBPixelFormat(options.pixelFormat ?? preset.pixelFormat)
        encodings = result.listedEncodings ?? options.encodings ?? preset.encodings
        size = RemotePixelSize(width: serverInit.width, height: serverInit.height)
        framer = ServerMessageFramer(format: format, size: size, listed: ListedExtensions(encodings: encodings),
                                     limits: limits, ledger: ledger, dialect: dialect)
        decoder = RFBDecoder(format: format, limits: limits, clock: options.clock, inbox: inbox, ledger: ledger,
                             delivery: delivery, link: self, makeExtension: dialect.makeDecoderExtension)
        phase = .running
        tellSession = { [weak self] news in self?.post { $0.sessionHasNews(news) } }
        if let sink = delivery.frameSink, let decoder {
            video = VideoScreen(canShow: { sink.canShowVideo }, show: { decoder.show($0) }, end: { decoder.endVideo() })
        }
        // By its greeting, which says it for every login (rfb.md 13.3).
        if serverInit.isAppleHost { flow.hostLosesEarlyRequests() }

        // The decoder makes the first surface and tells the frame sink,
        // unless the framer announces the size itself (ard.md 17.1).
        if !dialect.defersInitialSize { push(.resize(size, .initial)) }
        // The session's start: for RFB the format, the list and the first
        // request in one write; then the owner hears of the size, and can
        // accept input from the moment it hears that the connection is up.
        carryOut(session.begin(context))
        guard phase == .running else { return }
        try frame(rest)
    }

    /// What the session driver may know now.
    private var context: SessionContext {
        // Set in `begin`, before the driver is first asked.
        let serverInit = self.serverInit ?? ServerInit(width: 0, height: 0, pixelFormat: format, name: "",
                                                       announcedMajor: 0, announcedMinor: 0, agreedMinor: 0)
        return SessionContext(serverInit: serverInit, framebufferSize: size, format: format, encodings: encodings,
                              now: options.clock(), path: stream?.path, video: video, tell: tellSession)
    }

    /// Does what the session driver asked for, in order.
    private func carryOut(_ effects: [SessionEffect]) {
        for effect in effects {
            guard phase == .running else { return }
            switch effect {
            case .send(let message):
                append(message)
            case .sendSecret(let message):
                append(secret: message)
            case .listEncodings(let list):
                // Nil while it works.
                guard let message = ClientMessage.setEncodings(list), framer != nil else { return fail(.internalError) }
                append(message)
                encodings = list
                framer?.listed = ListedExtensions(encodings: list)
            case .timer(let timer, let nanoseconds):
                let due = DispatchTime.now() + .nanoseconds(Int(clamping: nanoseconds))
                sessionTimers[timer] = due
                wakeSession(timer, at: due)
            case .cancelTimer(let timer):
                sessionTimers[timer] = nil
            case .flow(.started):
                perform(flow.started(area: requestedArea, now: options.clock()))
            case .flow(.hostDrivesUpdates(let canStop)):
                flow.hostDrivesUpdates(canStop: canStop)
            case .flow(.fullRequestNext):
                perform(flow.resized(extended: false, area: requestedArea, now: options.clock()))
            case .post(let event):
                delivery.post(event)
            case .note(let diagnostic):
                delivery.statsSink?.backendDidNote(diagnostic)
            case .videoStats(let stats):
                delivery.statsSink?.backendDidMeasureVideo(stats)
            case .decode(let unit):
                push(lane: .dialect(.extensionUnit(unit)))
            case .fail(let failure):
                fail(failure)
            case .connected:
                delivery.post(.state(.connected))
            }
        }
    }

    /// A wake-up that is armed for this timer and comes no later will do: it
    /// finds that it came too early, and arms the next. A host can have the
    /// driver arm a timer again with every message it sends.
    private func wakeSession(_ timer: Int, at due: DispatchTime) {
        guard !sessionWakeUps.contains(where: { $0.timer == timer && $0.due <= due }) else { return }
        sessionWakeUps.append((timer, due))
        queue.asyncAfter(deadline: due) { [weak self] in
            self?.assumeIsolated { $0.sessionWokeUp(timer, due) }
        }
    }

    private func sessionWokeUp(_ timer: Int, _ armed: DispatchTime) {
        sessionWakeUps.removeAll { $0.timer == timer && $0.due == armed }
        guard phase == .running, let due = sessionTimers[timer] else { return }
        guard due <= .now() else { return wakeSession(timer, at: due) }
        sessionTimers[timer] = nil
        carryOut(session.timerFired(timer, context))
        write()
    }

    /// Something the session driver started on another thread has a word for
    /// it (docs/protocol/ard.md 29.5).
    private func sessionHasNews(_ news: any Sendable) {
        guard phase == .running else { return }
        carryOut(session.heard(news, context))
        write()
    }

    // MARK: The host's messages

    private func frame(_ bytes: ChunkSlice) throws(RFBFailure) {
        guard let records else { return try frameBytes(bytes) }
        records.append(bytes)
        // One record at a time, each framed before the next is opened, so
        // that what the session driver does about record k is done before
        // record k + 1 is read (ard.md 9.5).
        while phase == .running, let body = try records.nextRecord(ledger: ledger).get() {
            if dialect.recordBoundaries {
                try frameRecord(body.whole)
            } else {
                try frameBytes(body.whole)
            }
        }
    }

    private func frameRecord(_ body: ChunkSlice) throws(RFBFailure) {
        // Taken out of its property while it works, as in `frameBytes`.
        guard var working = framer else { return }
        framer = nil
        defer { framer = working }
        try working.consumeRecord(body, emit: { (item: FramedItem) throws(RFBFailure) in route(item) },
                                  extra: { (item: DialectItem) throws(RFBFailure) in routeDialect(item) })
    }

    private func frameBytes(_ bytes: ChunkSlice) throws(RFBFailure) {
        // The framer is taken out of its property while it works. `route`
        // runs meanwhile, and code it can reach sets that property. Swift
        // ends the process when a property is set while a call is changing
        // it, and an optimised build was seen to claim the property for such
        // code although the code never ran.
        guard var working = framer else { return }
        framer = nil
        defer { framer = working }
        try working.consume(bytes) { (item: FramedItem) throws(RFBFailure) in route(item) }
    }

    /// Hands an item to the decoder and asks for what the moment asks for.
    /// Called while the framer works, when `framer` is nil.
    private func route(_ item: FramedItem) {
        switch item {
        case .resize(let new, _):
            // Requests name the framebuffer as it is from here on.
            size = new
            carryOut(session.framed(.framed(item), context))
        case .cutText:
            carryOut(session.framed(.framed(item), context))
        default:
            break
        }
        push(item)
        switch item {
        case .updateBegin:
            pictureInUpdate = false
            // The next request goes out at the header, before a rectangle
            // has been read, or to a Mac at the update's end (rfb.md 13.3).
            perform(flow.updateHeaderArrived(now: options.clock()))
        case .rectBegin(let header, _):
            if !pictureInUpdate {
                pictureInUpdate = true
                carryOut(session.pictureBegan(context))
            }
            // While the picture a request for everything asked for has not
            // come, every pixel rectangle counts towards it (rfb.md 13.3).
            perform(flow.rectangleArrived(area: header.width * header.height, now: options.clock()))
        case .updateEnd:
            perform(flow.updateEnded(now: options.clock()))
        default:
            break
        }
    }

    /// A dialect's item: the session driver's alone, for now.
    private func routeDialect(_ item: DialectItem) {
        carryOut(session.framed(.dialect(item), context))
    }

    /// The pixels a request names: the framebuffer as it is now, or the part
    /// of it a test asks for.
    private var requestedArea: Int {
        guard let region = options.requestRegion else { return size.width * size.height }
        let width = min(region.x + region.width, size.width) - max(region.x, 0)
        let height = min(region.y + region.height, size.height) - max(region.y, 0)
        return max(0, width) * max(0, height)
    }

    private func push(_ item: FramedItem) {
        guard let decoder else { return }
        if inbox.push(item) { decoder.scheduleDrain() }
    }

    private func push(lane item: LaneItem) {
        guard let decoder else { return }
        if inbox.push(lane: item) { decoder.scheduleDrain() }
    }

    /// The frame sink's end call for one update has returned. With pixels in
    /// it the session hears of it (docs/protocol/ard.md 29.5).
    func updateWasShown(hasPixels: Bool) {
        guard phase == .running else { return }
        perform(flow.updateFinished(now: options.clock()))
        if hasPixels { carryOut(session.pictureShown(context)) }
        write()
    }

    private func perform(_ actions: [FlowController.Action]) {
        for action in actions {
            switch action {
            case .request(let incremental):
                // Exactly the framebuffer as it is now, or the area a test
                // asks for.
                let area = options.requestRegion ?? PixelRect(x: 0, y: 0, width: size.width, height: size.height)
                append(ClientMessage.framebufferUpdateRequest(
                    incremental: incremental, x: UInt16(clamping: area.x), y: UInt16(clamping: area.y),
                    width: UInt16(clamping: area.width), height: UInt16(clamping: area.height)))
            case .wake(let nanoseconds):
                wake(after: nanoseconds)
            case .enableContinuous, .disableContinuous:
                // Only a fence and the announcement lead here, and the
                // framer lets neither through: the client does not list
                // them.
                fail(.internalError)
            }
        }
    }

    /// A wake-up that is armed and comes no later will do: the flow
    /// controller asks again if it finds that it was woken too early. One
    /// that comes later stays armed beside the new one, since the wait for
    /// a silent host is long and the wait for the next request is short. A
    /// millisecond later counts as no later: the controller asks for the
    /// same moment again after every wake-up, by another clock, and would
    /// arm one more each time.
    private func wake(after nanoseconds: UInt64) {
        let due = DispatchTime.now() + .nanoseconds(Int(clamping: nanoseconds))
        guard !wakeUps.contains(where: { $0 <= due + .milliseconds(1) }) else { return }
        wakeUps.append(due)
        queue.asyncAfter(deadline: due) { [weak self] in
            self?.assumeIsolated { $0.wokeUp(due) }
        }
    }

    private func wokeUp(_ due: DispatchTime) {
        wakeUps.removeAll { $0 == due }
        guard phase == .running else { return }
        perform(flow.timerFired(now: options.clock()))
        write()
    }

    // MARK: Writing

    /// One call of the owner's, as whole messages: one message for a key,
    /// a pointer event or clipboard text, or the wheel's steps one by one.
    /// Dropped unless the session is up.
    ///
    /// On a link that cannot keep up, positions nobody will see any more are
    /// not worth sending: while a move still waits here as the last message,
    /// the next move takes its place (rfb.md 5.7). A move is a PointerEvent,
    /// sent alone, with the buttons of the one before it. A press, a release,
    /// a wheel step and a key always go out, each in its place.
    func send(_ messages: [[UInt8]]) {
        guard phase == .running, messages.contains(where: { !$0.isEmpty }) else { return }
        // Before the event, in the same piece: the picture that the event
        // brings then finds a request (rfb.md 13.4).
        perform(flow.inputSent(now: options.clock()))
        if messages.count == 1, let message = messages.first,
           message.count == RFBNumbers.MessageLength.pointerEvent,
           message[0] == RFBNumbers.ClientMessageType.pointerEvent {
            let isMove = message[1] == lastMask
            lastMask = message[1]
            if isMove, let last = lastMove {
                waiting[last].bytes = message
            } else {
                append(message)
                lastMove = isMove ? waiting.count - 1 : nil
            }
        } else {
            // The wheel's events leave the buttons as they were.
            for message in messages where !message.isEmpty { append(message) }
        }
        write()
    }

    /// One whole message, as `send` of a list that holds it alone.
    func send(_ message: [UInt8]) {
        send([message])
    }

    /// Adds one whole message behind everything that waits. It leaves with
    /// the next `write`; with `alone`, in a piece that holds it and nothing
    /// else, after everything before it has gone.
    private func append(_ message: [UInt8], alone: Bool = false) {
        waiting.append(Outgoing(bytes: message, isAlone: alone, isSealed: records != nil))
        waitingBytes += message.count
        lastMove = nil
    }

    /// The same for a message that may only travel in a record.
    private func append(secret message: SecretBytes) {
        guard records != nil else { return fail(.internalError) }
        waiting.append(Outgoing(bytes: [], isAlone: false, isSealed: true, secret: message))
        waitingBytes += message.count
        lastMove = nil
    }

    /// Gives the stream everything that waits, in one piece, unless an
    /// earlier piece is still on its way: so a burst becomes one write, and
    /// a message is never cut by another. A message that goes alone ends
    /// the piece before it and is a piece of its own.
    private func write() {
        switch phase {
        case .handshake, .running: break
        case .idle, .connecting, .closing, .closed: return
        }
        // rfb.md 19, row 29: a host that never reads must not make this
        // grow without end.
        guard inFlight + waitingBytes <= limits.outputPendingBytes else { return fail(.notReading) }
        guard inFlight == 0, !waiting.isEmpty else { return }
        var bytes = Data()
        var taken = 0
        var plain = 0
        repeat {
            let message = waiting[taken]
            if message.isSealed {
                // Sealed now, in the order the stream takes them.
                guard let sealed = message.secret.map({ records?.seal($0) }) ?? records?.seal(message.bytes) else {
                    return fail(.internalError)
                }
                bytes.append(contentsOf: sealed)
            } else {
                bytes.append(contentsOf: message.bytes)
            }
            plain += message.count
            taken += 1
        } while !waiting[taken - 1].isAlone && taken < waiting.count && !waiting[taken].isAlone
        waiting.removeFirst(taken)
        waitingBytes -= plain
        if let last = lastMove, last >= taken { lastMove = last - taken } else { lastMove = nil }
        inFlight = bytes.count
        stream?.send(bytes)
    }
}

// MARK: What a test reads

extension RFBLink {
    /// Received bytes that something still refers to: now, and the most
    /// there ever were.
    nonisolated var bytesHeld: (now: Int, most: Int) { (ledger.retained, ledger.peak) }
    /// The most items that ever waited for the decoder.
    nonisolated var mostItemsWaiting: Int { inbox.peak }
    /// The one unit the framer puts together, if any: counted beside the
    /// bytes above.
    var bytesAssembling: Int { framer?.assemblingBytes ?? 0 }
    var hasStoppedReading: Bool { isReadingStopped }
    /// Bytes that wait for the stream to take the ones before them.
    var bytesWaitingToLeave: Int { waitingBytes }
}
