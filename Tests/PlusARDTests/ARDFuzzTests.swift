import Foundation
import Synchronization
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// Seeded fuzzing of what PlusARD reads from a Mac (design 10.5): the
/// challenge's reader, the opening fed a mutated login whole and cut at
/// random, and the records reader fed flipped bits and random cuts. Each
/// input is named `<target>:<seed>:<case>`; a failing one prints its name,
/// and `PLUSARD_FUZZ_ONLY=<name>` runs it alone. `PLUSARD_FUZZ_CASES` sets
/// how many inputs each target tries (a few hundred by default).
///
/// Each asserts that nothing crashes and that the outcome does not depend
/// on where the bytes were cut.
final class ARDFuzzTests: XCTestCase {
    private static let seed: UInt64 = 0x00A7_D0F2
    private var cases: Int {
        Int(ProcessInfo.processInfo.environment["PLUSARD_FUZZ_CASES"] ?? "") ?? 300
    }

    private var only: (target: String, seed: UInt64, index: Int)? {
        guard let text = ProcessInfo.processInfo.environment["PLUSARD_FUZZ_ONLY"] else { return nil }
        let parts = text.split(separator: ":")
        guard parts.count == 3, let seed = UInt64(parts[1]), let index = Int(parts[2]) else { return nil }
        return (String(parts[0]), seed, index)
    }

    /// Runs `body` for every case of `target`, each with a generator of its
    /// own, and names the cases that fail.
    private func fuzz(_ target: String, _ body: (inout SplitMix64Local, String) -> Void) {
        if let only, only.target != target { return }
        let range = only.map { $0.index...$0.index } ?? 0...(cases - 1)
        for index in range {
            let seed = Self.seed ^ UInt64(index) &* 0x9E37_79B9
            var generator = SplitMix64Local(seed: seed)
            body(&generator, "\(target):\(Self.seed):\(index)")
        }
    }

    private static func mutate(_ bytes: [UInt8], _ random: inout SplitMix64Local) -> [UInt8] {
        var out = bytes
        let edits = 1 + Int(random.next() % 4)
        for _ in 0..<edits {
            guard !out.isEmpty else { break }
            let at = Int(random.next() % UInt64(out.count))
            switch random.next() % 4 {
            case 0: out[at] ^= UInt8(1 << (random.next() % 8))
            case 1: out[at] = UInt8(truncatingIfNeeded: random.next())
            case 2: out.remove(at: at)
            default: out.insert(UInt8(truncatingIfNeeded: random.next()), at: at)
            }
        }
        return out
    }

    // MARK: The challenge

    func testTheChallengeReader() throws {
        let small = try Notes.vectors(after: "### 34.2")
        let frame = try XCTUnwrap(try Notes.vectors(after: "### 34.3")["challenge"])
        var limits = ARDLimits.standard
        limits.trustedPrime = try XCTUnwrap(small["N"])
        let payload = Array(frame.dropFirst(14))
        fuzz("challenge") { random, name in
            let input = Self.mutate(payload, &random)
            let first = Result { try LoginMessages.readChallenge(input, limits: limits) }
            let again = Result { try LoginMessages.readChallenge(input, limits: limits) }
            XCTAssertEqual(first.success, again.success, name)
        }
    }

    // MARK: The opening

    /// A login with the vectors, as the opening's tests make it, with the
    /// Mac's side mutated after its greeting and list.
    func testTheOpeningWholeAndCut() throws {
        let small = try Notes.vectors(after: "### 34.2")
        let login = try Notes.vectors(after: "### 34.3")
        let stream = try XCTUnwrap(try Notes.vectors(after: "### 34.4")["in one stream"])
        let format: [UInt8] = [0x20, 0x18, 0x00, 0x01, 0x00, 0xff, 0x00, 0xff, 0x00, 0xff, 0x10, 0x08, 0, 0, 0, 0]
        let serverInit = [0x00, 0x40, 0x00, 0x30] + format + [0, 0, 0, 4] + Array("Mac1".utf8)
        let keyReply = (login["key reply, first 10"] ?? []) + TestKey.shared.der + [0]
        let mac = keyReply + (login["challenge"] ?? []) + (login["final frame"] ?? []) + [0, 0, 0, 0] + serverInit
            + stream
        let head = Array("RFB 003.889\n".utf8) + [4, 30, 33, 36, 35]
        var limits = ARDLimits.standard
        limits.trustedPrime = small["N"] ?? []
        let a = [UInt8](repeating: 0, count: 48) + (small["a"] ?? [])
        func opening() -> AppleOpening {
            let blocks = Mutex([a, Array(0xc0...0xcf)])
            let random: @Sendable (UnsafeMutableRawBufferPointer) -> Bool = { buffer in
                blocks.withLock { left in
                    guard !left.isEmpty, left[0].count == buffer.count else { return false }
                    let block = left.removeFirst()
                    for index in block.indices { buffer[index] = block[index] }
                    return true
                }
            }
            return AppleOpening(settings: AppleOpening.Settings(limits: limits, encodings: [0], random: random,
                                                                makeRecords: { _ in nil }))
        }
        fuzz("opening") { random, name in
            let input = head + Self.mutate(mac, &random)
            let whole = OpeningDriver(opening())
            whole.feed(input)
            let cut = OpeningDriver(opening())
            cut.feed(input, pieces: 1 + Int(random.next() % 40))
            XCTAssertEqual(whole.failure, cut.failure, name)
            XCTAssertEqual(whole.events, cut.events, name)
        }
    }

    // MARK: The records

    func testTheRecordsReader() throws {
        let change = try XCTUnwrap(try Notes.vectors(after: "### 34.4")["key change"])
        let loginKey = try XCTUnwrap(try Notes.vectors(after: "### 34.2")["login key"])
        func keys() -> SessionKeys {
            let keys = SessionKeys(bytes: SecretBuffer(count: 32))
            _ = loginKey.withUnsafeBytes { key in
                change.withUnsafeBytes { raw in
                    AppleOpening.decryptBlock(key: key, raw[20...].prefix(16), into: keys.bytes.pointer)
                        && AppleOpening.decryptBlock(key: key, raw[36...].prefix(16), into: keys.bytes.pointer + 16)
                }
            }
            return keys
        }
        let filler: @Sendable (UnsafeMutableRawBufferPointer) -> Bool = { buffer in
            for index in 0..<buffer.count { buffer[index] = 0xf1 }
            return true
        }
        fuzz("records") { random, name in
            guard let writer = AppleRecords(keys: keys(), limits: .standard, random: filler) else {
                return XCTFail(name)
            }
            var wire: [UInt8] = []
            for _ in 0..<(1 + Int(random.next() % 6)) {
                let message = (0..<Int(random.next() % 200)).map { _ in UInt8(truncatingIfNeeded: random.next()) }
                wire += writer.seal(message) ?? []
            }
            if random.next() % 2 == 0 { wire = Self.mutate(wire, &random) }
            func read(pieces: Int) -> ([[UInt8]], RFBFailure?) {
                guard let reader = AppleRecords(keys: keys(), limits: .standard, random: filler) else { return ([], nil) }
                var got: [[UInt8]] = []
                var at = 0
                while at < wire.count {
                    let next = min(wire.count, at + pieces)
                    reader.append(Chunk(Data(wire[at..<next]), ledger: ChunkLedger()).whole)
                    at = next
                    reading: while true {
                        switch reader.nextRecord(ledger: ChunkLedger()) {
                        case .success(let chunk?): got.append([UInt8](chunk.data))
                        case .success(nil): break reading
                        case .failure(let failure): return (got, failure)
                        }
                    }
                }
                return (got, nil)
            }
            let whole = read(pieces: max(1, wire.count))
            let cut = read(pieces: 1 + Int(random.next() % 50))
            XCTAssertTrue(whole.0 == cut.0, name)
            XCTAssertEqual(whole.1, cut.1, name)
        }
    }
}

private extension Result {
    var success: Success? {
        if case .success(let value) = self { return value }
        return nil
    }
}
