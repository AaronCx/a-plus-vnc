import Foundation
import RemoteCore
import XCTest
@testable import PlusARD

/// Seeded fuzzing of what PlusARD reads from a Mac's media packets
/// (docs/protocol/ard.md 21.1, 23, 26 and 28), named and repeated like the
/// inputs of ARDFuzzTests: `PLUSARD_FUZZ_ONLY=<target>:<seed>:<case>` runs
/// one alone, `PLUSARD_FUZZ_CASES` sets how many each target tries.
///
/// A packet that gets this far has passed its check, so only the Mac itself
/// can send these. Each test asserts that nothing crashes or runs for ever,
/// that every limit holds, and that the same input gives the same outcome.
final class MediaFuzzTests: XCTestCase {
    private static let seed: UInt64 = 0x00A7_D0F3

    /// `share`: a target whose cases are long tries one of so many.
    static func each(_ target: String, share: Int = 1, _ body: (inout SplitMix64Local, String) -> Void) {
        let environment = ProcessInfo.processInfo.environment
        var range = 0..<(Int(environment["PLUSARD_FUZZ_CASES"] ?? "") ?? 300) / share
        if let parts = environment["PLUSARD_FUZZ_ONLY"]?.split(separator: ":"), parts.count == 3,
           let index = Int(parts[2]) {
            guard parts[0] == target else { return }
            range = index..<(index + 1)
        }
        for index in range {
            var random = SplitMix64Local(seed: Self.seed ^ UInt64(index) &* 0x9E37_79B9)
            body(&random, "\(target):\(Self.seed):\(index)")
        }
    }

    private func fuzz(_ target: String, _ body: (inout SplitMix64Local, String) -> Void) { Self.each(target, body) }

    private static func mutate(_ bytes: [UInt8], _ random: inout SplitMix64Local) -> [UInt8] {
        var out = bytes
        for _ in 0...(random.next() % 4) where !out.isEmpty {
            // More often near the front, where the lengths and types are.
            let reach = random.next() % 2 == 0 ? min(out.count, 24) : out.count
            let at = Int(random.next() % UInt64(reach))
            switch random.next() % 5 {
            case 0: out[at] ^= UInt8(1 << (random.next() % 8))
            case 1: out[at] = UInt8(truncatingIfNeeded: random.next())
            case 2: out.remove(at: at)
            case 3: out.removeLast(out.count - at)
            default: out.insert(UInt8(truncatingIfNeeded: random.next()), at: at)
            }
        }
        return out
    }

    /// Packets of a short stream.
    private static func stream(_ random: inout SplitMix64Local, pictures: Int) -> VideoMaker {
        var maker = VideoMaker(firstSource: UInt32(truncatingIfNeeded: random.next()),
                               sequence: UInt16(truncatingIfNeeded: random.next()),
                               number: UInt16(truncatingIfNeeded: random.next()),
                               timeStamp: UInt32(truncatingIfNeeded: random.next()))
        maker.pieceBytes = 100
        for picture in 0..<pictures {
            let sizes = (0..<4).map { _ in (0..<(1 + random.next() % 3)).map { _ in 6 + Int(random.next() % 400) } }
            maker.picture(key: picture == 0 || random.next() % 6 == 0, sizes: sizes)
        }
        return maker
    }

    // MARK: Packets and reports

    func testPacketsNeverCrash() {
        fuzz("packet") { random, name in
            let maker = Self.stream(&random, pictures: 1)
            for made in maker.packets {
                let raw = Self.mutate(made.packet.bytes, &random)
                guard let packet = try? MediaPacket(opened: raw) else { continue }
                XCTAssertFalse(packet.content.isEmpty, name)
                XCTAssertLessThanOrEqual(packet.content.upperBound, raw.count, name)
            }
        }
    }

    func testReportsNeverCrash() {
        fuzz("report") { random, name in
            var reception = Reception()
            let maker = Self.stream(&random, pictures: 2)
            var time: UInt64 = 0
            for made in maker.packets where random.next() % 8 != 0 {
                time &+= random.next() % 20_000_000
                reception.count(made.packet, at: time)
            }
            var sender: [UInt8] = [0x80, 200, 0, 6]
            ARDNumbers.append(maker.sources[0], to: &sender)
            for _ in 0..<5 { ARDNumbers.append(UInt32(truncatingIfNeeded: random.next()), to: &sender) }
            for raw in [sender, Self.mutate(sender, &random), Self.mutate(sender + sender, &random)] {
                let reports = raw.withUnsafeBytes { ReportPackets.senderReports($0, limits: .standard) }
                for report in reports ?? [] { reception.count(report, at: time) }
            }
            // What we send back is always a list of packets that can be read.
            let blocks = reception.blocks(at: time)
            XCTAssertLessThanOrEqual(blocks.count, ARDLimits.standard.reportBlocks, name)
            let own = ReportPackets.datagram(from: 1, name: [0x61], blocks: blocks, asking: .pictureLost(source: 2))
            XCTAssertLessThanOrEqual(own.count, ARDLimits.standard.reportBytes, name)
            XCTAssertNotNil(own.withUnsafeBytes { ReportPackets.senderReports($0, limits: .standard) }, name)
        }
    }

    func testUnitsNeverCrash() {
        var limits = ARDLimits.standard
        limits.videoUnitBytes = 300
        fuzz("unit") { random, name in
            let maker = Self.stream(&random, pictures: 3)
            var reader = VideoUnitReader(limits: limits)
            for made in maker.packets {
                var content = Array(made.packet.bytes[made.packet.content])
                if random.next() % 3 == 0 { content = Self.mutate(content, &random) }
                if random.next() % 10 == 0 { continue }
                let units = content.withUnsafeBytes { try? reader.read($0) }
                XCTAssertLessThanOrEqual(reader.openBytes, limits.videoUnitBytes, name)
                for unit in units ?? [] {
                    XCTAssertGreaterThanOrEqual(unit.bytes.count, VideoUnit.headerBytes, name)
                    XCTAssertLessThan(unit.type, 48, name)
                }
            }
        }
    }

    // MARK: Pictures

    /// Streams of which every tenth packet or so is changed, lost, doubled
    /// or moved, with sources that are nobody's, at times that jump, under
    /// small limits. And afterwards a good group is shown as if nothing had
    /// been.
    func testPicturesNeverCrash() {
        fuzz("picture") { random, name in
            var limits = ARDLimits.standard
            let isSmall = random.next() % 2 == 0
            if isSmall {
                limits.unfinishedBytes = 1_000 + Int(random.next() % 8_000)
                limits.stripBytes = 200 + Int(random.next() % 1_000)
                limits.stripUnits = 1 + Int(random.next() % 4)
                limits.picturesUnfinished = 1 + Int(random.next() % 4)
                limits.packetsWaiting = 1 + Int(random.next() % 40)
                limits.packetBytesWaiting = 200 + Int(random.next() % 4_000)
                limits.mediaPacketWindow = 1 + Int(random.next() % 40)
            }
            var maker = Self.stream(&random, pictures: 12)
            var packets: [MediaPacket] = []
            for made in maker.packets {
                switch random.next() % 24 {
                case 0: break
                case 1:
                    let raw = Self.mutate(made.packet.bytes, &random)
                    if let packet = try? MediaPacket(opened: raw) { packets.append(packet) }
                case 2: packets += [made.packet, made.packet]
                case 3: packets.insert(made.packet, at: Int(random.next() % UInt64(packets.count + 1)))
                default: packets.append(made.packet)
                }
            }
            var times: [UInt64] = []
            var time: UInt64 = 1 << 40
            for _ in packets {
                switch random.next() % 100 {
                case 0: time &+= 300_000_000
                case 1: time -= min(time, random.next() % 300_000_000)
                default: time += random.next() % 2_000_000
                }
                times.append(time)
            }

            func play(_ assembler: inout PictureAssembler) -> [VideoEvent] {
                var events: [VideoEvent] = []
                for (packet, time) in zip(packets, times) {
                    events += assembler.receive(packet, at: time)
                    XCTAssertLessThanOrEqual(assembler.bytesHeld,
                                             limits.unfinishedBytes + limits.packetBytesWaiting, name)
                    if let due = assembler.deadline {
                        XCTAssertGreaterThan(due, time, "\(name): something is overdue")
                    }
                }
                return events
            }
            var assembler = PictureAssembler(limits: limits)
            var again = assembler
            let events = play(&assembler)
            XCTAssertEqual(events, play(&again), name)
            check(events, limits, name)

            // The line falls silent, and everything is let go of.
            time = times.max() ?? time
            _ = assembler.expire(at: time + 1_000_000_000)
            XCTAssertNil(assembler.deadline, name)

            // Then a good group, which nobody has heard before, but whose
            // identifiers may lie close to the old ones. Its first key
            // picture is enough, or under the small limits, which it shares
            // with what is left of the old streams, the second.
            let heard = Set(packets.map(\.header.source))
            var firstSource = maker.sources[0] &+ UInt32(random.next() % 12)
            while (0..<4).contains(where: { heard.contains(firstSource &+ $0) }) { firstSource &+= 1 }
            maker.restart(firstSource: firstSource, number: maker.number)
            let first = maker.packets.count
            let small = Array(repeating: [6], count: 4)
            for picture in 0..<(isSmall ? 6 : 3) { maker.picture(key: picture % 3 == 0, sizes: small) }
            var good: [VideoEvent] = []
            guard limits.stripUnits >= 4 else { return }
            for (index, made) in maker.packets[first...].enumerated() {
                good += assembler.receive(made.packet, at: time + 2_000_000_000 + UInt64(index) * 100_000)
            }
            good += assembler.expire(at: time + 4_000_000_000)
            let strips = good.compactMap { event in if case .strip(let strip) = event { strip } else { nil } }
            let sent = maker.strips.suffix(12)
            XCTAssertEqual(strips.suffix(12).map { $0.units.map(\.bytes) }, sent.map(\.units), name)
            XCTAssertFalse(assembler.needsKeyPicture, name)
        }
    }

    // MARK: Sound

    /// The sound of some seconds, of which packets are lost, doubled, moved,
    /// late or of another round or source, at times that jump, before a decoder
    /// that refuses some, and with an app that reads as it likes. Each packet is
    /// accounted for, nothing grows, and a good round is heard behind it all.
    func testTheRulesOfTheSoundNeverCrash() {
        fuzz("soundrules") { random, name in
            var limits = ARDLimits.standard
            if random.next() % 2 == 0 {
                limits.soundPacketsWaiting = 1 + Int(random.next() % 12)
                limits.soundPacketsRefused = 2 + Int(random.next() % 20)
                limits.soundPacketsMadeUp = Int(random.next() % 12)
                limits.soundPacketsConcealed = Int(random.next() % 4)
            }
            let refusals = 1 + random.next() % 12
            let conceals = random.next() % 4 != 0
            var events: [(number: Int, time: UInt64, late: UInt64, round: Int, source: UInt32, reads: Int)] = []
            var (number, time, round) = (Int(random.next() % 65_536), UInt64(0), 1)
            for _ in 0..<(40 + random.next() % 200) {
                switch random.next() % 60 {
                case 0: number += Int(random.next() % 40_000)
                case 1: number = max(number - Int(random.next() % 100), 0)
                case 2: round += 1
                case 3: time += random.next() % 600_000_000
                case 4...8: number += Int(random.next() % 5)
                default: number += 1
                }
                time += random.next() % 20_000_000
                events.append((random.next() % 12 == 0 ? max(number - Int(random.next() % 8), 0) : number, time,
                               random.next() % 20 == 0 ? random.next() % 400_000_000 : 0,
                               random.next() % 20 == 0 ? max(round - 1, 1) : round,
                               random.next() % 30 == 0 ? UInt32(random.next() % 4) : 7, Int(random.next() % 1_200)))
            }

            func play() -> SoundRun {
                var run = SoundRun(limits: limits)
                run.refuses = { UInt64($0) % refusals == 1 }
                run.conceals = conceals
                for event in events {
                    _ = run.buffer.read(event.reads)
                    let before = run.done.count
                    run.come(event.number, at: event.time, late: event.late, round: event.round, source: event.source)
                    // For each packet a fill of a whole hole at most, a
                    // beginning and itself.
                    XCTAssertLessThanOrEqual(run.done.count - before,
                                             (limits.soundPacketsWaiting + 1) * (2 * limits.soundPacketsMadeUp + 4) + 2, name)
                    XCTAssertLessThanOrEqual(run.rules.packetsKept, limits.soundPacketsWaiting, name)
                    XCTAssertTrue(limits.soundTarget.contains(run.rules.target), name)
                    XCTAssertLessThanOrEqual(run.buffer.waiting, SoundRun.Buffer.capacity, name)
                }
                return run
            }
            var run = play()
            XCTAssertEqual(run.done, play().done, name)
            guard !run.rules.isOver else { return XCTAssertEqual(run.done.last, .giveUp, name) }
            let counts = run.rules.counts
            XCTAssertEqual(counts.decoded + counts.refused + counts.leftOut + run.rules.packetsKept, events.count, name)

            run.refuses = { _ in false }
            run.done = []
            for index in 0..<50 { run.come(9_000 + index, at: time + UInt64(index) * SoundMaker.step, round: round + 1) }
            XCTAssertEqual(run.heard, [.startAnew] + (9_000..<9_050).map { .decode($0) }, name)
        }
    }

    /// The same with changed packets of real sound, Apple's decoder and the
    /// app's buffer, which is taken away and put back meanwhile. What is heard
    /// is never beyond full scale, and behind it a good round is the tone.
    func testSoundNeverCrashes() {
        Self.each("sound", share: 10) { random, name in
            let line = SoundLine()
            let buffers = [RemoteSoundBuffer(), RemoteSoundBuffer()]
            var (number, time) = (Int(random.next() % 65_536), UInt64(0))
            for _ in 0..<(20 + random.next() % 60) {
                number += random.next() % 10 == 0 ? Int(random.next() % 30) : 1
                time += random.next() % 20_000_000
                var content = SoundMaker.loop[number % 100]
                switch random.next() % 6 {
                case 0: content = Self.mutate(content, &random)
                case 1:
                    let count = Int(random.next() % UInt64(ARDLimits.standard.soundPacketBytes))
                    content = (0...count).map { _ in UInt8(truncatingIfNeeded: random.next()) }
                default: break
                }
                if random.next() % 20 == 0 {
                    line.outlet.buffer = random.next() % 2 == 0 ? nil : buffers[Int(random.next() % 2)]
                }
                if !content.isEmpty { line.come(content, number, at: time) }
                if let buffer = line.outlet.buffer { line.heard.read(buffer, Int(random.next() % 1_000)) }
            }
            XCTAssertTrue((line.heard.left + line.heard.right).allSatisfy { (-1...1).contains($0) }, name)
            XCTAssertEqual(line.failures, [], name)
            let buffer = RemoteSoundBuffer()
            line.outlet.buffer = buffer
            line.heard = Heard()
            for index in 0..<30 {
                line.come(SoundMaker.loop[index], index, at: time + UInt64(index) * SoundMaker.step, round: 2)
                line.heard.read(buffer, SoundMaker.frames)
            }
            XCTAssertEqual(Heard.loudness(line.heard.left.suffix(10 * SoundMaker.frames)), 0.3, accuracy: 0.01, name)
        }
    }

    /// What holds for any input: the parts of what is given out are within
    /// their limits, the first strip is a key strip, and every picture that
    /// gave out a strip has its end.
    private func check(_ events: [VideoEvent], _ limits: ARDLimits, _ name: String) {
        var open: [VideoStrip] = []
        var isFirst = true
        for event in events {
            switch event {
            case .strip(let strip):
                XCTAssertTrue(!isFirst || strip.isKey, name)
                isFirst = false
                XCTAssertTrue((0..<4).contains(strip.place), name)
                XCTAssertTrue((1...limits.stripUnits).contains(strip.units.count), name)
                XCTAssertLessThanOrEqual(strip.units.reduce(0) { $0 + $1.bytes.count }, limits.stripBytes, name)
                XCTAssertTrue(strip.units.contains(where: \.isPicture), name)
                XCTAssertLessThanOrEqual(strip.firstArrival, strip.lastArrival, name)
                if let last = open.last {
                    XCTAssertEqual(last.timeStamp, strip.timeStamp, name)
                    XCTAssertLessThan(last.place, strip.place, name)
                }
                open.append(strip)
            case .pictureEnd(let end):
                XCTAssertEqual(end.timeStamp, open.last?.timeStamp, name)
                XCTAssertTrue(!end.isWhole || open.count == 4 && open.allSatisfy { !$0.followsLoss }, name)
                XCTAssertLessThanOrEqual(end.firstArrival, end.lastArrival, name)
                open = []
            case .keyPictureNeeded: break
            }
        }
    }
}
