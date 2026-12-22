import Foundation
import RemoteCore
import Synchronization
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// Seeded fuzzing of what PlusARD reads from a Mac (design 10.5): the
/// challenge's reader, the opening fed a mutated login whole and cut at
/// random, the records reader fed flipped bits and random cuts, protected
/// media packets lost, doubled, shuffled and mutated, and Standard mode's
/// dialect, readers and decoder fed mutated vectors. Each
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

    // MARK: Protected media packets

    /// Packets and reports of three sources, made by the tests' own second
    /// way, then lost, doubled, shuffled and mutated on the way. A packet
    /// opens to what was sent, once, exactly when a simple list of what has
    /// been accepted says that it may; a mutated one never does.
    func testProtectedMediaPackets() {
        fuzz("protection") { random, name in
            let mediaKey = (0..<46).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            let maker = PacketMaker(mediaKey: mediaKey)
            // In half of them with the search of 22.5, which depends on every
            // packet that was refused, also on the mutated ones: then the list
            // only says what opens at the least.
            var limits = ARDLimits.standard
            let searches = random.next() % 2 == 0
            if !searches { limits.refusalsBeforeSearch = .max }
            guard let opener = PacketOpener(mediaKey: PacketProtectionTests.secret(mediaKey), sources: 3,
                                            limits: limits) else { return XCTFail(name) }
            struct Sent {
                let source: UInt32
                let place: Int
                let isReport: Bool
                let clear: [UInt8]
                let wire: [UInt8]
            }
            // Three sources that begin anywhere, often near the restart.
            var next = (0..<3).map { _ in
                random.next() % 2 == 0 ? 65_500 + Int(random.next() % 36) : Int(random.next() % 65_536)
            }
            var numbers = [0, 0, 0]
            var stream: [Sent] = []
            for _ in 0..<60 {
                let which = Int(random.next() % 3)
                let source = 0x1000 + UInt32(which)
                let content = (0..<(1 + Int(random.next() % 40))).map { _ in UInt8(truncatingIfNeeded: random.next()) }
                if random.next() % 5 == 0 {
                    let clear = [0x80, 200, 0, 1] + PacketMaker.bytes(UInt64(source), 4) + content
                    let number = numbers[which]
                    numbers[which] += random.next() % 10 == 0 ? 1_500 : 1
                    stream.append(Sent(source: source, place: number, isReport: true, clear: clear,
                                       wire: maker.report(clear, number: UInt32(number),
                                                          encrypted: random.next() % 4 != 0)))
                } else {
                    let place = next[which]
                    let step = random.next() % 20
                    next[which] += step == 0 ? 60_000 : step == 1 ? 1_020 : 1
                    let count = Int(random.next() % 3)
                    let header = PacketMaker.header(source: source, sequence: UInt16(place & 0xffff),
                                                    first: 0x80 | UInt8(count)) + [UInt8](repeating: 7, count: 4 * count)
                    stream.append(Sent(source: source, place: place, isReport: false, clear: header + content,
                                       wire: maker.media(header, content, rollover: UInt32(place >> 16))))
                }
            }
            for index in stream.indices {
                stream.swapAt(index, min(stream.count - 1, index + Int(random.next() % 6)))
            }
            // What has been accepted, by source, media at 0 and reports at 1.
            var accepted: [[UInt32: Set<Int>]] = [[:], [:]]
            func mayOpen(_ sent: Sent) -> Bool {
                guard let before = accepted[sent.isReport ? 1 : 0][sent.source], let newest = before.max() else {
                    return sent.isReport || sent.place < 2 * 65_536
                }
                if sent.place <= newest { return newest - sent.place <= 1_024 && !before.contains(sent.place) }
                if sent.isReport || sent.place - newest < 32_768 { return true }
                // A whole restart ahead of one that has come, it looks like
                // that one again (22.5).
                return sent.place - newest < 98_304 && !before.contains(sent.place - 65_536)
            }
            func deliver(_ sent: Sent, _ bytes: [UInt8]) -> [UInt8]? {
                var copy = bytes
                return copy.withUnsafeMutableBytes { raw -> [UInt8]? in
                    if sent.isReport {
                        guard let opened = try? opener.openReport(raw) else { return nil }
                        return Array(raw[..<opened.bytes])
                    }
                    guard let opened = try? opener.openMedia(raw) else { return nil }
                    return Array(raw[..<opened.content.upperBound])
                }
            }
            for sent in stream {
                if random.next() % 8 == 0 { continue }
                if random.next() % 3 == 0 {
                    let changed = Self.mutate(sent.wire, &random)
                    if changed != sent.wire { XCTAssertNil(deliver(sent, changed), name) }
                }
                for _ in 0..<(random.next() % 6 == 0 ? 2 : 1) {
                    var expected = mayOpen(sent)
                    let opened = deliver(sent, sent.wire)
                    if searches, !expected, opened != nil, !sent.isReport,
                       let newest = accepted[0][sent.source]?.max(), sent.place >= newest + 64_512 {
                        expected = true
                    }
                    XCTAssertEqual(opened, expected ? sent.clear : nil, "\(name) at \(sent.place)")
                    if expected { accepted[sent.isReport ? 1 : 0][sent.source, default: []].insert(sent.place) }
                }
            }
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
        // A message 28, and what comes with encoding 1010 (20.1, 20.7).
        inputs.append([28] + [UInt8](repeating: 9, count: 30))
        inputs.append(update + [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x03, 0xf2] + MediaAnswerTests.answer([], []))
        fuzz("standard") { random, name in
            let original = inputs[Int(random.next() % UInt64(inputs.count))]
            let input = Self.mutate(original, &random)
            XCTAssertEqual(Self.readStandard(input), Self.readStandard(input), name)
        }
    }

    /// What a Mac says about media, mutated: nothing crashes, the same bytes
    /// say the same twice, and whatever is read out of them was in them.
    func testWhatAMacSaysAboutMedia() throws {
        fuzz("media-announcement") { random, name in
            func bytes(_ most: UInt64) -> Data {
                Data((0..<Int(random.next() % most)).map { _ in UInt8(truncatingIfNeeded: random.next()) })
            }
            func list() -> [UInt8] {
                var items: [String: Any] = [ARDNumbers.MediaExchange.mediaBlobName: bytes(400),
                                            ARDNumbers.MediaExchange.endpointInfoName: bytes(40)]
                for index in 0..<Int(random.next() % 20) { items["other \(index)"] = index % 2 == 0 ? bytes(9) : index }
                // Or the packed part alone, without a list around it.
                if random.next() % 3 == 0 { return [0x78, 0xda] + [UInt8](bytes(400)) }
                return (try? MediaAnswerTests.binary(items)) ?? []
            }
            let lists = (list(), list())
            func read(_ input: [UInt8]) -> MediaAnnouncement {
                input.withUnsafeBytes { MediaAnnouncement.read($0, limits: .standard) }
            }
            let good = MediaAnswerTests.answer(lists.0, lists.1)
            guard case .answer = read(good) else { return XCTFail("\(name): the good one") }
            // Most changes leave the front alone, so that the lists are read.
            var input = Self.mutate(good, &random)
            if random.next() % 4 != 0 {
                input = MediaAnswerTests.answer(Self.mutate(lists.0, &random), random.next() % 2 == 0
                                                    ? lists.1 : Self.mutate(lists.1, &random))
            }
            let said = read(input)
            XCTAssertEqual(said, read(input), name)
            guard case .answer(let answer) = said else { return }
            for part in [answer.sound?.mediaBlob, answer.sound?.endpointInfo, answer.picture?.mediaBlob,
                         answer.picture?.endpointInfo].compactMap({ $0 }) where !part.isEmpty {
                XCTAssertNotNil(Data(input).range(of: Data(part)), name)
            }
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
        inputs.append([28] + [UInt8](repeating: 9, count: 30))
        inputs.append(update + [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x03, 0xf2] + MediaAnswerTests.answer([], []))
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
