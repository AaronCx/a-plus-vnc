import CoreGraphics
import Foundation
import RemoteCore
import Synchronization

/// What one attempt at a connection is made of besides the stream: its
/// opening, the framer's dialect and the session driver.
package struct LinkParts: Sendable {
    package var makeOpening: RFBLink.OpeningFactory = RFBLink.plainOpening
    package var dialect: FramerDialect = .plain
    package var makeSession: RFBLink.SessionFactory = RFBLink.plainSession
    /// The password of the owner's answer is copied in its composed form
    /// (Unicode's canonical composition), for a protocol that stretches its
    /// bytes (docs/protocol/ard.md 5.7).
    package var composesPassword = false

    package init(makeOpening: @escaping RFBLink.OpeningFactory = RFBLink.plainOpening, dialect: FramerDialect = .plain,
                 makeSession: @escaping RFBLink.SessionFactory = RFBLink.plainSession, composesPassword: Bool = false) {
        self.makeOpening = makeOpening
        self.dialect = dialect
        self.makeSession = makeSession
        self.composesPassword = composesPassword
    }

    /// RFB's.
    static let plain = LinkParts()
}

/// Decides, when an attempt has failed, whether another one is made.
@MainActor
package protocol AttemptPolicy: AnyObject {
    /// The attempt in hand ended with `failure`; `wasConnected` says that
    /// the owner had heard `.connected` from this backend.
    func next(after failure: RFBFailure, wasConnected: Bool) -> AttemptDecision
    /// The host of the attempt in hand proved itself (`.hostProved`), before
    /// anything that ends that attempt is heard.
    func hostProved(publicKeyDigest: [UInt8])
}

extension AttemptPolicy {
    package func hostProved(publicKeyDigest: [UInt8]) {}
}

/// What an `AttemptPolicy` decided.
package enum AttemptDecision {
    /// A new connection with these parts. `mode` is told to the owner
    /// before it begins. `keepsPicture`: the frame sink is given the new
    /// connection in place of the old one, with no `detach` between, so what
    /// it shows stays until the new one has a picture, also through the tries
    /// of a host that closes before it answers (docs/protocol/ard.md 29.5).
    /// `afterMilliseconds`: a pause before the connection is made.
    case attempt(LinkParts, mode: RemoteSessionMode?, keepsPicture: Bool = false, afterMilliseconds: Int = 0)
    /// The end, with this error.
    case end(RemoteBackendError)
}

/// The machinery of a backend built on `RFBLink`: its stages, the delivery
/// and the link of the attempt in hand, input, events and credential
/// tickets. The public backend types wrap one and add nothing but their
/// own construction.
///
/// Two hooks are nil or everything for PlusRFB: an `AttemptPolicy`, asked
/// when a link ends with a failure, and the capabilities a backend may
/// grant at most, which every grant of every attempt is masked with. The
/// owner hears no `.disconnected` between attempts; the first attempt after
/// `.connected` is reported as `.connecting`, and the one that comes up as
/// `.connected` again.
///
/// Before the policy, and for a backend without one, comes a host that
/// closes before it answers: the same attempt is made again after each of
/// `RFBLimits.greetingWaits`, within `RFBLimits.greetingTrySeconds`
/// (docs/protocol/rfb.md 19, row 37). The policy hears of it only when the
/// waits or the time are used up.
///
/// And no connection to a Mac begins right after a session with it has
/// ended, whoever had that session (rfb.md 19, row 38).
@MainActor
package final class BackendCore {
    private enum Stage {
        /// `connect()` has not been called.
        case new
        case open
        /// `disconnect()` was called.
        case closing
        /// The final state was delivered.
        case over
    }

    /// The backend the owner holds, named in every delegate call.
    package weak var owner: (any RemoteDesktopBackend)?
    package weak var delegate: (any RemoteDesktopBackendDelegate)?
    package private(set) var capabilities: RemoteBackendCapabilities
    package var frameSink: (any RemoteFrameSink)?
    package var statsSink: (any RemoteStatsSink)?

    private let configuration: PlusRFBConfiguration
    private let options: RFBOptions
    private let makeStream: RFBLink.StreamFactory
    private let firstParts: LinkParts
    private let policy: (any AttemptPolicy)?
    private let allowed: RemoteBackendCapabilities
    /// Told to the owner before the first attempt begins.
    private let firstMode: RemoteSessionMode?
    /// What the attempt in hand was made of.
    private var parts: LinkParts
    /// The frame sink keeps what an earlier attempt has shown.
    private var keepsPicture = false

    private var stage = Stage.new
    /// What the attempt in hand was begun with. Nil before `connect()`.
    private var delivery: Delivery?
    /// Nil before `connect()` and once the connection is over.
    private(set) var link: RFBLink?
    /// Counts attempts; events of an earlier one are not heard.
    private var attempt = 0
    /// The owner has heard `.connected`.
    private var hasConnected = false
    /// The attempt in hand has reported `.connected`: input goes to its
    /// link from then on, and never before (the interface's promise; a
    /// session whose start changes the framebuffer's size, as Apple's does,
    /// docs/protocol/ard.md 17.3, would place an earlier click wrongly).
    private var acceptsInput = false
    /// The sink that has this connection as its source, and the source it
    /// was given: that of `delivery`, or of the attempt before it while the
    /// next one keeps its picture.
    private var attached: (sink: any RemoteFrameSink, source: FrameSource)?
    /// The session's kind as the owner was last told it, without the notice
    /// that a host is tried again. Nil while nothing was said.
    private var mode: RemoteSessionMode?
    /// How often the attempt in hand was tried again because the host
    /// closed before it answered (rfb.md 19, row 37).
    private var greetingTries = 0
    /// When the first of these tries began, by the options' clock.
    private var greetingTriesBeganAt: UInt64 = 0
    /// Between two such tries, in a pause of the policy's, or while a Mac has
    /// its rest: there is no link.
    private var isWaiting = false
    /// A Mac has taken our login, or a session with it is up, and the end
    /// has not been noted.
    private var hasMacSession = false
    /// The owner's last mode says that the host is tried again.
    private var saysTryingAgain = false
    private var input: InputEncoder

    package init(configuration: PlusRFBConfiguration, options: RFBOptions, makeStream: @escaping RFBLink.StreamFactory,
                 parts: LinkParts = .plain, policy: (any AttemptPolicy)? = nil, allowed: RemoteBackendCapabilities,
                 firstMode: RemoteSessionMode? = nil) {
        self.firstMode = firstMode
        self.configuration = configuration
        self.options = options
        self.makeStream = makeStream
        firstParts = parts
        self.parts = parts
        self.policy = policy
        self.allowed = allowed
        capabilities = allowed.intersection(.updateStatistics)
        input = InputEncoder(limits: options.limits)
    }

    deinit {
        // Let go without a `disconnect()`: the two lanes must not live on.
        if hasMacSession { MacSessions.ended(with: configuration, at: options.clock()) }
        delivery?.stop.set()
        link?.post { $0.stop() }
    }

    // MARK: The connection

    package func connect() {
        guard stage == .new else { return }
        stage = .open
        start(firstParts, mode: firstMode, tellsConnecting: true)
    }

    /// Begins an attempt and tells the owner what it is, both at once, but
    /// the connection is made after the pause, and after a Mac's rest.
    private func start(_ parts: LinkParts, mode: RemoteSessionMode?, tellsConnecting: Bool, pause: Int = 0) {
        let waits = pause > 0 || macsRest > 0
        if waits {
            link = nil
            attempt += 1
        }
        let delivery = waits ? makeDelivery() : begin(parts)
        if let mode { delivery.post(.mode(mode)) }
        if tellsConnecting { delivery.post(.state(.connecting)) }
        if pause > 0 {
            wait(milliseconds: pause) { $0.beginAfterTheRest(parts) }
        } else if waits {
            beginAfterTheRest(parts)
        } else {
            link?.post { $0.start() }
        }
    }

    /// Milliseconds the Mac at this address is still to be left alone.
    private var macsRest: Int {
        MacSessions.rest(before: configuration, at: options.clock(), of: options.limits.macRestMilliseconds)
    }

    /// Asks again when the rest is over: another backend's session may have
    /// ended meanwhile.
    private func beginAfterTheRest(_ parts: LinkParts) {
        let rest = macsRest
        guard rest > 0 else {
            _ = begin(parts)
            link?.post { $0.start() }
            return
        }
        wait(milliseconds: rest) { $0.beginAfterTheRest(parts) }
    }

    /// Calls `body` later, unless the owner has closed or let go by then.
    private func wait(milliseconds: Int, then body: @escaping @MainActor (BackendCore) -> Void) {
        isWaiting = true
        let attempt = self.attempt
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(milliseconds)) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isWaiting, attempt == self.attempt else { return }
                self.isWaiting = false
                body(self)
            }
        }
    }

    /// The Mac has let us in. The owner may have closed before that was
    /// heard; then the session is over already.
    private func macSessionBegan() {
        hasMacSession = true
        if stage != .open { noteTheEnd() }
    }

    /// The session in hand is over, by whichever side.
    private func noteTheEnd() {
        guard hasMacSession else { return }
        hasMacSession = false
        MacSessions.ended(with: configuration, at: options.clock())
    }

    /// A new delivery and a new link for one attempt, the frame sink
    /// attached to its source.
    private func begin(_ parts: LinkParts) -> Delivery {
        attempt += 1
        self.parts = parts
        if greetingTries == 0 { greetingTriesBeganAt = options.clock() }
        let delivery = makeDelivery()
        if let sink = delivery.frameSink {
            sink.attach(source: delivery.source)
            attached = (sink, delivery.source)
        }
        link = RFBLink(configuration: configuration, options: options, delivery: delivery, makeStream: makeStream,
                       makeOpening: parts.makeOpening, dialect: parts.dialect, makeSession: parts.makeSession)
        return delivery
    }

    package func disconnect() {
        switch stage {
        case .new:
            // Nothing to close. The final state is reported all the same,
            // and this object connects no more.
            stage = .closing
            makeDelivery().post(.state(.disconnected(nil)))
        case .open where isWaiting:
            // No link is there to report the end.
            stage = .closing
            isWaiting = false
            attempt += 1
            detach()
            let delivery = makeDelivery()
            delivery.post(.state(.disconnecting))
            delivery.post(.state(.disconnected(nil)))
        case .open:
            stage = .closing
            noteTheEnd()
            // The flag first: from here the decoding thread starts no call,
            // so at most the one under way can still reach the sink.
            delivery?.stop.set()
            detach()
            delivery?.post(.state(.disconnecting))
            link?.post { $0.stop() }
        case .closing:
            break
        case .over:
            // It ended by itself, and the sink was not told. The decoding
            // thread may still be at work on what had arrived.
            delivery?.stop.set()
            detach()
        }
    }

    private func makeDelivery() -> Delivery {
        let attempt = self.attempt
        let delivery = Delivery(frameSink: frameSink, statsSink: statsSink, keepsPicture: keepsPicture) {
            [weak self] event in
            // The main queue keeps the order of each lane's events.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.receive(event, attempt: attempt) }
            }
        }
        self.delivery = delivery
        return delivery
    }

    private func detach() {
        guard let (sink, source) = attached else { return }
        attached = nil
        sink.detach(source: source)
    }

    // MARK: Input

    /// Input counts only while the attempt in hand has reported
    /// `.connected`. What comes at another time is not even encoded: the
    /// encoder keeps the buttons of the last call, and the host has not seen
    /// a press that was dropped.
    private var takesInput: Bool { stage == .open && acceptsInput }

    package func key(_ keysym: RemoteKeysym, down: Bool) {
        guard takesInput else { return }
        send([input.key(keysym, down: down)])
    }

    package func pointer(x: Int, y: Int, buttons: RemotePointerButtons) {
        guard takesInput else { return }
        send([input.pointer(x: x, y: y, buttons: buttons)])
    }

    package func scroll(x: Int, y: Int, dx: Int, dy: Int) {
        guard takesInput else { return }
        // One message each: the same bytes as `scroll`, in the same order.
        send(input.scrollMessages(x: x, y: y, dx: dx, dy: dy))
    }

    /// False without `.displayChoice`, and before `.connected`; true when
    /// the request went to the session, which sends it (ard.md 17.2).
    package func chooseDisplay(_ id: UInt32?) -> Bool {
        guard takesInput, capabilities.contains(.displayChoice), let link else { return false }
        link.post { $0.ownerRequested(.display(id)) }
        return true
    }

    /// False before `.connected`. True says no more than that the session has
    /// been asked, which sends the request if its protocol has one (ard.md
    /// 18.5).
    package func askForDisplay(_ size: RemotePixelSize) -> Bool {
        guard takesInput, let link else { return false }
        link.post { $0.ownerRequested(.displaySize(size)) }
        return true
    }

    /// False as well for a text of more than 1 MiB in the protocol's
    /// Latin-1. A character Latin-1 does not have arrives as a question
    /// mark.
    package func sendClipboard(_ text: String) -> Bool {
        guard stage == .open, capabilities.contains(.clipboardSend),
              let bytes = CutText.latin1(text, limit: options.limits.clientCutTextBytes),
              let message = ClientMessage.clientCutText(latin1: bytes) else { return false }
        send([message])
        return true
    }

    /// One call's whole messages. Dropped unless the attempt in hand has
    /// reported `.connected`, and by the link unless the session is up.
    private func send(_ messages: [[UInt8]]) {
        guard takesInput, messages.contains(where: { !$0.isEmpty }) else { return }
        link?.post { $0.send(messages) }
    }

    // MARK: Events

    private func receive(_ event: BackendEvent, attempt: Int) {
        // An attempt that was replaced has nothing more to say.
        guard attempt == self.attempt else { return }
        // The two lanes post on their own, and the decoding lane can still
        // be at work when the link has ended. The final state is the last
        // event of a connection, so nothing passes after it.
        guard stage != .over else { return }
        if case .state(let state) = event { return move(to: state) }
        if case .ended(let failure) = event { return ended(failure) }
        // Kept also when the owner has just closed: what was proved stays
        // proved.
        if case .hostProved(let digest) = event {
            macSessionBegan()
            return policy?.hostProved(publicKeyDigest: digest) ?? ()
        }
        if case .established(_, isAppleHost: true) = event { macSessionBegan() }
        // The owner has closed the connection: what it was about to say no
        // longer matters.
        guard stage == .open else { return }
        guard let owner else { return }
        switch event {
        case .state, .ended, .hostProved:
            break
        case .credentialNeeded(let request, let ticket):
            ask(request, ticket: ticket, owner: owner)
        case .framebufferSize(let size):
            resized(to: size, owner: owner)
        case .sizeWaiting:
            // The handshake's size was posted before anything that could
            // put a newer one here, so this one is newer.
            guard let size = delivery?.size.take() else { return }
            resized(to: size, owner: owner)
        case .established(let granted, let isAppleHost):
            input.isAppleHost = isAppleHost
            capabilities = granted.intersection(allowed)
        case .cursorWaiting:
            switch delivery?.cursor.take() {
            case .empty:
                delegate?.backend(owner, didUpdateCursorShape: nil, hotspot: .zero)
            case .pixels(let shape):
                // A shape the system makes no image of is left out: nil
                // would say that the host shows no pointer.
                guard let image = shape.makeImage() else { return }
                delegate?.backend(owner, didUpdateCursorShape: image,
                                  hotspot: CGPoint(x: shape.hotspotX, y: shape.hotspotY))
            case nil:
                break
            }
        case .clipboardWaiting:
            // Only while the backend may receive it.
            guard let text = delivery?.clipboard.take(), capabilities.contains(.clipboardReceive) else { return }
            delegate?.backend(owner, didReceiveClipboard: text)
        case .pointerWaiting:
            guard let position = delivery?.pointer.take() else { return }
            delegate?.backend(owner, didMovePointerTo: CGPoint(x: position.x, y: position.y))
        case .pointerSpace(let space):
            input.pointerSpace = space
        case .mode(let mode):
            self.mode = mode
            saysTryingAgain = false
            delegate?.backend(owner, didChangeMode: mode)
        case .displays(let displays, let current):
            delegate?.backend(owner, didUpdateDisplays: displays, current: current)
        }
    }

    /// The link of the attempt in hand has ended: the same again, another
    /// attempt, or the end of the connection.
    private func ended(_ failure: RFBFailure?) {
        noteTheEnd()
        if failure == .closedUnanswered, stage == .open, let wait = nextGreetingWait {
            return tryAgain(after: wait)
        }
        if let failure, stage == .open, let policy {
            switch policy.next(after: failure, wasConnected: hasConnected) {
            case .attempt(let parts, let mode, let keepsPicture, let pause):
                return retry(parts, mode: mode, keepsPicture: keepsPicture, pause: pause)
            case .end(let error):
                return move(to: .disconnected(error))
            }
        }
        // What the owner has asked for is no error, also when a failure was
        // on its way as it asked.
        let error = stage == .closing ? nil : failure?.backendError(host: configuration.host, port: configuration.port)
        move(to: .disconnected(error))
    }

    /// The wait before the next try of a host that closed before it
    /// answered, in milliseconds. Nil when there is none: every wait was
    /// used, or the try would begin too late.
    private var nextGreetingWait: Int? {
        let limits = options.limits
        guard greetingTries < limits.greetingWaits.count else { return nil }
        let wait = limits.greetingWaits[greetingTries]
        return mayTryAgain(in: wait) ? wait : nil
    }

    /// Whether a try that begins `wait` milliseconds from now is still
    /// within the time for them.
    private func mayTryAgain(in wait: Int) -> Bool {
        let now = options.clock()
        let passed = now > greetingTriesBeganAt ? now - greetingTriesBeganAt : 0
        let time = UInt64(max(0, options.limits.greetingTrySeconds)) * 1_000_000_000
        return passed + UInt64(max(0, wait)) * 1_000_000 <= time
    }

    /// The attempt in hand once more, `wait` milliseconds from now. Not an
    /// attempt of the policy's, which does not hear of it: the host has
    /// greeted at most, and was sent our version at most (rfb.md 19, row 37).
    private func tryAgain(after wait: Int) {
        letGoOfTheAttempt(keepsPicture: keepsPicture)
        link = nil
        greetingTries += 1
        self.wait(milliseconds: wait) { core in
            // An app that slept meanwhile wakes long after the wait.
            guard core.mayTryAgain(in: 0) else { return core.ended(.closedUnanswered) }
            core.beginAfterTheRest(core.parts)
        }
        // Last: the owner may disconnect inside the call.
        saysTryingAgain = true
        guard let owner else { return }
        var told = spokenMode
        told.notice = "\(told.name): the host closed the connection before it answered; trying again"
        delegate?.backend(owner, didChangeMode: told)
    }

    /// The session's kind; a client that never names it runs plain VNC.
    private var spokenMode: RemoteSessionMode { mode ?? RemoteSessionMode(name: "VNC", isEncrypted: false, notice: nil) }

    private func retry(_ parts: LinkParts, mode: RemoteSessionMode?, keepsPicture: Bool, pause: Int) {
        // Of several attempts in a row the owner hears once, and one that did
        // not come up leaves to the next what it was given to keep.
        let wasUp = acceptsInput
        let keepsPicture = keepsPicture || self.keepsPicture && !wasUp
        self.keepsPicture = keepsPicture
        letGoOfTheAttempt(keepsPicture: keepsPicture)
        greetingTries = 0
        start(parts, mode: mode, tellsConnecting: wasUp, pause: pause)
    }

    /// The attempt that ended lets go of the sink before the next one takes
    /// it, unless its picture is to stay, and leaves nothing of its own
    /// behind.
    private func letGoOfTheAttempt(keepsPicture: Bool) {
        delivery?.stop.set()
        if !keepsPicture { detach() }
        capabilities = allowed.intersection(.updateStatistics)
        // The next attempt says again where input goes.
        acceptsInput = false
        input.pointerSpace = nil
        input.forgetHeldButtons()
    }

    private func resized(to size: RemotePixelSize, owner: any RemoteDesktopBackend) {
        input.framebufferSize = size
        delegate?.backend(owner, didChangeFramebufferSize: CGSize(width: size.width, height: size.height))
    }

    private func move(to state: RemoteConnectionState) {
        switch state {
        case .connecting where stage == .closing, .connected where stage == .closing:
            // Posted before `disconnect()`, or it came up as it was being
            // closed: after `disconnect()` only the closing states arrive.
            return
        case .disconnected:
            stage = .over
            link = nil
            capabilities = allowed.intersection(.updateStatistics)
        case .connected:
            hasConnected = true
            acceptsInput = true
        case .connecting, .disconnecting:
            acceptsInput = false
        }
        guard let owner else { return }
        if state == .connected, saysTryingAgain {
            saysTryingAgain = false
            delegate?.backend(owner, didChangeMode: spokenMode)
            // The owner may have closed inside that call.
            guard stage == .open else { return }
        }
        delegate?.backend(owner, didChangeState: state)
    }

    /// The credential with its password in Unicode's canonical composition.
    /// It makes one more string, which nobody can wipe.
    private static func composed(_ credential: RemoteCredential) -> RemoteCredential {
        switch credential {
        case .password(let password):
            return .password(password.precomposedStringWithCanonicalMapping)
        case .usernamePassword(let username, let password):
            return .usernamePassword(username: username, password: password.precomposedStringWithCanonicalMapping)
        }
    }

    /// Asks the owner, and passes the answer to the link as buffers that can
    /// be wiped. Only the first answer counts: the link has closed the ticket
    /// when a second one arrives, and wipes it. With nobody to ask there is
    /// no answer.
    private func ask(_ request: RemoteCredentialRequest, ticket: Int, owner: any RemoteDesktopBackend) {
        guard let delegate else {
            link?.post { $0.credentialArrived(nil, ticket: ticket) }
            return
        }
        let composes = parts.composesPassword
        delegate.backend(owner, didRequest: request) { [weak link] credential in
            // The connection may be over by now; the owner can keep this
            // closure for as long as it likes.
            guard let link else { return }
            let bytes = credential.map { CredentialBytes(composes ? Self.composed($0) : $0) }
            link.post { $0.credentialArrived(bytes, ticket: ticket) }
        }
    }
}

/// When the last session with each Mac ended, for the whole process: the
/// next connection may be another backend's (rfb.md 19, row 38, for
/// ard.md 33.10). One time for each address that a session was held with.
private enum MacSessions {
    private static let ends = Mutex<[String: UInt64]>([:])

    private static func key(_ configuration: PlusRFBConfiguration) -> String {
        "\(configuration.port) \(configuration.host.lowercased())"
    }

    static func ended(with configuration: PlusRFBConfiguration, at time: UInt64) {
        ends.withLock { $0[key(configuration)] = time }
    }

    /// What is left of the rest, in milliseconds. A clock that went back
    /// leaves nothing.
    static func rest(before configuration: PlusRFBConfiguration, at now: UInt64, of milliseconds: Int) -> Int {
        guard let end = ends.withLock({ $0[key(configuration)] }), now >= end else { return 0 }
        let passed = (now - end) / 1_000_000
        return passed < UInt64(max(0, milliseconds)) ? milliseconds - Int(passed) : 0
    }
}
