import CommonCrypto
import Foundation
import Security
import Synchronization
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// The records of docs/protocol/ard.md 9 against the vectors of 34.4, the
/// refusals of 9.4 one by one, and many messages both ways.
final class AppleRecordsTests: XCTestCase {
    private var vectors: [(label: String, bytes: [UInt8])] = []
    private var loginKey: [UInt8] = []

    override func setUpWithError() throws {
        vectors = try Notes.vectorList(after: "### 34.4")
        loginKey = try XCTUnwrap(try Notes.vectors(after: "### 34.2")["login key"])
    }

    /// The bytes of the `index`th line with this label.
    private func vector(_ label: String, _ index: Int = 0) throws -> [UInt8] {
        let all = vectors.filter { $0.label == label }
        guard index < all.count else { throw Notes.Missing(what: "\(label) \(index)") }
        return all[index].bytes
    }

    private func keys() throws -> SessionKeys {
        let change = try vector("key change")
        let keys = SessionKeys(bytes: SecretBuffer(count: 32))
        let opened = loginKey.withUnsafeBytes { key in
            change.withUnsafeBytes { raw in
                AppleOpening.decryptBlock(key: key, raw[20...].prefix(16), into: keys.bytes.pointer)
                    && AppleOpening.decryptBlock(key: key, raw[36...].prefix(16), into: keys.bytes.pointer + 16)
            }
        }
        XCTAssertTrue(opened)
        return keys
    }

    /// A filler of the first bytes of f1 to ff, as the vectors have it.
    private static let filler: @Sendable (UnsafeMutableRawBufferPointer) -> Bool = { buffer in
        for index in 0..<buffer.count { buffer[index] = UInt8(0xf1 + index) }
        return true
    }

    private func records(_ limits: ARDLimits = .standard) throws -> AppleRecords {
        try XCTUnwrap(AppleRecords(keys: try keys(), limits: limits, random: Self.filler))
    }

    private func slice(_ bytes: [UInt8]) -> ChunkSlice {
        Chunk(Data(bytes), ledger: ChunkLedger()).whole
    }

    private func open(_ layer: AppleRecords, _ bytes: [UInt8]) -> Result<[UInt8]?, RFBFailure> {
        layer.append(slice(bytes))
        return layer.nextRecord(ledger: ChunkLedger()).map { $0.map { [UInt8]($0.data) } }
    }

    func testTheKeyChangeOpensToTheSessionKeyAndTheStartBlock() throws {
        XCTAssertEqual(try keys().bytes.bytes, try vector("session key") + vector("start block"))
    }

    func testOurThreeRecordsAndTheMacsBell() throws {
        let ours = try records()
        let messages: [[UInt8]] = [[3, 0, 0, 0, 0, 0, 5, 0, 2, 0xd0], [0x0a, 0, 0, 1], [4, 1, 0, 0, 0, 0, 0, 0x61]]
        for (index, message) in messages.enumerated() {
            XCTAssertEqual(ours.seal(message), try vector("on the wire", index), "our record \(index)")
        }
        let theirs = try records()
        XCTAssertEqual(try open(theirs, try vector("on the wire", 3)).get(), [2])
        // The Mac's record 0 also opens when it comes a byte at a time.
        let slow = try records()
        let wire = try vector("on the wire", 3)
        for byte in wire.dropLast() {
            XCTAssertNil(try open(slow, [byte]).get())
        }
        XCTAssertEqual(try open(slow, [wire.last!]).get(), [2])
        XCTAssertEqual(slow.bufferedBytes, 0)
    }

    private func refusal(_ bytes: [UInt8], limits: ARDLimits = .standard) throws -> ARDFailure? {
        guard case .failure(let failure) = open(try records(limits), bytes) else { return nil }
        return ARDFailure(failure)
    }

    func testEveryOneBitChangeIsRefusedByTheDigest() throws {
        let wire = try vector("on the wire", 3)
        for bit in 0..<(32 * 8) {
            var changed = wire
            changed[2 + bit / 8] ^= UInt8(1 << (bit % 8))
            let failure = try refusal(changed)
            guard case .badRecord(let what, let counter) = failure?.kind else { return XCTFail("bit \(bit)") }
            XCTAssertTrue(what.hasPrefix("digest"), "bit \(bit): \(what)")
            XCTAssertEqual(counter, 0)
        }
    }

    func testTheSameRecordTwiceIsRefused() throws {
        let layer = try records()
        let wire = try vector("on the wire", 3)
        XCTAssertEqual(try open(layer, wire).get(), [2])
        guard case .failure(let failure) = open(layer, wire),
              case .badRecord(let what, 1) = ARDFailure(failure)?.kind else { return XCTFail("taken twice") }
        XCTAssertEqual(what, "digest")
    }

    func testSizesAreRefusedBeforeAnythingIsRead() throws {
        for size in [[0x00, 0x00], [0x00, 0x10], [0x00, 0x1f], [0xff, 0xf1]] as [[UInt8]] {
            let failure = try refusal(size)
            guard case .badRecord(let what, _) = failure?.kind else { return XCTFail("\(size)") }
            XCTAssertTrue(what.hasPrefix("size"), what)
        }
    }

    /// A record of 32 bytes under the vectors' keys with a content size of
    /// `content` and a right digest, sealed by the tests' own code.
    private func record(content: UInt8) throws -> [UInt8] {
        var plain: [UInt8] = [0, content, 2] + [UInt8](repeating: 0xf1, count: 9)
        plain += AppleRecords.digest(plain, counter: 0)
        let keys = try keys()
        var out = [UInt8](repeating: 0, count: 32)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), 0, keys.key.baseAddress, 16,
                             keys.start.baseAddress, plain, 32, &out, 32, &moved)
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        return [0x00, 0x20] + out
    }

    func testAContentSizeAboveTheRecordIsRefusedOnlyAfterTheDigest() throws {
        XCTAssertEqual(try open(try records(), try record(content: 10)).get()?.count, 10)
        let failure = try refusal(try record(content: 11))
        guard case .badRecord(let what, _) = failure?.kind else { return XCTFail("11 taken") }
        XCTAssertTrue(what.hasPrefix("content size 11"), what)
        XCTAssertEqual(failure?.progress, .hostProved)
    }

    func testAFailedLayerStaysFailedAndSealsNothing() throws {
        let layer = try records()
        _ = open(layer, [0x00, 0x10])
        XCTAssertNil(layer.seal([2]))
        guard case .failure = open(layer, try vector("on the wire", 3)) else { return XCTFail("opened after a failure") }
    }

    func testNoRecordIsReadAfterTheCountersLast() throws {
        var limits = ARDLimits.standard
        limits.recordCounterMaximum = 0
        let writer = try records()
        let reader = try records(limits)
        XCTAssertEqual(try open(reader, writer.seal([2])!).get(), [2])
        guard case .failure(let failure) = open(reader, writer.seal([2])!),
              ARDFailure(failure)?.kind == .counterLimit else { return XCTFail("a record after the last") }
        let tight = try records(limits)
        XCTAssertNotNil(tight.seal([1]))
        XCTAssertNil(tight.seal([1]))
    }

    /// The copy that the cipher read is wiped, all of it, in the memory in
    /// which it lay, whether or not a record came of it (20.8).
    func testThePlainCopyOfAMessageIsWiped() throws {
        for isFilled in [true, false] {
            let layer = try XCTUnwrap(AppleRecords(keys: try keys(), limits: .standard, random: { buffer in
                isFilled && Self.filler(buffer)
            }))
            let wipe = layer.wipe
            var (before, after): ([UInt8], [UInt8]) = ([], [])
            layer.wipe = { plain in
                before = Array(plain)
                wipe(&plain)
                after = plain
            }
            let message = [UInt8](repeating: 0x5a, count: 23)
            XCTAssertEqual(layer.seal(message) != nil, isFilled)
            XCTAssertEqual(before.dropFirst(2).prefix(23), message[...])
            XCTAssertEqual(before.count, isFilled ? 48 : 25)
            XCTAssertEqual(after, [UInt8](repeating: 0, count: before.count))
        }
    }

    func testAMessageLongerThanARecordIsNeverSealed() throws {
        let layer = try records()
        XCTAssertNil(layer.seal([UInt8](repeating: 1, count: 65_499)))
        let largest = try XCTUnwrap(layer.seal([UInt8](repeating: 1, count: 65_498)))
        XCTAssertEqual(largest.count, 2 + 65_520)
    }

    func testManyMessagesBothWaysWithRandomCuts() throws {
        var random = SplitMix64Local(seed: 94)
        let system: @Sendable (UnsafeMutableRawBufferPointer) -> Bool = { buffer in
            SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!) == errSecSuccess
        }
        let writer = try XCTUnwrap(AppleRecords(keys: try keys(), limits: .standard, random: system))
        let reader = try records()
        var wire: [UInt8] = []
        var sent: [[UInt8]] = []
        for _ in 0..<10_000 {
            let length = Int(random.next() % 600)
            let message = (0..<length).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            sent.append(message)
            wire += try XCTUnwrap(writer.seal(message))
        }
        var got: [[UInt8]] = []
        var at = 0
        while at < wire.count {
            let cut = min(wire.count, at + 1 + Int(random.next() % 3_000))
            reader.append(slice(Array(wire[at..<cut])))
            at = cut
            while case .success(let chunk?) = reader.nextRecord(ledger: ChunkLedger()) { got.append([UInt8](chunk.data)) }
        }
        XCTAssertEqual(got.count, sent.count)
        XCTAssertTrue(got == sent)
        XCTAssertEqual(reader.bufferedBytes, 0)
    }

    // MARK: Timed, by hand

    /// Sealing and opening records of 32,768 bytes, optimised, for
    /// docs/benchmarks.md. Runs only with `PLUSRFB_BENCH=1`.
    func testTheRecordsTimed() throws {
        guard ProcessInfo.processInfo.environment["PLUSRFB_BENCH"] == "1" else { return }
        let sealer = try records()
        let opener = try records()
        let message = [UInt8](repeating: 0x5a, count: 32_768)
        let count = 2_000
        var sealed: [[UInt8]] = []
        sealed.reserveCapacity(count)
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<count { sealed.append(try XCTUnwrap(sealer.seal(message))) }
        let middle = DispatchTime.now().uptimeNanoseconds
        var opened = 0
        for record in sealed where (try? open(opener, record).get())??.count == message.count { opened += 1 }
        let end = DispatchTime.now().uptimeNanoseconds
        XCTAssertEqual(opened, count)
        let megabytes = Double(count * message.count) / 1_000_000
        let sealing = megabytes / (Double(middle - start) / 1_000_000_000)
        let opening = megabytes / (Double(end - middle) / 1_000_000_000)
        print("bench-row: | sealing records of 32,768 bytes | \(Int(sealing)) MB/s |")
        print("bench-row: | opening them, the digest checked | \(Int(opening)) MB/s |")
    }
}

/// The tests' own generator of numbers, from a seed.
struct SplitMix64Local {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}
