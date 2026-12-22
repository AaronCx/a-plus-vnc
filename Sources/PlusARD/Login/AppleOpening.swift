import CommonCrypto
import Foundation
import PlusRFB
import RemoteCore

/// What the key change gives (docs/protocol/ard.md 8.1): the session key
/// and the start block, 32 bytes the record layer is made from and wipes.
struct SessionKeys {
    let bytes: SecretBuffer

    var key: UnsafeRawBufferPointer { UnsafeRawBufferPointer(rebasing: bytes.raw[0..<16]) }
    var start: UnsafeRawBufferPointer { UnsafeRawBufferPointer(rebasing: bytes.raw[16..<32]) }
}

/// A Mac's session from its greeting to its first record (docs/protocol/
/// ard.md 3 to 8; design 3.1): the greeting, the list, login type 33 with
/// the computation of `SRPJob` off the link, ClientInit and ServerInit, the
/// four messages of step 8, the clear reader of 3.3, the key change and the
/// follow-up. Every failure carries how far the login got, which the attempt
/// policy decides by (design 3.2).
///
/// It knows one login: type 33. A list without it ends the attempt, and the
/// policy decides what comes next. Confined to the link's queue.
final class AppleOpening: ConnectionOpening {
    struct Settings {
        var limits: ARDLimits = .standard
        var rfbLimits: RFBLimits = .standard
        /// What step 8's SetEncodings lists.
        var encodings: [Int32]
        var random: @Sendable (UnsafeMutableRawBufferPointer) -> Bool
        /// Makes the record layer from the key change's keys, and wipes
        /// them. Nil: the system refused a cipher.
        var makeRecords: (SessionKeys) -> (any RecordLayer)?
        /// Told the Mac's list of login types when it is read, and every
        /// step of `progress`, for the attempt policy.
        var seen: LoginSeen? = nil
        /// The digest of the Mac's key the host record holds, if any, and
        /// the mode told when the key differs from it (5.11).
        var savedKeyDigest: [UInt8]? = nil
        var modeIfKeyChanged: RemoteSessionMode? = nil
    }

    private enum Stage: Equatable {
        case greeting
        case count
        case types(Int)
        case reasonLength
        case reason(Int)
        case keyReplyField
        case keyReply(Int)
        case awaitCredential
        case challengeField
        case challenge(Int)
        case computing
        case proofField
        case proofFrame(Int)
        case securityResult
        case serverInitFixed
        case serverName(Int)
        case clear
        case finished
    }

    private let settings: Settings
    private var stage = Stage.greeting
    private var progress = LoginProgress.nothingSent {
        didSet { settings.seen?.got(to: progress) }
    }
    private var buffer: [UInt8] = []
    /// Bytes of the key reply seen, for a close right after the request.
    private var keyReplyBytes = 0
    private var hostKey: HostKey?
    private var challenge: LoginMessages.Challenge?
    private var expectedHostProof: SecretBytes?
    private var loginKey: SecretBytes?
    private var serverInit: ServerInit?
    private var notices = 0
    private var failure: RFBFailure?

    init(settings: Settings) {
        self.settings = settings
    }

    deinit {
        wipe()
    }

    // MARK: ConnectionOpening

    func consume(_ piece: Data) -> Result<[OpeningAction], RFBFailure> {
        if let failure { return .failure(failure) }
        buffer += piece
        var actions: [OpeningAction] = []
        do throws(RFBFailure) {
            while try step(&actions) {}
        } catch {
            return end(error, after: actions)
        }
        // A stop hands the rest of the piece back to the link.
        if let last = actions.last, last.stopsReading {
            guard buffer.count <= piece.count else { return end(.internalError, after: actions) }
            let used = piece.count - buffer.count
            buffer.removeAll()
            actions[actions.count - 1] = last.with(used: used)
        }
        return .success(actions)
    }

    func credentialArrived(_ credential: CredentialBytes?) -> Result<[OpeningAction], RFBFailure> {
        if let failure {
            credential?.wipe()
            return .failure(failure)
        }
        guard stage == .awaitCredential, let hostKey else {
            credential?.wipe()
            return end(.internalError, after: [])
        }
        guard let credential else { return end(fail(.credentialMissing), after: []) }
        guard case .namePassword(let name, let password) = credential else {
            credential.wipe()
            return end(fail(.credentialWrongKind), after: [])
        }
        let limits = settings.limits
        let usable = name.withBytes { limits.nameBytes.contains($0.count) && !$0.contains(0) }
            && password.withBytes { limits.passwordBytes.contains($0.count) && !$0.contains(0) }
        guard usable else {
            credential.wipe()
            return end(fail(.credentialUnusable), after: [])
        }
        // The name, hidden under the Mac's key; its bytes are wiped at once.
        var block: [UInt8] = []
        let encrypted: [UInt8]? = name.withBytes { raw in
            LoginMessages.nameBlock(raw, into: &block)
            return block.withUnsafeBytes { hostKey.encrypt($0) }
        }
        Digest.wipe(&block)
        name.wipe()
        guard let encrypted, let hello = LoginMessages.hello(encrypted: encrypted) else {
            password.wipe()
            return end(fail(.system("the encryption of the name")), after: [])
        }
        pendingPassword = password
        stage = .challengeField
        return .success([.send(hello)])
    }

    /// The password, from the owner's answer to the challenge's arrival;
    /// handed to the computation, which wipes it.
    private var pendingPassword: SecretBytes?

    func computed(_ result: any OpeningComputationResult) -> Result<[OpeningAction], RFBFailure> {
        if let failure {
            result.wipe()
            return .failure(failure)
        }
        guard stage == .computing, let result = result as? SRPResult, let challenge else {
            result.wipe()
            return end(.internalError, after: [])
        }
        expectedHostProof = result.expectedHostProof
        loginKey = result.loginKey
        var random = [UInt8](repeating: 0, count: ARDNumbers.Login.randomBlockBytes)
        guard random.withUnsafeMutableBytes({ settings.random($0) }),
              let message = LoginMessages.proofMessage(publicValue: result.clientPublic, proof: result.proof,
                                                       options: challenge.options, random: random) else {
            return end(fail(.system("the random source")), after: [])
        }
        progress = .proofSent
        stage = .proofField
        return .success([.send(message)])
    }

    func streamEnded() -> RFBFailure {
        if let failure { return failure }
        let ended: RFBFailure
        switch stage {
        case .greeting:
            ended = .closedDuringHandshake(.version)
        case .count, .types, .reasonLength, .reason:
            ended = .closedDuringHandshake(.security)
        case .keyReplyField, .keyReply:
            ended = keyReplyBytes == 0 ? fail(.closedAfterKeyRequest) : fail(.mismatch("closed inside the key reply"))
        case .awaitCredential:
            ended = fail(.silence)
        case .challengeField, .challenge:
            ended = fail(.accountNotAccepted)
        case .computing:
            ended = fail(.mismatch("closed before our proof"))
        case .proofField, .proofFrame:
            ended = fail(.refused)
        case .securityResult:
            ended = fail(.clearPhase("closed before the result"))
        case .serverInitFixed, .serverName:
            ended = fail(.serverInit("closed"))
        case .clear, .finished:
            ended = fail(.clearPhase("closed before the key change"))
        }
        failure = ended
        wipe()
        return ended
    }

    func timeIsUp() -> RFBFailure {
        let late: RFBFailure
        switch stage {
        case .securityResult:
            late = fail(.clearPhase("no result"))
        case .clear:
            late = fail(.clearPhase("no key change in time"))
        default:
            late = fail(.silence)
        }
        failure = late
        wipe()
        return late
    }

    var awaiting: RFBFailure.Step {
        switch stage {
        case .greeting: return .version
        case .count, .types, .reasonLength, .reason: return .security
        case .serverInitFixed, .serverName, .clear, .finished: return .serverInit
        default: return .credential
        }
    }

    /// Wiped, and failed for good: nothing goes on with wiped secrets.
    func cancel() {
        if failure == nil { failure = .internalError }
        wipe()
    }

    var waitLimit: UInt64? {
        switch stage {
        case .keyReplyField, .keyReply, .challengeField, .challenge: return settings.limits.answerWait
        case .proofField, .proofFrame, .securityResult: return settings.limits.proofAnswerWait
        case .clear: return settings.limits.keyChangeWait
        default: return nil
        }
    }

    // MARK: Steps

    /// A failure of this attempt, with how far the login got.
    private func fail(_ kind: ARDFailure.Kind) -> RFBFailure {
        ARDFailure(kind, progress).rfb
    }

    /// Ends for good. An event already in `actions` (the Mac's proof) is
    /// carried out before the failure.
    private func end(_ error: RFBFailure, after actions: [OpeningAction]) -> Result<[OpeningAction], RFBFailure> {
        failure = error
        wipe()
        guard actions.contains(where: { if case .event = $0 { return true } else { return false } }) else {
            return .failure(error)
        }
        return .success(actions.filter { if case .event = $0 { return true } else { return false } } + [.fail(error)])
    }

    private func wipe() {
        expectedHostProof?.wipe()
        loginKey?.wipe()
        pendingPassword?.wipe()
        pendingPassword = nil
        Digest.wipe(&buffer)
        buffer.removeAll()
    }

    /// The first `count` bytes of the buffer, taken; nil until they are all
    /// here.
    private func take(_ count: Int) -> [UInt8]? {
        guard buffer.count >= count else { return nil }
        let bytes = Array(buffer.prefix(count))
        buffer.removeFirst(count)
        return bytes
    }

    private func number(_ bytes: [UInt8], at: Int = 0, width: Int = 4) -> Int {
        Int(LoginMessages.number(bytes, at: at, width: width))
    }

    /// One step: true when another may follow at once.
    private func step(_ actions: inout [OpeningAction]) throws(RFBFailure) -> Bool {
        switch stage {
        case .greeting:
            guard let greeting = take(12) else { return false }
            // 4.1: a Mac greets with 3.889, and is answered the same.
            guard greeting == ARDNumbers.greeting else { throw fail(.notAMac) }
            actions.append(.send(greeting))
            stage = .count
        case .count:
            guard let count = take(1) else { return false }
            stage = count[0] == 0 ? .reasonLength : .types(Int(count[0]))
        case .types(let count):
            guard let types = take(count) else { return false }
            settings.seen?.saw(types)
            // 4.4: type 33 or nothing; the policy decides what then.
            guard types.contains(ARDNumbers.LoginType.srp) else { throw fail(.noSRP(offered: types)) }
            actions.append(.sendAlone(LoginMessages.typeAndKeyRequest))
            progress = .nothingDerivedSent
            stage = .keyReplyField
        case .reasonLength:
            guard let field = take(4) else { return false }
            let length = number(field)
            guard length <= settings.rfbLimits.reasonLengthMaximum else { throw fail(.emptyList(reason: nil)) }
            stage = .reason(length)
        case .reason(let length):
            guard let text = take(length) else { return false }
            let kept = Array(text.prefix(settings.rfbLimits.reasonKeptBytes))
            throw fail(.emptyList(reason: HostText.decode(kept, cut: kept.count < text.count)))
        case .keyReplyField:
            keyReplyBytes += buffer.count
            guard let field = take(4) else { return false }
            let size = number(field)
            // Row 2.
            guard settings.limits.keyReplyField.contains(size) else {
                throw fail(.mismatch("key reply field \(size)"))
            }
            stage = .keyReply(size)
        case .keyReply(let size):
            guard let body = take(size) else { return false }
            let reply: (der: [UInt8], mark: [UInt8])
            do {
                reply = try LoginMessages.readKeyReply(field: size, body: body)
            } catch {
                throw fail(kind(of: error))
            }
            // Row 4.
            guard let key = HostKey(der: reply.der, bits: settings.limits.rsaKeyBits) else {
                throw fail(.mismatch("an RSA key of \(reply.der.count) bytes the system refuses"))
            }
            hostKey = key
            // 5.11 rule 3: a key other than the saved one is told, and the
            // login goes on; the Mac's proof decides.
            if let saved = settings.savedKeyDigest, saved != key.digest, let mode = settings.modeIfKeyChanged {
                actions.append(.event(.mode(mode)))
            }
            stage = .awaitCredential
            actions.append(.askCredential(.usernameAndPassword, used: 0))
            return false
        case .awaitCredential, .computing, .finished:
            // Nothing is read until the answer or the result is in.
            return false
        case .challengeField:
            guard let field = take(4) else { return false }
            let size = number(field)
            // 5.9, in place of the challenge: 0 is a mismatch, 1 to 5 the
            // Mac not accepting the account.
            if size == 0 { throw fail(.mismatch("a first field of 0 in place of the challenge")) }
            if size < 6 { throw fail(.accountNotAccepted) }
            guard settings.limits.loginFrameField.contains(size) else {
                throw fail(.mismatch("challenge field \(size)"))
            }
            stage = .challenge(size)
        case .challenge(let size):
            guard let body = take(size) else { return false }
            let read: LoginMessages.Challenge
            do {
                guard let payload = try LoginMessages.readFrame(field: size, body: body) else {
                    throw fail(.accountNotAccepted)
                }
                read = try LoginMessages.readChallenge(payload, limits: settings.limits)
            } catch let problem as LoginMessages.Problem {
                throw fail(kind(of: problem))
            } catch let failure as RFBFailure {
                throw failure
            } catch {
                throw .internalError
            }
            guard let password = pendingPassword else { throw .internalError }
            challenge = read
            pendingPassword = nil
            stage = .computing
            actions.append(.compute(SRPJob(password: password, challenge: read, random: settings.random,
                                           draws: settings.limits.secretDraws), used: 0))
            return false
        case .proofField:
            guard let field = take(4) else { return false }
            let size = number(field)
            // 5.9: 0 is a proof left out; 1 to 5 a refusal.
            if size == 0 { throw fail(.wrongProof) }
            if size < 6 { throw fail(.refused) }
            guard settings.limits.loginFrameField.contains(size) else {
                throw fail(.mismatch("frame field \(size) after our proof"))
            }
            stage = .proofFrame(size)
        case .proofFrame(let size):
            guard let body = take(size) else { return false }
            let proof: [UInt8]
            do {
                guard let payload = try LoginMessages.readFrame(field: size, body: body) else {
                    throw fail(.refused)
                }
                proof = try LoginMessages.readHostProof(payload).proof
            } catch let problem as LoginMessages.Problem {
                throw fail(kind(of: problem))
            } catch let failure as RFBFailure {
                throw failure
            } catch {
                throw .internalError
            }
            // Compared in full before anything else of the Mac's is
            // trusted, and the expected value wiped whatever it says.
            guard let expected = expectedHostProof else { throw .internalError }
            let right = expected.withBytes { LoginMessages.equalInFull(proof, $0) }
                && proof.count == ARDNumbers.Login.digestBytes
            expected.wipe()
            expectedHostProof = nil
            guard right, let hostKey else { throw fail(.wrongProof) }
            progress = .hostProved
            actions.append(.event(.hostProved(publicKeyDigest: hostKey.digest)))
            stage = .securityResult
        case .securityResult:
            guard let result = take(4) else { return false }
            let status = UInt32(number(result))
            guard status == 0 else {
                // A reason is read when it came with the result (rfb.md 3.8).
                var reason: String?
                if buffer.count >= 4 {
                    let length = number(Array(buffer.prefix(4)))
                    if length <= settings.rfbLimits.reasonLengthMaximum, buffer.count >= 4 + length {
                        let text = Array(buffer[4..<(4 + min(length, settings.rfbLimits.reasonKeptBytes))])
                        reason = HostText.decode(text, cut: text.count < length)
                    }
                }
                throw fail(.securityResult(status: status, reason: reason))
            }
            actions.append(.send([ARDNumbers.clientInit]))
            stage = .serverInitFixed
        case .serverInitFixed:
            guard let fixed = take(24) else { return false }
            var cursor = ByteCursor(Data(fixed))
            let width = Int(try cursor.u16())
            let height = Int(try cursor.u16())
            let format: RFBPixelFormat
            do {
                format = try RFBPixelFormat(reading: &cursor)
                try settings.rfbLimits.checkFramebuffer(width: width, height: height)
            } catch {
                throw fail(.serverInit("\(width) by \(height), its pixel format"))
            }
            let nameLength = Int(try cursor.u32())
            guard nameLength <= settings.rfbLimits.nameLengthMaximum else {
                throw fail(.serverInit("name length \(nameLength)"))
            }
            serverInit = ServerInit(width: width, height: height, pixelFormat: format, name: "",
                                    announcedMajor: 3, announcedMinor: 889, agreedMinor: 8)
            stage = .serverName(nameLength)
        case .serverName(let length):
            guard let field = take(length) else { return false }
            serverInit?.name = Self.name(in: field, kept: settings.rfbLimits.nameKeptBytes)
            guard let list = ClientMessage.setEncodings(settings.encodings) else { throw .internalError }
            // Step 8 in one piece (3.2 rule 1).
            actions += [.send(ARDNumbers.viewerDescription), .send(ARDNumbers.encryptionRequest),
                        .send(ARDNumbers.controlMode), .send(list)]
            stage = .clear
        case .clear:
            return try clearStep(&actions)
        }
        return true
    }

    /// The clear reader of 3.3: status notices passed over, then the key
    /// change; anything else ends the attempt.
    private func clearStep(_ actions: inout [OpeningAction]) throws(RFBFailure) -> Bool {
        guard let type = buffer.first else { return false }
        switch type {
        case ARDNumbers.Message.statusNotice:
            guard buffer.count >= 4 else { return false }
            let length = number(buffer, at: 2, width: 2)
            // Row 15.
            guard length <= settings.limits.clearNoticeBytes else {
                throw fail(.clearPhase("a notice of \(length) bytes"))
            }
            guard take(4 + length) != nil else { return false }
            notices += 1
            guard notices <= settings.limits.clearNotices else {
                throw fail(.clearPhase("more than \(settings.limits.clearNotices) notices"))
            }
            return true
        case ARDNumbers.Message.framebufferUpdate:
            guard let change = take(ARDNumbers.KeyChange.bytes) else { return false }
            let rectangles = number(change, at: 2, width: 2)
            let encoding = Int32(bitPattern: UInt32(number(change, at: 12, width: 4)))
            guard rectangles == 1, encoding == ARDNumbers.Encoding.keyChange else {
                throw fail(.clearPhase("an update of \(rectangles) rectangles, encoding \(encoding)"))
            }
            try finish(change, &actions)
            return false
        default:
            throw fail(.clearPhase("message \(type) in the clear"))
        }
    }

    /// The key change (8.1): its two fields opened under the login key, the
    /// login key wiped, the follow-up as the last clear bytes, records from
    /// the next byte on.
    private func finish(_ change: [UInt8], _ actions: inout [OpeningAction]) throws(RFBFailure) {
        guard let loginKey, let serverInit else { throw .internalError }
        let keys = SessionKeys(bytes: SecretBuffer(count: 32))
        let opened = loginKey.withBytes { key in
            change.withUnsafeBytes { raw in
                Self.decryptBlock(key: key, raw[ARDNumbers.KeyChange.sessionKeyAt...].prefix(16),
                                  into: keys.bytes.pointer)
                    && Self.decryptBlock(key: key, raw[ARDNumbers.KeyChange.startBlockAt...].prefix(16),
                                         into: keys.bytes.pointer + 16)
            }
        }
        loginKey.wipe()
        self.loginKey = nil
        defer { keys.bytes.wipe() }
        guard opened, let records = settings.makeRecords(keys) else { throw fail(.system("a cipher")) }
        stage = .finished
        actions.append(.send(ARDNumbers.encryptionFollowUp))
        actions.append(.finished(OpeningResult(serverInit: serverInit, records: records,
                                               listedEncodings: settings.encodings), used: 0))
    }

    /// One block of AES-128 in ECB mode, decrypted under `key` (8.1 step 1).
    static func decryptBlock(key: UnsafeRawBufferPointer, _ block: Slice<UnsafeRawBufferPointer>,
                             into out: UnsafeMutablePointer<UInt8>) -> Bool {
        guard key.count == 16, block.count == 16 else { return false }
        var moved = 0
        let status = CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                             key.baseAddress, 16, nil, UnsafeRawBufferPointer(rebasing: block).baseAddress, 16,
                             out, 16, &moved)
        return status == kCCSuccess && moved == 16
    }

    /// ServerInit's name (7.1): what stands behind the field's last zero
    /// byte, else the whole field; empty when that is empty or not UTF-8,
    /// and the owner shows its own name for the host.
    static func name(in field: [UInt8], kept: Int) -> String {
        let after = field.lastIndex(of: 0).map { Array(field[($0 + 1)...]) } ?? field
        let cut = Array(after.prefix(kept))
        guard !cut.isEmpty, String(validating: cut, as: UTF8.self) != nil else { return "" }
        return HostText.decode(cut, cut: cut.count < after.count)
    }

    private func kind(of problem: LoginMessages.Problem) -> ARDFailure.Kind {
        switch problem {
        case .mismatch(let detail): return .mismatch(detail)
        case .tooMuchWork(let rounds): return .tooMuchWork(rounds: rounds)
        }
    }
}

private extension OpeningAction {
    /// Ends what the link reads for now: the rest of the piece is handed
    /// back with `used`.
    var stopsReading: Bool {
        switch self {
        case .askCredential, .compute, .finished: return true
        default: return false
        }
    }

    func with(used: Int) -> OpeningAction {
        switch self {
        case .askCredential(let form, _): return .askCredential(form, used: used)
        case .compute(let job, _): return .compute(job, used: used)
        case .finished(let result, _): return .finished(result, used: used)
        default: return self
        }
    }
}
