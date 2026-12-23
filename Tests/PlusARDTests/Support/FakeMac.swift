import CommonCrypto
import Foundation
import PlusRFB

/// A Mac played by the tests, in memory: the Mac's side of
/// docs/protocol/ard.md 3 to 9, written from the notes and sharing no
/// protocol code with the client (it uses only `BigUInt` and
/// `MontgomeryModulus`, which are tested on their own). Its RSA key is a
/// throwaway one of the tests', its account "ann" with the password "xyz",
/// 1,000 rounds, in the real 4,096-bit group, because the client compares
/// the prime with its constant.
///
/// It answers what the client sends, in order: greeting, list, key reply,
/// challenge, its proof and SecurityResult, ServerInit, a status notice and
/// the key change, then records both ways, in which it answers every
/// request with a Raw picture of what was asked. A fault switch makes it
/// end, or answer wrongly, at a chosen step.
///
/// To a list with 1101 it plays a Standard session as the notes have one
/// (ard.md 17): a layout right after the follow-up and after SetEncodings
/// in records, Retina displays of 32 by 24 points, a host scale of one
/// half answered with a layout of half the pixels, and a display choice
/// answered with a layout of what was chosen.
///
/// With a `MediaPlay` it answers media offers as well, and it makes the
/// display that a display request asks for. It does then what a real Mac was
/// seen to do with encoding 1010 (ard.md 33.15): while the client's newest
/// list has it, no request is answered with a picture; when it has gone from
/// the list after an offer, a few rectangles come and then none; and the end of
/// the connection ends the video only if it was listed. While it sends video, a
/// sign of life goes over this connection every 2.1 seconds (33.16).
final class FakeMac: RemoteByteStream, @unchecked Sendable {
    enum Fault: Equatable {
        case none
        /// Closes before its greeting.
        case closesUnheard
        /// Greets, and closes in place of its list of login types.
        case closesAfterGreeting
        /// Greets with another version.
        case greeting(String)
        /// Offers this list of login types.
        case list([UInt8])
        /// Closes after the type byte and the key request.
        case closeAfterKeyRequest
        /// Never answers the key request.
        case silentKeyReply
        /// Sends a key reply the client cannot read.
        case badKeyReply
        /// Refuses the account in place of the challenge.
        case refuseAccount
        /// Asks for these many rounds.
        case rounds(UInt64)
        /// Never answers our proof.
        case silentAfterProof
        /// Sends a wrong proof of its own.
        case wrongProof
        /// Answers our proof with a frame whose counts do not fit.
        case garbledAfterProof
        /// Sends a SecurityResult of 1 after a right proof.
        case resultNotAccepted
        /// Sends no key change.
        case noKeyChange
        /// Sends a bell in the clear in place of the key change.
        case bellInTheClear
        /// Damages its record with this counter.
        case badRecord(UInt32)
        /// Sends a second key change after its first picture.
        case secondKeyChange
        /// Never answers a request.
        case noPicture
        /// After its first picture sends an unknown message in a record of
        /// 5,000 bytes, which a client cannot skip (ard.md 10.3 rule 2).
        case garbageAfterPicture
        /// The network breaks at the session's first message, after the
        /// login and before the first arm.
        case networkBreaksAtTheStart
        /// The network breaks inside the login. Not a close: the Mac has said
        /// nothing.
        case networkBreaks(Moment)
    }

    /// Where a login can be when the network breaks.
    enum Moment: CaseIterable {
        case beforeItsKey, beforeItsChallenge, duringOurArithmetic, beforeItsProof
    }

    static let salt = [UInt8](repeating: 0x5a, count: 32)
    static let options = Array("mda=SHA-512,replay_detection,conf+int=ChaCha20-Poly1305,kdf=SALTED-SHA512-PBKDF2".utf8)

    private let lock = NSLock()
    private var queue: DispatchSerialQueue?
    private var handler: (@Sendable (RemoteByteStreamEvent) -> Void)?
    private var outbox: [UInt8] = []
    private var wanted = 0
    private var closing = false
    private var ended = false
    private var inbox: [UInt8] = []
    private var stage = 0

    let fault: Fault
    let password: [UInt8]
    let key: TestKey

    /// What the client did, for a test to read. The client's queue writes it
    /// for as long as the connection lives, also after the test has seen
    /// what it waited for, so every reader goes through the lock.
    private struct Record {
        var writes: [[UInt8]] = []
        var messages: [[UInt8]] = []
        var accountName: [UInt8]?
        var automaticUpdates = 0
        var requestsLost = 0
    }
    /// Only with the lock held.
    private var record = Record()

    private func recorded<Value>(_ member: KeyPath<Record, Value>) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return record[keyPath: member]
    }

    /// Every `send` the client made, each as one piece.
    var writes: [[UInt8]] { recorded(\.writes) }
    /// Messages the client sent inside records, in order, one a record.
    var seen: [[UInt8]] { recorded(\.messages) }
    var accountName: [UInt8]? { recorded(\.accountName) }
    var automaticUpdates: Int { recorded(\.automaticUpdates) }
    var requestsLost: Int { recorded(\.requestsLost) }

    // The login's state.
    private let prime = BigUInt(bigEndian: FakeMac.primeBytes)!
    private lazy var modulus = MontgomeryModulus(prime)!
    private var verifier = BigUInt(0)
    private var secret = BigUInt(0)
    private var hostPublic: [UInt8] = []
    private var sessionKey: [UInt8] = []
    private var startBlock: [UInt8] = []
    private var readChain: CCCryptorRef?
    private var writeChain: CCCryptorRef?
    private var readCounter: UInt32 = 0
    private var writeCounter: UInt32 = 0
    private var pictures = 0
    // The Standard session's play.
    private var clearList: [Int32] = []
    /// The newest list, in the clear or in a record.
    private var list: [Int32] = []
    /// How many pictures it still sends. Nil: no end is set.
    private var picturesLeft: Int?
    private var scaleAsked = 1.0
    private var shownDisplay: UInt32?
    /// Displays side by side, numbered from 7; set before the connection.
    var displays = 1
    /// Their size in points, at two pixels for each; set before the
    /// connection. The others can have another size than the first.
    var points = (width: 32, height: 24)
    var pointsOfTheOthers: (width: Int, height: Int)?
    /// The number of the first one. A display made for the session has one of
    /// its own.
    private var firstDisplay = 7
    /// What it does with media offers; nil: nothing, as a Mac without High
    /// Performance. Set before the connection.
    var media: MediaPlay?
    /// Set before the connection.
    var path: RemoteStreamPath?
    /// Makes the display that is asked for.
    var makesDisplays = true
    /// Has named the ports of its media.
    private var hasAnnounced = false
    /// Answers no request for a picture any more. Only with the lock held.
    private var isWithoutRectangles = false
    /// The brightness of the next picture, one more each time.
    private var shade: UInt8 = 0x40
    /// Sends no layout, whatever the list.
    var sendsLayouts = true
    /// Answers no host scale.
    var answersHostScale = true
    /// Answers the choice of all displays with a layout too. Whether a real
    /// Mac does is not known (17.2).
    var answersAllDisplays = false
    /// Sends its records with at most this much in each; set before the
    /// connection.
    var recordContent = 32_768
    /// Loses the requests that come while it still writes, as a Mac seems to
    /// behind a slow link (rfb.md 18.9); set before the connection.
    var losesRequestsWhileWriting = false
    /// Answers the request of this number, the first is 1, with a rectangle
    /// nobody can read (ard.md 10.3); set before the connection.
    var unreadableAnswer = 0
    private var answers = 0
    /// While set, nothing gets through in either direction: what was written
    /// waits, on both sides, as TCP keeps it.
    private var isCutOff = false
    /// The client went while the network was away.
    private var hasGoneUnseen = false
    /// The connection has ended, as the Mac sees it.
    var onEnd: (@Sendable () -> Void)?
    /// While set, no write of the client's is reported as sent, as on a
    /// link that is held up. Only with the lock held.
    private var isHeldUp = false

    func holdUp() {
        lock.lock()
        defer { lock.unlock() }
        isHeldUp = true
    }

    /// The network is gone, for the media too, or there again.
    func cutOff(_ isCutOff: Bool) {
        media?.fake.cutOff(isCutOff)
        lock.lock()
        defer { lock.unlock() }
        self.isCutOff = isCutOff
        guard !isCutOff else { return }
        while !closing, step() {}
        flush()
        if hasGoneUnseen {
            hasGoneUnseen = false
            clientIsGone()
        }
    }

    /// The network's end of the connection, which nobody has closed: what TCP
    /// finds out in the end when nothing gets through. Or `end`: whatever the
    /// client's system says.
    func breakOff(_ end: RemoteByteStreamEnd = .failed("Operation timed out")) {
        lock.lock()
        defer { lock.unlock() }
        guard !ended, let queue, let handler else { return }
        ended = true
        hasGoneUnseen = true
        queue.async { handler(.ended(end)) }
    }

    /// 10.5, in a record of 34 bytes as a real one sends it.
    private func sendSignOfLife() {
        lock.lock()
        defer { lock.unlock() }
        guard stage == 7, !ended, !closing else { return }
        sendInRecords([0x14, 0, 0, 4, 0, 1, 0, 4])
        flush()
    }

    /// Its display goes to sleep, or is awake again (10.5). On waking it ends its
    /// media, and says a little later that it waits for an offer: a layout like
    /// the last one, and the ports (27); unless it `goesOn`. `isShort`: it falls
    /// asleep again before that.
    func sleep(_ isAsleep: Bool, goesOn: Bool = false, isShort: Bool = false) {
        media?.displaySleeps(isAsleep, goesOn: goesOn)
        notice(isAsleep ? 5 : 6)
        guard !isAsleep, !goesOn, !isShort, let media else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.sendLayoutAgain()
            self?.announce(media.announcement)
        }
    }

    /// A status notice with this number.
    private func notice(_ number: UInt8) {
        lock.lock()
        defer { lock.unlock() }
        guard stage == 7, !ended else { return }
        sendInRecords([0x14, 0, 0, 4, 0, 1, 0, number])
        flush()
    }

    /// Whether it answers requests for a picture from here on.
    func sendsRectangles(_ does: Bool) {
        lock.lock()
        defer { lock.unlock() }
        isWithoutRectangles = !does
    }

    /// Sends a picture that nobody asked for, of its whole screen, whatever is
    /// on the client's list: the test's doing, and not a Mac's.
    func paint() {
        lock.lock()
        defer { lock.unlock() }
        guard stage == 7, !ended else { return }
        let screen = shownSize
        raw(width: screen.width, height: screen.height)
        flush()
    }

    /// Sends its layout again, whether anything has changed or not; `points`:
    /// somebody has changed its displays' size.
    func sendLayoutAgain(points: (width: Int, height: Int)? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard stage == 7, !ended else { return }
        if let points {
            self.points = points
            media?.displayChanges()
        }
        sendLayout()
        flush()
    }

    /// Sends a rectangle of encoding 1010 with this data.
    func announce(_ data: [UInt8]) {
        lock.lock()
        defer { lock.unlock() }
        guard stage == 7, !ended else { return }
        sendRectangle(1010, data)
        flush()
    }

    /// The connection ends as if the Mac had closed it.
    func hangUp() {
        lock.lock()
        defer { lock.unlock() }
        close()
        flush()
    }

    static var primeBytes: [UInt8] {
        // ard.md 5.6, copied here from the notes at run time.
        (try? Notes.primeBytes()) ?? []
    }

    init(fault: Fault = .none, password: String = "xyz", key: TestKey = .shared) {
        self.fault = fault
        self.password = Array(password.utf8)
        self.key = key
    }

    deinit {
        if let readChain { CCCryptorRelease(readChain) }
        if let writeChain { CCCryptorRelease(writeChain) }
    }

    // MARK: RemoteByteStream

    func start(queue: DispatchSerialQueue, handler: @escaping @Sendable (RemoteByteStreamEvent) -> Void) {
        media?.fake.onSign { [weak self] in self?.sendSignOfLife() }
        lock.lock()
        self.queue = queue
        self.handler = handler
        lock.unlock()
        queue.async { handler(.ready) }
        lock.lock()
        switch fault {
        case .closesUnheard: close()
        case .closesAfterGreeting:
            outbox += Array("RFB 003.889\n".utf8)
            close()
        case .greeting(let text): outbox += Array(text.utf8)
        default: outbox += Array("RFB 003.889\n".utf8)
        }
        flush()
        lock.unlock()
    }

    func receive(maximumLength: Int) {
        lock.lock()
        wanted = maximumLength
        flush()
        lock.unlock()
    }

    func send(_ bytes: Data) {
        lock.lock()
        let piece = [UInt8](bytes)
        record.writes.append(piece)
        if let queue, let handler, !ended, !isHeldUp { queue.async { handler(.sent(piece.count)) } }
        inbox += piece
        while !closing, !isCutOff, step() {}
        flush()
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        guard !ended else { return }
        over()
        if let queue, let handler { queue.async { handler(.ended(.cancelled)) } }
    }

    /// With the lock held: the connection has ended.
    private func over() {
        ended = true
        if isCutOff { hasGoneUnseen = true } else { clientIsGone() }
    }

    /// With the lock held: the Mac has learnt of the end.
    private func clientIsGone() {
        if list.contains(1010) { media?.connectionEnded() }
        onEnd?()
    }

    /// Hands what waits to the client, one piece per receive; then the end.
    private func flush() {
        guard !ended, !isCutOff, let queue, let handler else { return }
        if wanted > 0, !outbox.isEmpty {
            let piece = Array(outbox.prefix(wanted))
            outbox.removeFirst(piece.count)
            wanted = 0
            queue.async { handler(.bytes(Data(piece))) }
        } else if closing, outbox.isEmpty {
            over()
            let end: RemoteByteStreamEnd = networkBroke ? .failed("the network went away") : .closedByPeer
            queue.async { handler(.ended(end)) }
        }
    }

    private func close() {
        closing = true
    }

    /// The end is the network's, not a close of the Mac's.
    private var networkBroke = false

    private func breakTheNetwork() {
        networkBroke = true
        close()
    }

    // MARK: The Mac

    private func take(_ count: Int) -> [UInt8]? {
        guard inbox.count >= count else { return nil }
        let bytes = Array(inbox.prefix(count))
        inbox.removeFirst(count)
        return bytes
    }

    private func u32(_ bytes: [UInt8], _ at: Int = 0) -> Int {
        Int(bytes[at]) << 24 | Int(bytes[at + 1]) << 16 | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
    }

    private func be32(_ value: Int) -> [UInt8] {
        [UInt8(value >> 24 & 255), UInt8(value >> 16 & 255), UInt8(value >> 8 & 255), UInt8(value & 255)]
    }

    private func be16(_ value: Int) -> [UInt8] { [UInt8(value >> 8 & 255), UInt8(value & 255)] }

    private func full(_ value: BigUInt) -> [UInt8] { value.bigEndianBytes(count: 512)! }

    private func sha512(_ parts: [UInt8]...) -> [UInt8] {
        var context = CC_SHA512_CTX()
        CC_SHA512_Init(&context)
        for part in parts { _ = CC_SHA512_Update(&context, part, CC_LONG(part.count)) }
        var out = [UInt8](repeating: 0, count: 64)
        CC_SHA512_Final(&out, &context)
        return out
    }

    private func frame(_ payload: [UInt8]) -> [UInt8] {
        be32(payload.count + 10) + [0, 0, 0, 2] + be16(payload.count + 4) + be32(payload.count) + payload
    }

    /// One step of the Mac: true when another may follow.
    private func step() -> Bool {
        switch stage {
        case 0:
            guard take(12) != nil else { return false }
            if case .list(let types) = fault { outbox += [UInt8(types.count)] + types } else { outbox += [4, 30, 33, 36, 35] }
            stage = 1
        case 1:
            // The type byte and the key request, in one piece. Any other
            // login is closed at once: this Mac plays type 33 only.
            if let first = inbox.first, first != 33 { close(); return false }
            guard let request = take(15) else { return false }
            guard request[0] == 33, record.writes.last?.count == 15 else { close(); return false }
            switch fault {
            case .closeAfterKeyRequest: close(); return false
            case .networkBreaks(.beforeItsKey): breakTheNetwork(); return false
            case .silentKeyReply: stage = 99; return false
            case .badKeyReply: outbox += [0, 0, 0, 9, 0, 1, 0, 0, 0, 3, 1, 2, 3]; stage = 99; return false
            default: break
            }
            let der = key.der
            outbox += be32(der.count + 7) + [0, 1, 0, 0] + be16(der.count) + der + [0]
            stage = 2
        case 2:
            guard inbox.count >= 4, let hello = take(4 + u32(inbox)) else { return false }
            let block = Array(hello[14..<(14 + 256)])
            guard let name = key.decrypt(block), name.count >= 11 else { close(); return false }
            record.accountName = Array(name[8..<(name.count - 3)])
            if fault == .refuseAccount {
                outbox += [0, 0, 0, 6, 0, 0, 0, 2, 0, 0]
                stage = 99
                return false
            }
            if fault == .networkBreaks(.beforeItsChallenge) { breakTheNetwork(); return false }
            challenge()
            // The end is behind the challenge, so the client computes when it
            // comes.
            if fault == .networkBreaks(.duringOurArithmetic) { breakTheNetwork() }
            stage = 3
        case 3:
            guard inbox.count >= 4, let message = take(4 + u32(inbox)) else { return false }
            if fault == .networkBreaks(.beforeItsProof) { breakTheNetwork(); return false }
            proofArrived(message)
            stage = fault == .silentAfterProof ? 99 : 4
        case 4:
            guard let init_ = take(1) else { return false }
            guard init_ == [0xc1] else { close(); return false }
            let field = [UInt8](repeating: 0, count: 6) + [1, 2, 3, 4, 5, 6] + [UInt8](repeating: 0, count: 10)
                + Array("Fake".utf8)
            let format: [UInt8] = [0x20, 0x18, 0, 1, 0, 0xff, 0, 0xff, 0, 0xff, 0x10, 0x08, 0, 0, 0, 0]
            outbox += be16(2 * points.width) + be16(2 * points.height) + format + be32(field.count) + field
            stage = 5
        case 5:
            // Step 8: the viewer description, the encryption request, the
            // control mode and SetEncodings.
            guard inbox.count >= 82 + 4 else { return false }
            let count = Int(inbox[84]) << 8 | Int(inbox[85])
            guard let clear = take(86 + 4 * count) else { return false }
            clearList = (0..<count).map { Int32(bitPattern: UInt32(u32(clear, 86 + 4 * $0))) }
            list = clearList
            outbox += [0x14, 0, 0, 4, 0, 1, 0, 4]
            switch fault {
            case .noKeyChange: stage = 99; return false
            case .bellInTheClear: outbox += [2]; stage = 99; return false
            default: break
            }
            keyChange()
            stage = 6
        case 6:
            guard let followUp = take(8) else { return false }
            guard followUp == [0x12, 0, 0, 2, 0, 1, 0, 0] else { close(); return false }
            stage = 7
            if clearList.contains(1101) { sendLayout() }
        case 7:
            guard let message = openRecord() else { return false }
            record.messages.append(message)
            answer(message)
        default:
            return false
        }
        return true
    }

    private func challenge() {
        // v from the password, as the Mac keeps it: g^x.
        var stretched = [UInt8](repeating: 0, count: 128)
        let rounds: UInt64
        if case .rounds(let asked) = fault { rounds = asked } else { rounds = 1_000 }
        _ = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password.map { CChar(bitPattern: $0) }, password.count,
                                 Self.salt, Self.salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512),
                                 UInt32(min(rounds, 1_000)), &stretched, 128)
        let x = BigUInt(bigEndian: sha512(Self.salt, sha512([0x3a], stretched)))!
        let g = BigUInt(5)
        verifier = modulus.power(g, x, shouldStop: { false })!
        let k = BigUInt(bigEndian: sha512(Self.primeBytes, full(g)))!
        var bytes = [UInt8](repeating: 0, count: 64)
        _ = SecRandomCopyBytes(kSecRandomDefault, 64, &bytes)
        secret = BigUInt(bigEndian: bytes)!
        hostPublic = full(modulus.add(modulus.multiply(k, verifier), modulus.power(g, secret, shouldStop: { false })!))
        var roundBytes: [UInt8] = []
        for shift in stride(from: 56, through: 0, by: -8) { roundBytes.append(UInt8(rounds >> UInt64(shift) & 255)) }
        let payload = [0] + be16(512) + Self.primeBytes + [0, 1, 5] + [UInt8(Self.salt.count)] + Self.salt
            + be16(512) + hostPublic + roundBytes + be16(Self.options.count) + Self.options
        outbox += frame(payload)
    }

    private func proofArrived(_ message: [UInt8]) {
        // The inner part after the envelope's 14 bytes and q's 4.
        var at = 18
        func long() -> [UInt8] {
            let size = Int(message[at]) << 8 | Int(message[at + 1])
            defer { at += 2 + size }
            return Array(message[(at + 2)..<(at + 2 + size)])
        }
        func short() -> [UInt8] {
            let size = Int(message[at])
            defer { at += 1 + size }
            return Array(message[(at + 1)..<(at + 1 + size)])
        }
        let clientPublic = long()
        let proof = short()
        let u = BigUInt(bigEndian: sha512(clientPublic, hostPublic))!
        let a = BigUInt(bigEndian: clientPublic)!
        let shared = modulus.power(modulus.multiply(a, modulus.power(verifier, u, shouldStop: { false })!), secret,
                                   shouldStop: { false })!
        let key = sha512(full(shared))
        let mixed = zip(sha512(Self.primeBytes), sha512(full(BigUInt(5)))).map { $0 ^ $1 }
        let expected = sha512(mixed, sha512([]), Self.salt, clientPublic, hostPublic, key)
        if fault == .silentAfterProof { return }
        if fault == .garbledAfterProof {
            outbox += [0, 0, 0, 7, 0, 0, 0, 2, 0, 1, 0]
            stage = 99
            return
        }
        guard proof == expected else {
            outbox += [0, 0, 0, 6, 0, 0, 0, 2, 0, 0]
            stage = 99
            return
        }
        var macProof = sha512(clientPublic, proof, key)
        if fault == .wrongProof { macProof[0] ^= 1 }
        outbox += frame([64] + macProof + [16] + [UInt8](repeating: 7, count: 16) + [0, 0] + [0, 0, 0, 0])
        outbox += fault == .resultNotAccepted ? [0, 0, 0, 1] : [0, 0, 0, 0]
        var digest = [UInt8](repeating: 0, count: 32)
        CC_SHA256(key, CC_LONG(key.count), &digest)
        loginKey = Array(digest.prefix(16))
    }

    private var loginKey: [UInt8] = []

    private func ecb(_ operation: Int, _ block: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        var moved = 0
        _ = CCCrypt(CCOperation(operation), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode), loginKey, 16,
                    nil, block, 16, &out, 16, &moved)
        return out
    }

    private func keyChange(number: Int = 1) {
        sessionKey = (0..<16).map { UInt8(0x30 + $0) }
        startBlock = (0..<16).map { UInt8(0x60 + $0) }
        let change = [0, 0, 0, 1] + [UInt8](repeating: 0, count: 8) + [0, 0, 0x04, 0x4f] + be32(number)
            + ecb(kCCEncrypt, sessionKey) + ecb(kCCEncrypt, startBlock)
        outbox += change
        CCCryptorCreate(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0, sessionKey, 16, startBlock, &readChain)
        CCCryptorCreate(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), 0, sessionKey, 16, startBlock, &writeChain)
    }

    private func sha1(_ parts: [UInt8]...) -> [UInt8] {
        var context = CC_SHA1_CTX()
        CC_SHA1_Init(&context)
        for part in parts { _ = CC_SHA1_Update(&context, part, CC_LONG(part.count)) }
        var out = [UInt8](repeating: 0, count: 20)
        CC_SHA1_Final(&out, &context)
        return out
    }

    /// One of the client's records, opened; nil until it is whole.
    private func openRecord() -> [UInt8]? {
        guard inbox.count >= 2 else { return nil }
        let size = Int(inbox[0]) << 8 | Int(inbox[1])
        guard inbox.count >= 2 + size else { return nil }
        let sealed = Array(inbox[2..<(2 + size)])
        inbox.removeFirst(2 + size)
        var plain = [UInt8](repeating: 0, count: size)
        var moved = 0
        CCCryptorUpdate(readChain, sealed, size, &plain, size, &moved)
        guard sha1(be32(Int(readCounter)), Array(plain[0..<(size - 20)])) == Array(plain[(size - 20)...]) else {
            close()
            return nil
        }
        readCounter += 1
        let content = Int(plain[0]) << 8 | Int(plain[1])
        return Array(plain[2..<(2 + content)])
    }

    /// One message of the Mac's in records of at most 32,768 bytes of
    /// content each, as a Mac cuts them (9.5), or of what a test says.
    private func sendInRecords(_ message: [UInt8]) {
        var at = 0
        repeat {
            let piece = Array(message[at..<min(message.count, at + recordContent)])
            at += piece.count
            let size = (piece.count + 22 + 15) / 16 * 16
            var plain = be16(piece.count) + piece + [UInt8](repeating: 0xee, count: size - 22 - piece.count)
            plain += sha1(be32(Int(writeCounter)), plain)
            var sealed = [UInt8](repeating: 0, count: size)
            var moved = 0
            CCCryptorUpdate(writeChain, plain, size, &sealed, size, &moved)
            if case .badRecord(let counter) = fault, counter == writeCounter { sealed[5] ^= 1 }
            writeCounter += 1
            outbox += be16(size) + sealed
        } while at < message.count
    }

    private func answer(_ message: [UInt8]) {
        switch message.first {
        case 2 where message.count >= 4:
            let hadMedia = list.contains(1010)
            list = (0..<(message.count - 4) / 4).map { Int32(bitPattern: UInt32(u32(message, 4 + 4 * $0))) }
            if hadMedia, !list.contains(1010), record.messages.contains(where: { $0.first == 28 }) { picturesLeft = 17 }
            if list.contains(1101) { sendLayout() }
            if list.contains(1010), let media, !hasAnnounced {
                hasAnnounced = true
                sendRectangle(1010, media.announcement)
            }
        case 8 where message.count == 10 && answersHostScale:
            var bits: UInt64 = 0
            for byte in message[2...] { bits = bits << 8 | UInt64(byte) }
            scaleAsked = Double(bitPattern: bits)
            sendLayout()
        case 9:
            record.automaticUpdates += 1
        case 13 where fault == .networkBreaksAtTheStart:
            breakTheNetwork()
        case 13 where message.count == 8:
            // The choice of all displays brings no layout by itself (17.2),
            // unless a test wants one.
            let before = shownDisplay
            shownDisplay = message[1] != 0 ? nil : UInt32(u32(message, 4))
            if shownDisplay != before { media?.displayChanges() }
            if shownDisplay != nil || answersAllDisplays { sendLayout() }
        case 3 where losesRequestsWhileWriting && !outbox.isEmpty:
            record.requestsLost += 1
        case 3 where message.count == 10:
            picture(width: Int(message[6]) << 8 | Int(message[7]), height: Int(message[8]) << 8 | Int(message[9]))
        case 28:
            guard let media else { return }
            // The video does not follow the host scale (24.3).
            let rows = 2 * shownSize.height / (scaleAsked < 1 ? 1 : 2)
            let replies = media.offered(message, rows: rows)
            switch media.habits.endsAtOffer {
            case .close: return close()
            case .network: return breakTheNetwork()
            case nil: break
            }
            guard media.habits.answersAfter > 0 else { return replies.forEach { sendRectangle(1010, $0) } }
            DispatchQueue.global().asyncAfter(deadline: .now() + media.habits.answersAfter) { [weak self] in
                replies.forEach { self?.announce($0) }
            }
        case 29 where makesDisplays && message.count >= 32:
            // The last 28 bytes are the only size it is asked for: its pixels
            // and its points (18.2).
            let mode = message.count - 28
            points = (u32(message, mode + 8), u32(message, mode + 12))
            displays = 1
            shownDisplay = nil
            firstDisplay += 20
            media?.displayChanges()
            // One at the start is told with the layout that answers the list.
            if hasList { sendLayout() }
        default:
            break
        }
    }

    /// The client has sent its list in a record.
    private var hasList: Bool { record.messages.contains { $0.first == 2 } }

    private func sendRectangle(_ encoding: Int, _ data: [UInt8]) {
        sendInRecords([0, 0, 0, 1] + [UInt8](repeating: 0, count: 8) + be32(encoding) + data)
    }

    /// The layout of ard.md 17.1, version 5: each display 32 by 24 points,
    /// if a test says nothing else, with its own scale 2, in pixels twice
    /// that, or once at the host scale one half.
    private func sendLayout() {
        guard sendsLayouts else { return }
        // Every display is listed; the sizes up front are those of what is
        // shown, and the current display names it (17.1).
        let ids = (0..<displays).map { firstDisplay + $0 }
        let factor = scaleAsked < 1 ? 1 : 2
        let (across, down) = (shownSize.width / factor, shownSize.height / factor)
        let format: [UInt8] = [0x20, 0x20, 0, 1, 0, 0xff, 0, 0xff, 0, 0xff, 0x10, 0x08, 0, 0, 0, 0]
        var body = be16(5) + be16(across) + be16(down) + be16(across * factor) + be16(down * factor)
        body += (shownDisplay.map { be32(Int($0)) } ?? [0xff, 0xff, 0xff, 0xff]) + [2, 0, 0, 0] + be16(1)
        var left = 0
        for (index, id) in ids.enumerated() {
            let (width, height) = pointsOfDisplay(index)
            body += f64(2) + f64(scaleAsked) + be32(id)
            body += be16(0) + be16(left) + be16(height) + be16(width)
            body += be16(0) + be16(left * factor) + be16(height * factor) + be16(width * factor)
            body += be32(index == 0 ? 1 : 0) + format
            left += width
        }
        sendRectangle(1105, be16(body.count) + body)
    }

    private func pointsOfDisplay(_ index: Int) -> (width: Int, height: Int) {
        index == 0 ? points : pointsOfTheOthers ?? points
    }

    /// What its picture shows, in pixels: one display, or all of them side by
    /// side.
    private var shownSize: (width: Int, height: Int) {
        let factor = scaleAsked < 1 ? 1 : 2
        let shown = (0..<displays).filter { shownDisplay == nil || Int(shownDisplay!) == firstDisplay + $0 }
            .map(pointsOfDisplay)
        return (shown.reduce(0) { $0 + $1.width } * factor, (shown.map(\.height).max() ?? 0) * factor)
    }

    private func f64(_ value: Double) -> [UInt8] {
        let bits = value.bitPattern
        return (0..<8).map { UInt8(truncatingIfNeeded: bits >> (56 - 8 * $0)) }
    }

    /// A request: the area asked for, as Raw, from 0, 0.
    private func picture(width: Int, height: Int) {
        guard fault != .noPicture, !isWithoutRectangles, !list.contains(1010), picturesLeft != 0 else { return }
        picturesLeft = picturesLeft.map { $0 - 1 }
        answers += 1
        guard answers != unreadableAnswer else {
            return sendInRecords([0, 0, 0, 1] + [UInt8](repeating: 0, count: 8) + be32(1101))
        }
        // No more than there is: the client may not have read the newest
        // layout yet.
        let screen = shownSize
        raw(width: min(width, screen.width), height: min(height, screen.height))
        pictures += 1
        if pictures == 1, clearList.contains(1104) {
            // A shape of 2 by 2 with its hot spot at 1, 1, number 1000, in
            // a stream of its own, then the pointer's place (13).
            let content: [UInt8] = [0, 0, 0xff, 0, 0, 0x80, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 0xff, 0, 0xff, 0x80, 0, 0xff]
            let data: [UInt8] = [0x78, 0x01, 0, 20, 0, 0xeb, 0xff] + content + [0, 0, 0, 0xff, 0xff]
            let shape = be16(1) + be16(1) + be16(2) + be16(2) + be32(1104) + be32(1000) + be32(data.count) + data
            let place = be16(5) + be16(6) + be16(0) + be16(0) + be32(1100)
            sendInRecords([0, 0, 0, 2] + shape + place)
            // A notice 2 and the Mac's clipboard, vector S14, whether the
            // watch is on or not (16.3, 16.4).
            sendInRecords([0x14, 0, 0, 4, 0, 1, 0, 2])
            sendInRecords((try? Notes.vector("S14")) ?? [])
        }
        if fault == .garbageAfterPicture, pictures == 1 {
            sendInRecords([0xee] + [UInt8](repeating: 0, count: 4_999))
        }
        if fault == .secondKeyChange, pictures == 1 {
            sendInRecords([0, 0, 0, 1] + [UInt8](repeating: 0, count: 8) + [0, 0, 0x04, 0x4f] + be32(2)
                          + [UInt8](repeating: 9, count: 32))
        }
    }

    /// One update of one Raw rectangle, in one shade.
    private func raw(width: Int, height: Int) {
        let pixels = [UInt8](repeating: shade, count: width * height * 4)
        shade &+= 1
        sendInRecords([0, 0, 0, 1] + be16(0) + be16(0) + be16(width) + be16(height) + [0, 0, 0, 0] + pixels)
    }
}
