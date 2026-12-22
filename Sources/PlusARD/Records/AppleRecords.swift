import CommonCrypto
import Foundation
import PlusRFB

/// Apple's encrypted records (docs/protocol/ard.md 9; design 3.7): one
/// AES-128 CBC chain and one counter in each direction, for the life of the
/// session, never finished and never reset. A record is opened only when
/// the one before it has been framed, and its digest is compared in full
/// before its content size is even looked at (9.3).
///
/// Confined to the link's queue, like everything of the link: sealing
/// happens in the link's writer in the order messages were appended,
/// opening in its reading loop. A bad record fails for good and nothing is
/// sent to the Mac about it (9.4).
final class AppleRecords: RecordLayer {
    private var reader: CCCryptorRef?
    private var writer: CCCryptorRef?
    private let limits: ARDLimits
    private let random: @Sendable (UnsafeMutableRawBufferPointer) -> Bool
    /// Received bytes from `start` on wait for the rest of their record.
    private var received: [UInt8] = []
    private var start = 0
    private var readCounter: UInt32 = 0
    private var writeCounter: UInt32 = 0
    /// The record under the counter's last value has been read (row 20).
    private var readAll = false
    /// The same for our own records.
    private var writtenAll = false
    private var failure: RFBFailure?
    /// What becomes of a message's plain bytes once they are sealed. A test
    /// looks at them here.
    var wipe: (inout [UInt8]) -> Void = { Digest.wipe(&$0) }

    /// Nil when the system refuses a cipher. The keys are the caller's to
    /// wipe; the cryptors keep their own copy for the session's life.
    init?(keys: SessionKeys, limits: ARDLimits, random: @escaping @Sendable (UnsafeMutableRawBufferPointer) -> Bool) {
        self.limits = limits
        self.random = random
        guard let reader = Self.cryptor(CCOperation(kCCDecrypt), keys),
              let writer = Self.cryptor(CCOperation(kCCEncrypt), keys) else { return nil }
        self.reader = reader
        self.writer = writer
    }

    deinit {
        if let reader { CCCryptorRelease(reader) }
        if let writer { CCCryptorRelease(writer) }
    }

    /// AES-128 in CBC mode with no padding of its own (9.2).
    private static func cryptor(_ operation: CCOperation, _ keys: SessionKeys) -> CCCryptorRef? {
        var made: CCCryptorRef?
        let status = CCCryptorCreate(operation, CCAlgorithm(kCCAlgorithmAES), 0, keys.key.baseAddress,
                                     kCCKeySizeAES128, keys.start.baseAddress, &made)
        return status == kCCSuccess ? made : nil
    }

    // MARK: RecordLayer

    func append(_ bytes: ChunkSlice) {
        bytes.withBytes { received.append(contentsOf: $0) }
    }

    var bufferedBytes: Int { received.count - start }

    func nextRecord(ledger: ChunkLedger) -> Result<Chunk?, RFBFailure> {
        if let failure { return .failure(failure) }
        let available = received.count - start
        guard available >= 2 else { return .success(nil) }
        let size = Int(received[start]) << 8 | Int(received[start + 1])
        // Row 17, before anything is read or allocated.
        guard size % ARDNumbers.Record.blockBytes == 0, limits.recordSizes.contains(size) else {
            return fail(.badRecord("size \(size)", counter: readCounter))
        }
        guard available >= 2 + size else { return .success(nil) }
        // Row 20: the record after the counter's last is not read.
        guard !readAll else { return fail(.counterLimit) }
        var plain = [UInt8](repeating: 0, count: size)
        let opened = received.withUnsafeBytes { raw in
            run(reader, UnsafeRawBufferPointer(rebasing: raw[(start + 2)..<(start + 2 + size)]), into: &plain)
        }
        guard opened else { return fail(.system("the record cipher")) }
        start += 2 + size
        compact()
        // The digest first, compared in full (9.3, step 3).
        let digestAt = size - ARDNumbers.Record.digestBytes
        guard Self.digestMatches(plain, counter: readCounter, at: digestAt) else {
            return fail(.badRecord(readCounter == 0 ? "digest; the login key is wrong" : "digest",
                                   counter: readCounter))
        }
        if readCounter == limits.recordCounterMaximum { readAll = true } else { readCounter += 1 }
        // Row 18, only now.
        let content = Int(plain[0]) << 8 | Int(plain[1])
        guard content <= size - ARDNumbers.Record.overheadBytes else {
            return fail(.badRecord("content size \(content) in \(size)", counter: readCounter))
        }
        return .success(Chunk(Data(plain[2..<(2 + content)]), ledger: ledger))
    }

    func seal(_ message: [UInt8]) -> [UInt8]? {
        // Row 77; and no record of ours after the counter's last.
        guard failure == nil, !writtenAll, message.count <= limits.recordContentMaximum else { return nil }
        let size = (message.count + ARDNumbers.Record.overheadBytes + 15) / 16 * 16
        let filler = size - ARDNumbers.Record.overheadBytes - message.count
        // Room for all of it: an array that grew would leave the message
        // behind in the memory it lets go.
        var plain: [UInt8] = []
        plain.reserveCapacity(size)
        defer { wipe(&plain) }
        ARDNumbers.append(UInt16(message.count), to: &plain)
        plain += message
        var padding = [UInt8](repeating: 0, count: filler)
        if filler > 0 { guard padding.withUnsafeMutableBytes({ random($0) }) else { return nil } }
        plain += padding
        plain += Self.digest(plain, counter: writeCounter)
        if writeCounter == limits.recordCounterMaximum { writtenAll = true } else { writeCounter += 1 }
        var sealed = [UInt8](repeating: 0, count: size)
        guard plain.withUnsafeBytes({ run(writer, $0, into: &sealed) }) else { return nil }
        var record: [UInt8] = []
        ARDNumbers.append(UInt16(size), to: &record)
        return record + sealed
    }

    // MARK: Work

    private func fail(_ kind: ARDFailure.Kind) -> Result<Chunk?, RFBFailure> {
        let failed = ARDFailure(kind, .hostProved).rfb
        failure = failed
        received = []
        start = 0
        return .failure(failed)
    }

    /// Whole blocks through the chain, into a buffer of their own (CBC does
    /// not work in place, 9.2).
    private func run(_ cryptor: CCCryptorRef?, _ input: UnsafeRawBufferPointer, into output: inout [UInt8]) -> Bool {
        guard let cryptor, input.count == output.count else { return false }
        var moved = 0
        let status = output.withUnsafeMutableBytes { out in
            CCCryptorUpdate(cryptor, input.baseAddress, input.count, out.baseAddress, out.count, &moved)
        }
        return status == kCCSuccess && moved == input.count
    }

    /// Lets go of what has been read, now and then, without moving bytes on
    /// every record.
    private func compact() {
        if start == received.count {
            received.removeAll(keepingCapacity: true)
            start = 0
        } else if start > 65_536 {
            received.removeFirst(start)
            start = 0
        }
    }

    /// SHA-1 of the counter, as 4 bytes, and the bytes in front (9.1).
    static func digest(_ plain: [UInt8], counter: UInt32) -> [UInt8] {
        var number: [UInt8] = []
        ARDNumbers.append(counter, to: &number)
        var out = [UInt8](repeating: 0, count: Digest.sha1Bytes)
        number.withUnsafeBytes { counterBytes in
            plain.withUnsafeBytes { body in
                out.withUnsafeMutableBufferPointer { Digest.sha1([counterBytes, body], into: $0.baseAddress!) }
            }
        }
        return out
    }

    /// The record's own digest is the one of its counter and its bytes in
    /// front, every byte compared.
    private static func digestMatches(_ plain: [UInt8], counter: UInt32, at digestAt: Int) -> Bool {
        let expected = digest(Array(plain[0..<digestAt]), counter: counter)
        return LoginMessages.equalInFull(expected, Array(plain[digestAt...]))
    }
}
