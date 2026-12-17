import Foundation
import RemoteCore
import Synchronization
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// Seeded fuzzing of what PlusARD reads from a Mac (design 10.5): the
/// challenge's reader, the opening fed a mutated login whole and cut at
/// random, the records reader fed flipped bits and random cuts, and
/// Standard mode's dialect, readers and decoder fed mutated vectors. Each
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

    // MARK: Standard mode

    /// Every Standard message of the notes' vectors, mutated, through the
    /// framer with the Standard dialect, each unit then through its reader
    /// and the decoder: nothing crashes, and the same bytes give the same
    /// outcome twice.
    func testTheStandardDialectItsReadersAndItsDecoder() throws {
        let update: [UInt8] = [0, 0, 0, 1]
        var inputs: [[UInt8]] = []
        for name in ["S7", "S8", "S9", "S10", "S11", "S12"] { inputs.append(update + (try Notes.vector(name))) }
        for name in ["S13", "S14", "S15"] { inputs.append(try Notes.vector(name)) }
        fuzz("standard") { random, name in
            let original = inputs[Int(random.next() % UInt64(inputs.count))]
            let input = Self.mutate(original, &random)
            XCTAssertEqual(Self.readStandard(input), Self.readStandard(input), name)
        }
    }

    /// A whole Standard session, its framer, its driver and its decoder as
    /// the link joins them, fed mutated records one after another: a layout,
    /// three shapes in one zlib stream, the way back to a kept shape, the
    /// extras and the clipboard; one of the session's timers fired after
    /// each record. Nothing crashes, and the same records give the same
    /// outcome twice.
    func testAWholeStandardSessionAndAStreamOverSeveralShapes() throws {
        let update: [UInt8] = [0, 0, 0, 1]
        let three: [UInt8] = [0, 0, 0, 3]
        var shapes = three + (try Notes.vector("S8"))
        shapes += Self.shape(2_002, [1, 2, 3, 0, 9])
        shapes += Self.shape(2_003, [4, 5, 6, 0, 7])
        var inputs: [[UInt8]] = [shapes]
        for name in ["S7", "S9", "S10", "S11", "S12"] { inputs.append(update + (try Notes.vector(name))) }
        for name in ["S13", "S14"] { inputs.append(try Notes.vector(name)) }
        // Unmutated, all three shapes are read: the last two continue the
        // stream the first began.
        let plain = Self.runStandard([shapes], [StandardSession.Timer.brake])
        XCTAssertEqual(plain.filter { $0.hasPrefix("decoded") }, ["decoded 2", "decoded 2", "decoded 2"])
        fuzz("session") { random, name in
            var records: [[UInt8]] = []
            var timers: [Int] = []
            for _ in 0..<(2 + Int(random.next() % 4)) {
                let original = inputs[Int(random.next() % UInt64(inputs.count))]
                records.append(random.next() % 3 == 0 ? original : Self.mutate(original, &random))
                timers.append(1 + Int(random.next() % 9))
            }
            XCTAssertEqual(Self.runStandard(records, timers), Self.runStandard(records, timers), name)
        }
    }

    /// A 1 by 1 shape that continues the stream: `content` in one stored
    /// block and the flush.
    private static func shape(_ number: UInt32, _ content: [UInt8]) -> [UInt8] {
        let length = content.count
        var data: [UInt8] = [0, UInt8(length & 0xff), UInt8(length >> 8)]
        data += [UInt8(~length & 0xff), UInt8((~length >> 8) & 0xff)]
        data += content + [0, 0, 0, 0xff, 0xff]
        let header: [UInt8] = [0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0x04, 0x50]
        let n = UInt32(data.count)
        let numbers = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: number >> $0) }
        let sizes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: n >> $0) }
        return header + numbers + sizes + data
    }

    /// The records through one framer, one session driver and one decoder,
    /// in words, until the first failure.
    private static func runStandard(_ records: [[UInt8]], _ timers: [Int]) -> [String] {
        let ledger = ChunkLedger()
        let encodings = ARDNumbers.standardEncodings
        let dialect = StandardDialect.make(limits: .standard, rfbLimits: .standard, clipboard: .fromMac)
        var size = RemotePixelSize(width: 64, height: 48)
        var framer = ServerMessageFramer(format: .bits32, size: size, listed: ListedExtensions(encodings: encodings),
                                         ledger: ledger, dialect: dialect)
        let session = StandardSession(limits: .standard, rfbLimits: .standard, quality: .balanced, clipboard: .fromMac)
        let decoder = StandardDecoder(limits: .standard)
        let serverInit = ServerInit(width: 64, height: 48, pixelFormat: .bits32, name: "", announcedMajor: 3,
                                    announcedMinor: 889, agreedMinor: 8)
        var now: UInt64 = 0
        var out: [String] = []
        var over = false
        func context() -> SessionContext {
            SessionContext(serverInit: serverInit, framebufferSize: size, format: .bits32, encodings: encodings, now: now)
        }
        func carryOut(_ effects: [SessionEffect]) {
            for effect in effects where !over {
                switch effect {
                case .decode(let unit):
                    switch decoder.decode(unit) {
                    case .success(let outputs): out.append("decoded \(outputs.count)")
                    case .failure(let failure):
                        out.append("decoder failed \(failure)")
                        over = true
                    }
                case .fail(let failure):
                    out.append("failed \(failure)")
                    over = true
                case .send(let bytes):
                    out.append("send \(bytes.count)")
                default:
                    out.append("effect")
                }
            }
        }
        carryOut(session.begin(context()))
        for (record, timer) in zip(records, timers) where !over {
            now += 400_000_000
            var items: [SessionItem] = []
            var picture = false
            do throws(RFBFailure) {
                try framer.consumeRecord(Chunk(Data(record), ledger: ledger).whole, emit: { item throws(RFBFailure) in
                    switch item {
                    case .resize(let newSize, _):
                        size = newSize
                        items.append(.framed(item))
                    case .rectBegin:
                        picture = true
                    default:
                        break
                    }
                }, extra: { item throws(RFBFailure) in
                    items.append(.dialect(item))
                })
            } catch {
                out.append("framer failed \(error)")
                over = true
            }
            for item in items { carryOut(session.framed(item, context())) }
            if picture { carryOut(session.pictureBegan(context())) }
            carryOut(session.timerFired(timer, context()))
        }
        return out
    }

    /// One record of a Standard session, read whole, in words.
    private static func readStandard(_ bytes: [UInt8]) -> [String] {
        let ledger = ChunkLedger()
        let dialect = StandardDialect.make(limits: .standard, rfbLimits: .standard, clipboard: .fromMac)
        var framer = ServerMessageFramer(format: .bits32, size: RemotePixelSize(width: 64, height: 48),
                                         listed: ListedExtensions(encodings: ARDNumbers.standardEncodings),
                                         ledger: ledger, dialect: dialect)
        let decoder = StandardDecoder(limits: .standard)
        var units: [ExtensionUnit] = []
        var out: [String] = []
        do throws(RFBFailure) {
            try framer.consumeRecord(Chunk(Data(bytes), ledger: ledger).whole, emit: { item throws(RFBFailure) in
                if case .resize(let size, _) = item { out.append("resize \(size.width)x\(size.height)") }
            }, extra: { item throws(RFBFailure) in
                if case .extensionUnit(let unit) = item { units.append(unit) } else { out.append("extra") }
            })
        } catch {
            out.append("failed \(error)")
        }
        for unit in units {
            let raw = unit.bytes.withBytes { Array($0) }
            raw.withUnsafeBytes { raw in
                out.append("layout \(String(describing: LayoutReader.read(raw, limits: .standard)))")
                out.append("keys \(String(describing: ExtrasReader.keysyms(raw, kept: 16)))")
                out.append("source \(String(describing: ExtrasReader.inputSource(raw, nameKept: 1_024)))")
                out.append("model \(String(describing: ExtrasReader.model(raw, nameKept: 256)))")
            }
            switch decoder.decode(unit) {
            case .success(let outputs): out.append("decoded \(outputs.count)")
            case .failure(let failure): out.append("decoder failed \(failure)")
            }
        }
        return out
    }
}

private extension Result {
    var success: Success? {
        if case .success(let value) = self { return value }
        return nil
    }
}
