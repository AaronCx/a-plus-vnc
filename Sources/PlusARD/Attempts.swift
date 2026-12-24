import Foundation
import PlusRFB
import RemoteCore
import Synchronization

/// How far an attempt's login has got, for the policy to decide by
/// afterwards, also when the failure does not say it: the Mac's list (design
/// 3.2: an offer only when the last one had type 30 or 1, or none was read),
/// and whether our proof has gone out.
final class LoginSeen: Sendable {
    private let content = Mutex<(types: [UInt8]?, progress: LoginProgress)>((nil, .nothingSent))

    var offered: [UInt8]? { content.withLock { $0.types } }
    var progress: LoginProgress { content.withLock { $0.progress } }

    func saw(_ list: [UInt8]) { content.withLock { $0.types = list } }
    func got(to progress: LoginProgress) { content.withLock { $0.progress = progress } }
}

/// PlusARD's attempt policy (design 3.2 and 4.12): which login comes first,
/// what follows each way an attempt can end, the retry offer, and the host
/// record. An encrypted attempt runs Standard mode, or the basic session
/// when the pin says `.standardBasic`.
///
/// Its rules, each a row of the design's table: a refusal is never tried
/// again under another login; plain VNC starts by itself only on a host
/// that has never proved itself and only before our proof has gone out; a
/// proved host gets a sentence and, where `ard.md` 29.2 allows it, the
/// offer; nothing is offered after our proof went out without a right
/// proof from the Mac, with an authentication failure, or after too many
/// rounds; one backend makes at most three logins, at most one of them not
/// type 33. Two kinds do not count: one for a display that turns, and one
/// behind video that had worked (29.5, row 99), which has a minute of video
/// in front of it.
@MainActor
final class ARDAttempts: AttemptPolicy {
    enum Kind: Equatable {
        case encrypted
        /// Plain VNC in PlusRFB, with this security order.
        case plain([UInt8])
    }

    static let maximumLogins = 3

    let configuration: PlusARDConfiguration
    private(set) var hostRecord: PlusARDConfiguration.HostRecord
    var onHostRecordChange: (@MainActor (PlusARDConfiguration.HostRecord) -> Void)?
    private let limits: ARDLimits
    /// The options' limits, which the opening, the framer and the decoder
    /// use too.
    private let rfbLimits: RFBLimits
    private let mediaTools: MediaTools
    /// The options' clock.
    private let clock: @Sendable () -> UInt64
    /// What one Standard session leaves for the next.
    let memory: SessionMemory
    /// Where the owner puts the buffer for the sound, for every connection.
    let sound = SoundOutlet()
    private(set) var current: Kind
    private(set) var logins = 1
    private var retried = false
    private var plainTaken = false
    /// A right proof came in this backend's life.
    private var provedHere = false
    /// ... and in the attempt in hand.
    private var provedThisAttempt = false
    /// Video has ended, or the display turns, and no connection has had a
    /// picture since: for so long, in nanoseconds, one that does not reach the
    /// Mac, or that the network breaks, is made again (29.5, row 98).
    private(set) var wayBackLeft: UInt64?
    /// When that was looked at last, and how often there was a way back.
    private var wayBackSeen: UInt64 = 0
    private var waysBack = 0
    private(set) var seen = LoginSeen()

    init(configuration: PlusARDConfiguration, limits: ARDLimits, options: RFBOptions,
         mediaTools: MediaTools = MediaTools()) {
        self.configuration = configuration
        self.mediaTools = mediaTools
        clock = options.clock
        memory = SessionMemory(displaySize: configuration.displaySize)
        hostRecord = configuration.hostRecord
        self.limits = limits
        rfbLimits = options.limits
        current = configuration.mode == .vnc ? .plain([ARDNumbers.LoginType.none, ARDNumbers.LoginType.accountLogin])
            : .encrypted
        if case .plain = current { plainTaken = true }
    }

    /// The basic session was taken as the way back (design 4.12), at most
    /// once per backend.
    private var basicTaken = false

    /// An encrypted attempt runs the basic session.
    private var isBasic: Bool { configuration.mode == .standardBasic || basicTaken }

    var isProved: Bool { hostRecord.hasProvedAccount || provedHere }

    /// The new host's column of the table applies: the host has never
    /// proved itself, and the setting does not make every step the
    /// person's (`.never`).
    private var newHostColumn: Bool {
        !isProved && configuration.unencryptedFallback == .ifNeverProved
    }

    /// Plain VNC may start by itself: the new host's column, and no pin to
    /// an encrypted session.
    private var mayFallBack: Bool {
        newHostColumn && configuration.mode == .automatic
    }

    // MARK: The parts of an attempt

    /// The first attempt's parts and its mode line.
    func first() -> (LinkParts, RemoteSessionMode) {
        (parts(current), mode(current, notice: nil))
    }

    private func parts(_ kind: Kind) -> LinkParts {
        switch kind {
        case .encrypted:
            seen = LoginSeen()
            let seen = self.seen
            let limits = self.limits
            let rfbLimits = self.rfbLimits
            let saved = hostRecord.publicKeyDigest
            let keyChanged = mode(.encrypted, notice: "This Mac's key has changed")
            let basic = isBasic
            let quality = configuration.quality
            let clipboard = configuration.clipboard
            // Video, unless it has failed in this backend before. The first
            // list says nothing of it: the director sends another one with its
            // first offer (29.5).
            let memory = self.memory
            let sound = self.sound
            let tools = mediaTools
            let isVideoWanted = !basic && configuration.highPerformance && memory.now.offersVideo
            let proposals = isVideoWanted ? configuration.mediaProposals ?? tools.propose() : nil
            let encodings = basic ? ARDNumbers.basicEncodings : ARDNumbers.standardEncodings
            var dialect = StandardDialect.make(limits: limits, rfbLimits: rfbLimits, clipboard: configuration.clipboard)
            var makeSession: RFBLink.SessionFactory = {
                StandardSession(limits: limits, rfbLimits: rfbLimits, quality: quality, clipboard: clipboard,
                                memory: memory,
                                director: isVideoWanted ? MediaDirector(proposals: proposals, tools: tools, memory: memory,
                                                                        sound: sound, limits: limits,
                                                                        rfbLimits: rfbLimits) : nil)
            }
            if basic {
                dialect = BasicSession.dialect(limits)
                makeSession = { BasicSession(limits: limits) }
            }
            return LinkParts(makeOpening: { options in
                let random = options.random
                return AppleOpening(settings: AppleOpening.Settings(
                    limits: limits, rfbLimits: options.limits, encodings: encodings, random: random,
                    makeRecords: { keys in AppleRecords(keys: keys, limits: limits, random: random) },
                    seen: seen, savedKeyDigest: saved, modeIfKeyChanged: keyChanged))
            }, dialect: dialect, makeSession: makeSession, composesPassword: true)
        case .plain(let order):
            return LinkParts(makeOpening: { options in
                var options = options
                options.securityOrder = order
                return PlainOpening(options: options)
            })
        }
    }

    private func mode(_ kind: Kind, notice: String?) -> RemoteSessionMode {
        switch kind {
        case .encrypted:
            return RemoteSessionMode(name: isBasic ? "Standard (basic)" : "Standard", isEncrypted: true, notice: notice,
                                     videoFailure: memory.now.videoFailure)
        case .plain:
            return RemoteSessionMode(name: "VNC", isEncrypted: false, notice: notice)
        }
    }

    // MARK: AttemptPolicy

    func hostProved(publicKeyDigest: [UInt8]) {
        provedHere = true
        provedThisAttempt = true
        let record = PlusARDConfiguration.HostRecord(hasProvedAccount: true, publicKeyDigest: publicKeyDigest)
        guard record != hostRecord else { return }
        hostRecord = record
        onHostRecordChange?(record)
    }

    func next(after failure: RFBFailure, wasConnected: Bool) -> AttemptDecision {
        let proved = provedThisAttempt
        provedThisAttempt = false
        let host = configuration.host
        let port = configuration.port
        func end(_ error: RemoteBackendError) -> AttemptDecision { .end(error) }
        func end(_ failure: RFBFailure, offer: Bool = false) -> AttemptDecision {
            let error = failure.backendError(host: host, port: port)
            // Never with an authentication failure.
            return .end(RemoteBackendError(error.category, message: error.message,
                                           offersUnencryptedRetry: offer && error.category != .authentication))
        }
        func end(_ sentence: String, offer: Bool) -> AttemptDecision {
            .end(RemoteBackendError(.connection, message: sentence, offersUnencryptedRetry: offer))
        }
        // A plain VNC attempt ends the backend with its own sentence.
        guard case .encrypted = current else { return end(failure) }
        if memory.now.hasPicture { wayBackLeft = nil }
        wayBackGoesOn()
        if let wayBackLeft, isOutOfReach(failure) { return tryAgainAfterVideo(failure, within: wayBackLeft) }
        let listOffers = seen.offered.map { $0.contains(ARDNumbers.LoginType.accountLogin)
            || $0.contains(ARDNumbers.LoginType.none) } ?? true
        guard let ard = ARDFailure(failure) else {
            // Not one of the opening's or the records': the network, the
            // overall limit, or the session's framer. Without this attempt's
            // right proof there was no session that could have ended, whatever
            // the one before it was.
            guard proved else { return end(failure) }
            if case .handshakeTimeout = failure { return startedInVain(listOffers: listOffers) }
            return sessionEnded(failure, listOffers: listOffers)
        }
        switch ard.kind {
        case .notAMac:
            // Row 1.
            if mayFallBack { return plain([ARDNumbers.LoginType.none, ARDNumbers.LoginType.accountLogin],
                                          notice: "VNC, not encrypted: this computer did not answer as a Mac does; "
                                              + "your password may go to it") }
            return end(isProved ? ARDFailure.notAMacAnyMore : ard.message(host: host, port: port), offer: true)
        case .noSRP(let offered):
            // Rows 4 to 6.
            let thirty = offered.contains(ARDNumbers.LoginType.accountLogin)
            let none = offered.contains(ARDNumbers.LoginType.none)
            guard thirty || none else { return end(failure) }
            if mayFallBack { return plainAfterList(offered) }
            return end(isProved ? ARDFailure.betterSignInBefore : ard.message(host: host, port: port), offer: true)
        case .closedAfterKeyRequest where ard.progress < .proofSent:
            // Row 7: once more; after that as row 8.
            if !retried { return retry() }
            return mismatchBeforeProof(ard, listOffers: listOffers)
        case .silence where ard.progress < .proofSent:
            // Row 9.
            if newHostColumn, !retried { return retry() }
            if mayFallBack, let list = seen.offered, list.contains(where: { $0 == 30 || $0 == 1 }) {
                return plainAfterList(list)
            }
            return end(failure, offer: listOffers)
        case .mismatch where ard.progress < .proofSent, .system where ard.progress < .proofSent:
            // Row 8.
            return mismatchBeforeProof(ard, listOffers: listOffers)
        case .serverInit:
            // Row 17.
            return end(failure, offer: listOffers)
        case .clearPhase:
            return startedInVain(listOffers: listOffers)
        case .badRecord, .counterLimit, .secondKeyChange:
            // Rows 19 and 22.
            if wasConnected { return end(failure) }
            return startedInVain(listOffers: listOffers)
        case .noPicture, .session:
            return sessionEnded(failure, listOffers: listOffers)
        case .videoEnded(let reason):
            return afterVideo(reason)
        case .displayTurns:
            // The owner's doing and no login that failed, so it does not
            // count (ard.md 29.5). The size is in the memory. The Mac may be
            // busy with the end of the last session for longer than row 37
            // tries.
            beginWayBack()
            return .attempt(parts(.encrypted), mode: mode(.encrypted, notice: nil), keepsPicture: true)
        default:
            // Rows 2, 10 to 16 and the credential: refusals, too many
            // rounds, anything after our proof without a right proof from
            // the Mac. No other login, no offer.
            return end(failure)
        }
    }

    /// Rows 18 and 19: the Mac's proof was right, and its session did not
    /// begin, or not in time. Once more; after that the end, with the offer.
    private func startedInVain(listOffers: Bool) -> AttemptDecision {
        if !retried { return retry() }
        let error = ARDFailure(.serverInit("after a retry"), .hostProved).rfb
            .backendError(host: configuration.host, port: configuration.port)
        return .end(RemoteBackendError(error.category, message: error.message, offersUnencryptedRetry: listOffers))
    }

    /// Rows 20 and 21: the session itself ended. Standard's own end, for a
    /// reason of ard.md 10 to 18 and not the network's, takes the basic
    /// session once, still encrypted, unless the pin says otherwise (design
    /// 4.12). The basic session is the last encrypted step, so its end is
    /// the end, with the offer: an encrypted session cannot be had here
    /// (ard.md 29.3 step 2). The network's end has no offer, before
    /// `.connected` as after it (4.12).
    private func sessionEnded(_ failure: RFBFailure, listOffers: Bool) -> AttemptDecision {
        if Self.isConnectionLoss(failure) {
            return .end(failure.backendError(host: configuration.host, port: configuration.port))
        }
        if !isBasic, configuration.mode == .automatic, logins < Self.maximumLogins {
            basicTaken = true
            logins += 1
            return .attempt(parts(.encrypted), mode: mode(.encrypted, notice: "Standard (basic): this Mac sent "
                            + "something this app could not read"))
        }
        return .end(RemoteBackendError(.connection, message: "This Mac's encrypted session could not be kept going.",
                                       offersUnencryptedRetry: listOffers))
    }

    /// Video has ended, or has not come: Standard in a new connection (ard.md
    /// 29.5). It is a login like any other, unless the session may offer video
    /// again, because it had worked for long enough.
    private func afterVideo(_ reason: RemoteSessionMode.VideoFailure) -> AttemptDecision {
        if !memory.now.offersVideo {
            guard logins < Self.maximumLogins else {
                return .end(RemoteBackendError(.connection, message: "This Mac's encrypted session could not be kept "
                                               + "going.", offersUnencryptedRetry: false))
            }
            logins += 1
        }
        beginWayBack()
        return .attempt(parts(.encrypted), mode: mode(.encrypted, notice: reason.notice), keepsPicture: true)
    }

    private func beginWayBack() {
        memory.change { $0.hasPicture = false }
        wayBackLeft = UInt64(max(0, rfbLimits.silentPathSeconds)) * 1_000_000_000
        wayBackSeen = clock()
        waysBack += 1
        lookAgain(waysBack)
    }

    /// Time passes on the way back. Of a gap in which nobody looked only so much
    /// counts as for the waits of 29.4 (row 93): the system had stopped the app,
    /// and no try was made.
    func wayBackGoesOn() {
        guard let left = wayBackLeft else { return }
        let now = clock()
        let passed = now > wayBackSeen ? now - wayBackSeen : 0
        wayBackSeen = now
        wayBackLeft = left - min(left, passed, limits.unattendedGap)
    }

    /// Looks at the clock twice in the time that counts of a gap, for as long as
    /// this way back takes.
    private func lookAgain(_ number: Int) {
        let wait = Int(clamping: limits.unattendedGap / 2)
        DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(wait)) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, number == self.waysBack, self.wayBackLeft ?? 0 > 0, !self.memory.now.hasPicture else {
                    return
                }
                self.wayBackGoesOn()
                self.lookAgain(number)
            }
        }
    }

    /// The connection after video did not reach the Mac: once more after a
    /// pause, for as long as Standard mode would have outlived the gap in the
    /// network (29.5, row 98). The owner is told nothing, because nothing has
    /// changed since the first try. A try that has read the Mac's list has
    /// begun a login, however far it got, and the next one counts as one more.
    private func tryAgainAfterVideo(_ failure: RFBFailure, within left: UInt64) -> AttemptDecision {
        let counts = seen.offered != nil
        guard limits.videoReturnPause <= left, !counts || logins < Self.maximumLogins else {
            // The network's end, so without the offer (4.12).
            return .end(failure.backendError(host: configuration.host, port: configuration.port))
        }
        if counts { logins += 1 }
        return .attempt(parts(.encrypted), mode: nil, keepsPicture: true,
                        afterMilliseconds: Int(clamping: limits.videoReturnPause / 1_000_000))
    }

    /// Nothing a Mac has said to our login ended the attempt: it was not
    /// found, went away before its list, or fell silent before our proof,
    /// whichever limit found that out; or the network broke, at any point.
    /// Silence behind our proof is none of it: the Mac can be holding a refusal
    /// back (5.9).
    private func isOutOfReach(_ failure: RFBFailure) -> Bool {
        switch failure {
        case .transport, .closedUnanswered, .closedDuringHandshake(.version), .closedDuringHandshake(.security),
             .handshakeTimeout(.version), .handshakeTimeout(.security):
            return true
        case .handshakeTimeout(.credential):
            return seen.progress < .proofSent
        default:
            return ARDFailure(failure).map { $0.kind == .silence && $0.progress < .proofSent } ?? false
        }
    }

    /// Row 22: the connection closed, also before the greeting of the
    /// session that was to follow, a bad record, a second key change, the
    /// counter's limit.
    private static func isConnectionLoss(_ failure: RFBFailure) -> Bool {
        switch failure {
        case .transport, .closedUnanswered, .closedMidMessage, .notReading: return true
        case .host(let host):
            guard let ard = host.reason as? ARDFailure else { return false }
            switch ard.kind {
            case .badRecord, .counterLimit, .secondKeyChange: return true
            default: return false
            }
        default: return false
        }
    }

    /// Row 8: plain VNC by itself on a new host when the list had 30 or 1,
    /// else the end, with the offer on a proved host when the list had them.
    private func mismatchBeforeProof(_ ard: ARDFailure, listOffers: Bool) -> AttemptDecision {
        if mayFallBack, let list = seen.offered, list.contains(where: { $0 == 30 || $0 == 1 }) {
            return plainAfterList(list)
        }
        let sentence = "This Mac answered in a way this app does not understand."
        return .end(RemoteBackendError(.connection, message: sentence, offersUnencryptedRetry: listOffers))
    }

    /// Plain VNC with type 30 when the list had it, else type 1.
    private func plainAfterList(_ list: [UInt8]) -> AttemptDecision {
        if list.contains(ARDNumbers.LoginType.accountLogin) {
            return plain([ARDNumbers.LoginType.none, ARDNumbers.LoginType.accountLogin], notice: "VNC, not "
                + "encrypted: this Mac did not offer its encrypted sign-in; the password went to a computer that "
                + "has not proved who it is")
        }
        return plain([ARDNumbers.LoginType.none], notice: "VNC, not encrypted: this computer asked for no password")
    }

    private func plain(_ order: [UInt8], notice: String) -> AttemptDecision {
        // At most one login that is not type 33, and three in all.
        guard !plainTaken, logins < Self.maximumLogins else {
            return .end(RemoteBackendError(.connection, message: "This Mac could not be reached with an encrypted session.",
                                           offersUnencryptedRetry: false))
        }
        plainTaken = true
        logins += 1
        current = .plain(order)
        return .attempt(parts(current), mode: mode(current, notice: notice))
    }

    private func retry() -> AttemptDecision {
        guard logins < Self.maximumLogins else {
            return .end(RemoteBackendError(.connection, message: "This Mac's encrypted session could not be started.",
                                           offersUnencryptedRetry: false))
        }
        retried = true
        logins += 1
        return .attempt(parts(.encrypted), mode: mode(.encrypted, notice: "Standard: connecting again, the first "
                        + "try did not start"))
    }
}
