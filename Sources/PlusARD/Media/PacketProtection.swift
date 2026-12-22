import CommonCrypto
import Foundation

/// Why a packet was not opened. Each one means the same to the session: the
/// packet is dropped and counted (docs/protocol/ard.md 32.4), because
/// anybody on the path can send one.
enum PacketRefusal: Error, Equatable, Sendable {
    /// Row 56: too short to hold anything, or too long.
    case size
    /// Not version 2, or a header that leaves no content (22.3).
    case header
    /// Row 58: a new source, and no place left for one.
    case sources
    /// Row 61: too far behind the newest of its source.
    case late
    /// Its number has been accepted before (22.5).
    case repeated
    /// The tag is not the packet's.
    case tag
    /// The system's cipher failed. The only refusal after which the bytes
    /// may not be as they came.
    case system
}

/// A media packet that passed its check and was decrypted where it lies.
struct OpenedMedia: Equatable, Sendable {
    let source: UInt32
    /// Its place among all packets of its source: the rollover count, then
    /// the sequence number, in 48 bits. Unlike the sequence number alone it
    /// never starts again from zero, so places compare as numbers.
    let place: UInt64
    /// How far that is ahead of the newest one before it, below zero when it
    /// is behind. Nil for the first packet of its source. More than half a
    /// round is what the sequence number alone would get wrong.
    let ahead: Int?
    /// Where the content lies in the packet, padding included; in front of
    /// it is the header with its optional parts, behind it the tag.
    let content: Range<Int>
}

/// A packet of reports that passed its check: its first `bytes` bytes are
/// the RTCP packets in the clear.
struct OpenedReport: Equatable, Sendable {
    let source: UInt32
    let number: UInt32
    let bytes: Int
}

/// Opens the packets of one flow that come down under one 46-byte key
/// (22): the tag first, and only what passed is decrypted, in place, and
/// moves any state. A packet that is refused is left as it came.
///
/// Confined to one queue, the media receiver's. It allocates when a new
/// source has passed its first check and for no other packet: some 9,000
/// of them come in a second.
final class PacketOpener {
    private let mediaCipher: PacketCipher
    private let reportCipher: PacketCipher
    private let limits: ARDLimits
    private var media: SourceTable
    private var reports: SourceTable

    /// `sources` is row 58's number: 8 for the picture, 2 for sound. Nil
    /// when the key is not 46 bytes long or the system refuses a cipher. The
    /// key is the caller's to wipe.
    init?(mediaKey: SecretBuffer, sources: Int, limits: ARDLimits) {
        guard let media = PacketCipher(mediaKey: mediaKey, .packetKey, .packetTag, .packetSalt),
              let reports = PacketCipher(mediaKey: mediaKey, .reportKey, .reportTag, .reportSalt) else { return nil }
        mediaCipher = media
        reportCipher = reports
        self.limits = limits
        self.media = SourceTable(most: sources, window: limits.mediaPacketWindow)
        self.reports = SourceTable(most: sources, window: limits.mediaPacketWindow)
    }

    /// Sources that media has been accepted from.
    var mediaSources: Int { media.count }

    /// Opens a media packet (RTP) where it lies.
    func openMedia(_ packet: UnsafeMutableRawBufferPointer) throws(PacketRefusal) -> OpenedMedia {
        // Row 56, before anything is read.
        let end = packet.count - ARDNumbers.MediaProtection.tagBytes
        guard end > ARDNumbers.MediaProtection.headerBytes, packet.count <= limits.mediaPacketBytes else {
            throw .size
        }
        let bytes = UnsafeRawBufferPointer(packet)
        guard let header = Self.headerBytes(bytes, end: end) else { throw .header }
        let sequence = bytes.loadUnaligned(fromByteOffset: 2, as: UInt16.self).bigEndian
        let source = bytes.loadUnaligned(fromByteOffset: 8, as: UInt32.self).bigEndian
        let known = media.index(of: source)
        guard known != nil || media.hasRoom else { throw .sources }

        // The place nearest to the newest one, then the same sequence number
        // with one rollover more (22.5). What the first one was refused for
        // is what the caller hears.
        let nearest = media.nearestPlace(sequence, at: known)
        var refused: PacketRefusal?
        for rounds in 0..<Int64(limits.mediaPacketChecks) {
            let place = nearest + rounds << 16
            guard let refusal = refusal(of: place, bytes, end, known) else {
                return try accept(place, packet, header..<end, source, known)
            }
            refused = refused ?? refusal
            if refusal == .repeated { break }
        }
        // A source that is refused again and again may be far ahead, as after
        // minutes in which nobody read its packets.
        if let known, media.isSearchDue(at: known, limits) {
            for rounds in 1..<Int64(limits.mediaPacketReach) {
                let place = nearest + rounds << 16
                if refusal(of: place, bytes, end, known) == nil {
                    media.isFound(at: known)
                    return try accept(place, packet, header..<end, source, known)
                }
            }
        }
        throw refused ?? .tag
    }

    /// Why this packet does not have this place. Nil when it has.
    private func refusal(of place: Int64, _ packet: UnsafeRawBufferPointer, _ end: Int, _ known: Int?) -> PacketRefusal? {
        if let refusal = media.refusal(of: place, at: known) { return refusal }
        return mediaCipher.tagMatches(packet, coveredBytes: end, rollover: Self.rollover(place)) ? nil : .tag
    }

    private func accept(_ place: Int64, _ packet: UnsafeMutableRawBufferPointer, _ content: Range<Int>,
                        _ source: UInt32, _ known: Int?) throws(PacketRefusal) -> OpenedMedia {
        let number = UInt64(place)
        guard mediaCipher.crypt(UnsafeMutableRawBufferPointer(rebasing: packet[content]), source: source,
                                number: number) else { throw .system }
        let ahead = known.map { Int(place - media.newest(at: $0)) }
        media.accept(place, from: source, at: known)
        return OpenedMedia(source: source, place: number, ahead: ahead, content: content)
    }

    /// Opens a packet of reports (RTCP) where it lies (22.6).
    func openReport(_ packet: UnsafeMutableRawBufferPointer) throws(PacketRefusal) -> OpenedReport {
        let covered = packet.count - ARDNumbers.MediaProtection.tagBytes
        let end = covered - ARDNumbers.MediaProtection.reportWordBytes
        let head = ARDNumbers.MediaProtection.reportHeadBytes
        guard end >= head, packet.count <= limits.mediaPacketBytes else { throw .size }
        let bytes = UnsafeRawBufferPointer(packet)
        guard Self.isVersion2(bytes) else { throw .header }
        let source = bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self).bigEndian
        let word = bytes.loadUnaligned(fromByteOffset: end, as: UInt32.self).bigEndian
        let number = word & ~ARDNumbers.MediaProtection.reportEncrypted
        let known = reports.index(of: source)
        guard known != nil || reports.hasRoom else { throw .sources }
        if let refusal = reports.refusal(of: Int64(number), at: known) { throw refusal }
        guard reportCipher.tagMatches(bytes, coveredBytes: covered, rollover: nil) else { throw .tag }
        if word & ARDNumbers.MediaProtection.reportEncrypted != 0 {
            let content = UnsafeMutableRawBufferPointer(rebasing: packet[head..<end])
            guard reportCipher.crypt(content, source: source, number: UInt64(number)) else { throw .system }
        }
        reports.accept(Int64(number), from: source, at: known)
        return OpenedReport(source: source, number: number, bytes: end)
    }

    /// The rollover count of a place that is not below zero.
    private static func rollover(_ place: Int64) -> UInt32 { UInt32(truncatingIfNeeded: place >> 16) }

    private static func isVersion2(_ packet: UnsafeRawBufferPointer) -> Bool { packet[0] >> 6 == 2 }

    /// How long a media packet's header is with its optional parts (22.3).
    /// Nil when it is not version 2 or leaves no content in front of `end`,
    /// which lies behind the 12 bytes every header has.
    private static func headerBytes(_ packet: UnsafeRawBufferPointer, end: Int) -> Int? {
        guard isVersion2(packet) else { return nil }
        var length = ARDNumbers.MediaProtection.headerBytes + 4 * Int(packet[0] & 0x0f)
        if packet[0] & 0x10 != 0 {
            guard length + 4 <= end else { return nil }
            length += 4 + 4 * Int(packet.loadUnaligned(fromByteOffset: length + 2, as: UInt16.self).bigEndian)
        }
        return length < end ? length : nil
    }
}

/// The numbers of the reports we send on one flow: from 0 on, and none comes
/// twice (22.6, 22.7). They belong to the flow and not to its key, so there
/// is one of these for as long as the flow lives, and every sealer of that
/// flow is given it. New keys go on counting where the old ones stopped, and
/// so does a sealer made once more with the same key.
///
/// Confined to the queue of its sealers.
final class ReportNumbers {
    private let last: UInt32
    /// Nil once the last number has been used.
    private var next: UInt32? = 0

    init(limits: ARDLimits) { last = limits.reportNumberMaximum }

    /// The next number, which is used up with this. Nil when none is left.
    func take() -> UInt32? {
        guard let number = next else { return nil }
        next = number == last ? nil : number + 1
        return number
    }
}

/// Protects the reports we send on one flow, with that flow's key for the
/// way up (22.6) and its next number, whichever source a report names.
final class ReportSealer {
    private let cipher: PacketCipher
    private let numbers: ReportNumbers

    /// Nil as for `PacketOpener`.
    init?(mediaKey: SecretBuffer, numbers: ReportNumbers) {
        guard let cipher = PacketCipher(mediaKey: mediaKey, .reportKey, .reportTag, .reportSalt) else { return nil }
        self.cipher = cipher
        self.numbers = numbers
    }

    /// The RTCP packets of one UDP packet, protected. Nil when there is no
    /// whole head, when the numbers are used up, or when the system refuses.
    func seal(_ report: [UInt8]) -> [UInt8]? {
        let head = ARDNumbers.MediaProtection.reportHeadBytes
        guard report.count >= head, let number = numbers.take() else { return nil }
        let tagBytes = ARDNumbers.MediaProtection.tagBytes
        let covered = report.count + ARDNumbers.MediaProtection.reportWordBytes
        var packet: [UInt8] = []
        packet.reserveCapacity(covered + tagBytes)
        packet += report
        ARDNumbers.append(number | ARDNumbers.MediaProtection.reportEncrypted, to: &packet)
        packet += repeatElement(0, count: tagBytes)
        let sealed = packet.withUnsafeMutableBytes { raw in
            let source = raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self).bigEndian
            let content = UnsafeMutableRawBufferPointer(rebasing: raw[head..<report.count])
            guard cipher.crypt(content, source: source, number: UInt64(number)) else { return false }
            let tag = cipher.tag(UnsafeRawBufferPointer(rebasing: raw[..<covered]), rollover: nil)
            raw.baseAddress!.advanced(by: covered).copyMemory(from: tag, byteCount: tagBytes)
            return true
        }
        return sealed ? packet : nil
    }
}

/// The cipher, the salt and the tag key of one kind of packet in one
/// direction (22.3, 22.4). It knows nothing of packets' layouts or numbers.
final class PacketCipher {
    private let key: SecretBuffer
    private let tagKey: SecretBuffer
    /// The salt in the places it has in every counter block: bytes 0 to 7,
    /// and bytes 8 to 13 with two zero bytes behind them.
    private let saltFront: UInt64
    private let saltBack: UInt64
    private var cryptor: CCCryptorRef?
    /// Kept here and not on the stack, so that nothing of the tag key is
    /// left behind on it 9,000 times a second.
    private let context: UnsafeMutablePointer<CCHmacContext>
    private let digest = SecretBuffer(count: Digest.sha1Bytes)
    /// Gives a cryptor another counter block. A test puts one here that
    /// refuses.
    var reset: (CCCryptorRef?, UnsafeRawPointer?) -> CCCryptorStatus = CCCryptorReset

    init?(key: SecretBuffer, tagKey: SecretBuffer, salt: SecretBuffer) {
        guard key.count == ARDNumbers.MediaKeyLabel.packetKey.bytes,
              salt.count == ARDNumbers.MediaKeyLabel.packetSalt.bytes else { return nil }
        self.key = key
        self.tagKey = tagKey
        saltFront = salt.raw.loadUnaligned(as: UInt64.self).bigEndian
        // Bytes 6 to 13, without the first two of them.
        saltBack = salt.raw.loadUnaligned(fromByteOffset: 6, as: UInt64.self).bigEndian << 16
        context = .allocate(capacity: 1)
        context.initialize(to: CCHmacContext())
        cryptor = Self.cryptor(key.raw, block: (0, 0))
        guard cryptor != nil else { return nil }
    }

    /// The cipher of three of the six keys made from a 46-byte key.
    convenience init?(mediaKey: SecretBuffer, _ key: ARDNumbers.MediaKeyLabel, _ tag: ARDNumbers.MediaKeyLabel,
                      _ salt: ARDNumbers.MediaKeyLabel) {
        guard let key = Self.derive(key, from: mediaKey), let tag = Self.derive(tag, from: mediaKey),
              let salt = Self.derive(salt, from: mediaKey) else { return nil }
        self.init(key: key, tagKey: tag, salt: salt)
    }

    deinit {
        if let cryptor { CCCryptorRelease(cryptor) }
        Digest.wipe(&context.pointee)
        context.deallocate()
    }

    /// One of the six keys (22.2): zeros encrypted under the master key,
    /// with the label in the counter block.
    static func derive(_ label: ARDNumbers.MediaKeyLabel, from mediaKey: SecretBuffer) -> SecretBuffer? {
        let keyBytes = ARDNumbers.MediaProtection.masterKeyBytes
        let saltBytes = ARDNumbers.MediaProtection.masterSaltBytes
        guard mediaKey.count == keyBytes + saltBytes else { return nil }
        var block: (UInt64, UInt64) = (0, 0)
        withUnsafeMutableBytes(of: &block) { raw in
            raw.copyMemory(from: UnsafeRawBufferPointer(rebasing: mediaKey.raw[keyBytes...]))
            raw[ARDNumbers.MediaProtection.labelAt] ^= label.rawValue
        }
        defer { Digest.wipe(&block) }
        guard let cryptor = cryptor(UnsafeRawBufferPointer(rebasing: mediaKey.raw[..<keyBytes]), block: block) else {
            return nil
        }
        defer { CCCryptorRelease(cryptor) }
        let out = SecretBuffer(count: label.bytes)
        return run(cryptor, UnsafeMutableRawBufferPointer(start: out.pointer, count: out.count)) ? out : nil
    }

    // MARK: The cipher

    /// The counter block of one packet (22.3), in the order of the wire.
    /// `number` is a media packet's place or a report's number.
    func block(source: UInt32, number: UInt64) -> (UInt64, UInt64) {
        ((saltFront ^ UInt64(source)).bigEndian, (saltBack ^ number << 16).bigEndian)
    }

    /// Encrypts or decrypts where the bytes lie; the two are the same.
    func crypt(_ bytes: UnsafeMutableRawBufferPointer, source: UInt32, number: UInt64) -> Bool {
        let block = block(source: source, number: number)
        let status = withUnsafeBytes(of: block) { reset(cryptor, $0.baseAddress) }
        if status != kCCSuccess {
            // Apple's header is of two minds about this call (22.3).
            guard let fresh = Self.cryptor(key.raw, block: block) else { return false }
            if let cryptor { CCCryptorRelease(cryptor) }
            cryptor = fresh
        }
        return Self.run(cryptor, bytes)
    }

    /// AES in counter mode from `block` on.
    private static func cryptor(_ key: UnsafeRawBufferPointer, block: (UInt64, UInt64)) -> CCCryptorRef? {
        var made: CCCryptorRef?
        let status = withUnsafeBytes(of: block) { block in
            CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
                                    CCPadding(ccNoPadding), block.baseAddress, key.baseAddress, key.count, nil, 0, 0,
                                    CCModeOptions(kCCModeOptionCTR_BE), &made)
        }
        return status == kCCSuccess ? made : nil
    }

    /// Counter mode may write over its input (22.3).
    private static func run(_ cryptor: CCCryptorRef?, _ bytes: UnsafeMutableRawBufferPointer) -> Bool {
        guard let cryptor else { return false }
        guard bytes.count > 0 else { return true }
        var moved = 0
        let status = CCCryptorUpdate(cryptor, bytes.baseAddress, bytes.count, bytes.baseAddress, bytes.count, &moved)
        return status == kCCSuccess && moved == bytes.count
    }

    // MARK: The tag

    /// HMAC-SHA1 over the bytes and, for media, the rollover count (22.4).
    /// The tag is the first 10 bytes at the pointer, which hold until the
    /// next call.
    func tag(_ covered: UnsafeRawBufferPointer, rollover: UInt32?) -> UnsafeRawPointer {
        CCHmacInit(context, CCHmacAlgorithm(kCCHmacAlgSHA1), tagKey.pointer, tagKey.count)
        CCHmacUpdate(context, covered.baseAddress, covered.count)
        if let rollover {
            withUnsafeBytes(of: rollover.bigEndian) { CCHmacUpdate(context, $0.baseAddress, $0.count) }
        }
        CCHmacFinal(context, digest.pointer)
        return UnsafeRawPointer(digest.pointer)
    }

    /// The tag behind the first `coveredBytes` bytes of the packet is
    /// theirs. All its bytes are compared, whatever the first ones are.
    func tagMatches(_ packet: UnsafeRawBufferPointer, coveredBytes: Int, rollover: UInt32?) -> Bool {
        let tagBytes = ARDNumbers.MediaProtection.tagBytes
        guard packet.count == coveredBytes + tagBytes, let base = packet.baseAddress else { return false }
        let expected = tag(UnsafeRawBufferPointer(start: base, count: coveredBytes), rollover: rollover)
        return timingsafe_bcmp(expected, base + coveredBytes, tagBytes) == 0
    }
}

/// What has been accepted from the sources of one kind of packet (22.5).
/// Every change is made by `accept`, which is called for packets that have
/// passed their check.
private struct SourceTable {
    private var sources: [Arrivals] = []
    private let most: Int
    private let window: Int

    init(most: Int, window: Int) {
        self.most = most
        self.window = window
    }

    var count: Int { sources.count }
    var hasRoom: Bool { sources.count < most }

    func index(of source: UInt32) -> Int? {
        for index in sources.indices where sources[index].source == source { return index }
        return nil
    }

    /// The place with this sequence number that lies nearest to the newest
    /// one. A new source is taken to begin with the rollover count 0. Below
    /// zero when that would be before the first packet.
    func nearestPlace(_ sequence: UInt16, at index: Int?) -> Int64 {
        guard let index else { return Int64(sequence) }
        let newest = sources[index].newest
        return newest + Int64(Int16(bitPattern: sequence &- UInt16(truncatingIfNeeded: newest)))
    }

    func newest(at index: Int) -> Int64 { sources[index].newest }

    /// A packet of this source has been refused. Whether it is worth a search.
    mutating func isSearchDue(at index: Int, _ limits: ARDLimits) -> Bool {
        sources[index].isSearchDue(limits)
    }

    /// The search was not in vain.
    mutating func isFound(at index: Int) { sources[index].refusedSinceSearch = nil }

    /// Nil when nothing speaks against the number but its tag.
    func refusal(of number: Int64, at index: Int?) -> PacketRefusal? {
        guard number >= 0 else { return .late }
        guard let index else { return nil }
        return sources[index].refusal(of: number)
    }

    mutating func accept(_ number: Int64, from source: UInt32, at index: Int?) {
        if let index {
            sources[index].accept(number)
        } else {
            sources.append(Arrivals(source: source, first: number, window: window))
        }
    }
}

/// The numbers accepted from one source.
private struct Arrivals {
    let source: UInt32
    private(set) var newest: Int64
    /// One slot for each number of the window and one for the newest, each
    /// with the last number accepted there. A jump ahead has nothing to
    /// clear: what a slot holds from before is another number.
    private var accepted: [Int64]
    /// Refused since the last one that was accepted, and since the last
    /// search, if that was in vain.
    private var refusedInARow = 0
    var refusedSinceSearch: Int?

    init(source: UInt32, first: Int64, window: Int) {
        self.source = source
        newest = first
        accepted = [Int64](repeating: -1, count: window + 1)
        accept(first)
    }

    func refusal(of number: Int64) -> PacketRefusal? {
        if number > newest { return nil }
        if newest - number >= Int64(accepted.count) { return .late }
        return accepted[slot(number)] == number ? .repeated : nil
    }

    mutating func accept(_ number: Int64) {
        accepted[slot(number)] = number
        newest = max(newest, number)
        refusedInARow = 0
    }

    /// The count of those since a search goes on over packets that are
    /// accepted, so that nobody who mixes forged ones among them gets more
    /// than his share of our time.
    mutating func isSearchDue(_ limits: ARDLimits) -> Bool {
        refusedInARow += 1
        refusedSinceSearch? += 1
        guard refusedInARow >= limits.refusalsBeforeSearch,
              refusedSinceSearch ?? .max >= limits.refusalsBetweenSearches else { return false }
        refusedSinceSearch = 0
        return true
    }

    private func slot(_ number: Int64) -> Int { Int(number % Int64(accepted.count)) }
}
