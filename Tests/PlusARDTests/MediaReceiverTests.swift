import CoreVideo
import Foundation
import RemoteCore
import Synchronization
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// The whole receiving side over real sockets on the loopback, with the real
/// clock and mostly with a real decoder: what `FakeMediaMac` sends as
/// protected packets has to come out as the same pixels.
///
/// The rules and their times are tested in `MediaRulesTests`, on a clock of
/// their own. Here a machine can be as slow as it likes: waits that would end
/// video are ten minutes long unless a test is about one of them, and nothing
/// is said about how fast anything was.
final class MediaReceiverTests: XCTestCase {
    private static let ms: UInt64 = 1_000_000
    private static let small = Film(CarriedStrips.small, picturesInGroup: 3)
    private static let smallSize = RemotePixelSize(width: 128, height: 128)
    private static let tallSize = RemotePixelSize(width: 128, height: 192)

    /// No silence and no slow machine ends video.
    private static var patient: ARDLimits {
        var limits = ARDLimits.standard
        for wait in [\.mediaAnswerWait, \.firstMediaPacketWait, \.mediaSilenceWait, \.pictureSilenceWait,
                     \.keyPictureWait, \.firstVideoPictureWait, \.noPictureWait, \.undecodedWait,
                     \.undecodedFirstWait]
            as [WritableKeyPath<ARDLimits, UInt64>] { limits[keyPath: wait] = 600_000_000_000 }
        return limits
    }

    /// Nor does a gap between two packets look like a loss.
    private static var veryPatient: ARDLimits {
        var limits = patient
        for wait in [\.silentLineWait, \.unfinishedWait, \.latePacketWait]
            as [WritableKeyPath<ARDLimits, UInt64>] { limits[keyPath: wait] = 600_000_000_000 }
        return limits
    }

    /// What the receiver told, with the pictures as sums over their strips.
    private final class Screen: Sendable {
        struct Shown: Sendable {
            var timeStamp: UInt32
            var sums: [UInt64]
            var width: Int
            var height: Int
            var isFirst: Bool
        }

        struct Record: Sendable {
            var firstPackets = 0
            var shown: [Shown] = []
            var stats: [RemoteVideoStats] = []
            var failures: [MediaReceiver.Failure] = []
            var soundFailures: [SoundTrack.Failure] = []
            var waits: [StripDecoder.Trouble] = []
            /// Behind `failed`, or behind the return of `end()`.
            var tooLate = 0
            var hasEnded = false
            var offQueue = 0
        }

        private let state = Mutex(Record())
        private let sums: Bool
        let key = DispatchSpecificKey<Bool>()

        init(sums: Bool = true) { self.sums = sums }

        var record: Record { state.withLock { $0 } }

        func tell(_ event: MediaReceiver.Event) {
            let isOnQueue = DispatchQueue.getSpecific(key: key) == true
            var shown: Shown?
            if case .picture(let picture, let isFirst) = event {
                shown = Shown(timeStamp: picture.timeStamp, sums: sums ? picture.strips.map { Pixels.sum($0.pixels) } : [],
                              width: picture.pixelWidth, height: picture.pixelHeight, isFirst: isFirst)
            }
            state.withLock { record in
                if !isOnQueue { record.offQueue += 1 }
                if record.hasEnded || !record.failures.isEmpty { record.tooLate += 1 }
                switch event {
                case .firstPacket: record.firstPackets += 1
                case .picture: record.shown.append(shown!)
                case .rateLowered: break
                case .waitsBehindLoss(let trouble): record.waits.append(trouble)
                case .stats(let stats): record.stats.append(stats)
                case .soundFailed(let failure): record.soundFailures.append(failure)
                case .failed(let failure): record.failures.append(failure)
                }
            }
        }

        func ended() { state.withLock { $0.hasEnded = true } }
    }

    /// A Mac and a receiver that know each other.
    private final class Session {
        let mac: FakeMediaMac
        let screen: Screen
        let receiver: MediaReceiver
        private var isOver = false

        init(film: Film = small, limits: ARDLimits = patient, road: Road = Road(), screen: Screen = Screen(),
             make: @escaping DecoderMaker = StripDecoderVideoTests.software, seed: UInt64 = 1,
             names: Bool = true, size: RemotePixelSize = smallSize, starts: Bool = true,
             outlet: SoundOutlet = SoundOutlet(), makeSound: @escaping SoundDecoderMaker = SoundConverter.make,
             tell: (@Sendable (MediaReceiver.Event) -> Void)? = nil, prepare: (inout MediaMac) -> Void = { _ in }) throws {
            var made = MediaMac(film: film, seed: seed, begin: FakeMediaMac.now() + 5 * ms)
            prepare(&made)
            let mac = FakeMediaMac(made, road: road)
            self.mac = mac
            self.screen = screen
            receiver = try MediaReceiver(
                path: LoopbackKind.ipv4.path, ports: PerChannel { $0 == .picture ? mac.picture.port : mac.sound.port },
                wantedPorts: PerChannel { _ in 0 }, limits: limits, make: make, outlet: outlet, makeSound: makeSound
            ) { event in
                screen.tell(event)
                tell?(event)
            }
            receiver.queue.setSpecific(key: screen.key, value: true)
            receiver.begin(MediaReceiver.Round(keys: made.keys.offered, size: size, names: names ? made.clientNames : nil))
            receiver.answered()
            if starts { mac.start(to: ports) }
        }

        var ports: PerChannel<UInt16> { PerChannel { receiver.localPort($0) } }

        /// A minute, which only a test that fails needs.
        func wait(seconds: Double = 60, until condition: (Session) -> Bool) -> Bool {
            MediaReceiverTests.wait(seconds: seconds) { condition(self) }
        }

        /// The time stamp of the last picture the Mac sent is on the screen,
        /// and it sends no other.
        var isUpToDate: Bool {
            guard let last = mac.mac.last else { return false }
            return screen.record.shown.last?.timeStamp == last.timeStamp
        }

        func end() {
            guard !isOver else { return }
            isOver = true
            receiver.end()
            screen.ended()
            mac.stop()
            receiver.queue.sync {}
        }

        deinit { if !isOver { end() } }
    }

    private static func wait(seconds: Double = 60, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return false }
            usleep(2_000)
        }
        return true
    }

    /// Everything shown has the pixels of what was sent under its time stamp, or in
    /// a place that a loss reached those of the picture before; nothing came twice
    /// or out of order, and the Mac has no complaint.
    private func check(_ session: Session, _ text: String = "", file: StaticString = #filePath, line: UInt = #line,
                       sums: (MediaMac.Sent) -> [UInt64] = { Array(CarriedStrips.smallSums[(4 * $0.picture)...].prefix(4)) }) {
        // The counts follow behind the event.
        session.receiver.queue.sync {}
        let record = session.screen.record
        let mac = session.mac.mac
        var last = -1
        var (before, patched) = ([UInt64](), 0)
        for shown in record.shown {
            guard let sent = mac.pictures.last(where: { $0.timeStamp == shown.timeStamp }) else {
                XCTFail("\(text) a picture that nobody sent", file: file, line: line)
                continue
            }
            let whole = sums(sent)
            let old = whole.indices.filter { shown.sums[$0] != whole[$0] }
            let left = old.filter { mac.leavesOut(sent.number, $0, inFilm: sent.picture, of: sent.round) }
            if !old.isEmpty {
                XCTAssertEqual(old.map { shown.sums[$0] }, before.isEmpty ? [] : old.map { before[$0] },
                               "\(text) picture \(sent.number), \(old)", file: file, line: line)
                XCTAssertLessThan(old.count, 4, "\(text) picture \(sent.number)", file: file, line: line)
            }
            if old != left { patched += 1 }
            before = shown.sums
            XCTAssertGreaterThan(sent.number, last, text, file: file, line: line)
            last = sent.number
        }
        XCTAssertEqual(session.receiver.counts.picturesPatched, patched, text, file: file, line: line)
        XCTAssertEqual(record.firstPackets, 1, text, file: file, line: line)
        XCTAssertEqual(record.failures, [], text, file: file, line: line)
        XCTAssertEqual(record.offQueue, 0, text, file: file, line: line)
        XCTAssertEqual(mac.problems, [], text, file: file, line: line)
        XCTAssertEqual(session.receiver.counts.pictures, record.shown.count, text, file: file, line: line)
    }

    // MARK: Pictures

    /// Bytes on a socket in, pixels out, and nothing that nobody needs goes
    /// back.
    func testWholePicturesOverTheLoopback() throws {
        try VideoMachine.needAnyDecoder()
        for names in [true, false] {
            let session = try Session(limits: Self.veryPatient, names: names)
                XCTAssertTrue(session.wait { $0.screen.record.shown.count == 3 })
            // Reports go out on both flows, the first with the first packet
            // or as soon as the names are known.
            XCTAssertTrue(session.wait { session in
                MediaChannel.allCases.allSatisfy { flow in session.mac.mac.heard.contains { $0.flow == flow } }
            })
            check(session)
            let mac = session.mac.mac
            XCTAssertEqual(mac.requests, 0)
            XCTAssertEqual(mac.strangers, 0)
            XCTAssertEqual(session.screen.record.shown.map(\.isFirst), [true, false, false])
            XCTAssertEqual(session.screen.record.shown.map(\.height), [128, 128, 128])
            let counts = session.receiver.counts
            XCTAssertEqual(counts.keyPicturesCame, 1)
            XCTAssertEqual(counts.lost, 0)
            XCTAssertEqual(counts.refused, 0)
            XCTAssertGreaterThan(counts.soundPackets, 0)
            XCTAssertGreaterThan(counts.bytes, 0)
            session.end()
        }
    }

    /// Each of these losses is followed by a request, and by a key picture
    /// whose pixels are right: a piece of a strip, a whole strip, the
    /// beginning of the first key picture, and the whole last picture before
    /// the screen stands still, which only the Mac's report shows. The Mac
    /// answers after 40 to 600 ms, or not at all the first time.
    func testThePictureComesBackAfterEachKindOfLoss() throws {
        try VideoMachine.needAnyDecoder()
        let losses: [(String, @Sendable (Int, Int, Int) -> Bool)] = [
            ("a piece", { picture, place, piece in picture == 1 && place == 2 && piece == 1 }),
            ("a strip", { picture, place, _ in picture == 1 && place == 0 }),
            ("the parameter sets", { picture, place, piece in picture == 0 && place == 0 && piece == 0 }),
            ("the last strip", { picture, place, _ in picture == 2 && place == 3 }),
            ("the last picture", { picture, _, _ in picture == 2 }),
        ]
        for (index, (text, isLost)) in losses.enumerated() {
            let road = Road { datagram, _ in
                guard case .strip(let picture, let place, let piece, _, _) = datagram.label else { return .arrives }
                return isLost(picture, place, piece) ? .lost : .arrives
            }
            let session = try Session(road: road, prepare: { mac in
                mac.pieceBytes = 100
                mac.answers = { $0 == 0 && index == 1 ? nil : [40, 300, 600][index % 3] * Self.ms }
            })
            // The answer is the film from its beginning. A machine that is
            // slow enough may see a loss where there is only a gap, and ask
            // once more.
            XCTAssertTrue(session.wait { $0.isUpToDate && $0.mac.mac.pictures.count >= 6 }, text)
            check(session, text)
            XCTAssertGreaterThanOrEqual(session.mac.mac.requests, index == 1 ? 2 : 1, text)
            XCTAssertGreaterThanOrEqual(session.receiver.counts.keyPicturesCame, index == 2 ? 1 : 2, text)
            session.end()
        }
    }

    /// Late packets, doubles, and a Mac that sends in bursts. The first
    /// picture comes in order (23.3, item 7).
    func testLatePacketsAndDoublesAreNoLoss() throws {
        try VideoMachine.needAnyDecoder()
        for seed in 1...4 as ClosedRange<UInt64> {
            let random = Mutex(SplitMix64Local(seed: seed))
            let road = Road { datagram, _ in
                if case .strip(0, _, _, _, _) = datagram.label { return .arrives }
                let dice = random.withLock { $0.next() }
                switch dice % 4 {
                case 0: return .late(dice >> 8 % (30 * Self.ms))
                case 1: return .twice(dice >> 8 % (100 * Self.ms))
                default: return .arrives
                }
            }
            let session = try Session(limits: Self.veryPatient, road: road, seed: seed, prepare: { $0.pieceBytes = 60 })
            XCTAssertTrue(session.wait { $0.screen.record.shown.count == 3 }, "\(seed)")
            check(session, "\(seed)")
            XCTAssertEqual(session.mac.mac.requests, 0, "\(seed)")
            session.end()
        }
    }

    /// Sixty pictures a second from this Mac's encoder, through the hardware,
    /// for some seconds, with losses in the middle of them: every picture
    /// that is shown has the pixels of the one that was sent, and the last
    /// one is shown.
    func testSixtyPicturesASecondWithLosses() throws {
        try VideoMachine.needHardware()
        let (pictures, group) = (240, 60)
        let encoded = try StripEncoder.encode(width: 256, height: 64, count: 4 * pictures, keyEvery: 4 * group,
                                              draw: Pixels.pattern)
        let film = Film(encoded, picturesInGroup: group)
        let sums = try SystemDecoding.decode(encoded, hardware: true).map(Pixels.sum)
        let random = Mutex(SplitMix64Local(seed: 7))
        let road = Road { datagram, _ in
            guard case .strip(let picture, _, _, _, _) = datagram.label, (20..<200).contains(picture) else { return .arrives }
            let dice = random.withLock { $0.next() } % 1_000
            return dice < 4 ? .lost : dice < 10 ? .late(5 * Self.ms) : dice < 14 ? .twice(20 * Self.ms) : .arrives
        }
        let session = try Session(film: film, road: road, make: VideoToolboxSession.hardware,
                                  size: RemotePixelSize(width: 256, height: 256), prepare: { mac in
            mac.pieceBytes = 700
            mac.goesOn = true
        })
        XCTAssertTrue(session.wait { $0.mac.mac.pictures.count > 240 })
        session.mac.change { $0.standsStill = { _ in true } }
        XCTAssertTrue(session.wait { $0.isUpToDate })
        check(session) { Array(sums[(4 * $0.picture)...].prefix(4)) }
        let record = session.screen.record
        XCTAssertGreaterThan(session.mac.mac.requests, 0)
        print("media-receiver: \(record.shown.count) of \(session.mac.mac.pictures.count) pictures shown, "
            + "\(session.mac.mac.requests) requests, \(session.receiver.counts)")
        session.end()
    }

    // MARK: What goes on behind a loss (26.3, item 14)

    /// A hole is a loss after the time of row 63, and nothing else is one. And however
    /// late the answer to a request is, nobody asks again.
    private static var holesOnly: ARDLimits {
        var limits = patient
        for wait in [\.silentLineWait, \.unfinishedWait, \.keyRequestRepeat] as [WritableKeyPath<ARDLimits, UInt64>] {
            limits[keyPath: wait] = 600_000_000_000
        }
        return limits
    }

    /// Real video whose strips are made from each other as a Mac's are, through the
    /// hardware and through the software: a strip of each place is lost, and then
    /// one while the Mac leaves others out. The strips that lack nothing go on, and
    /// each has the very pixels that it has without a loss; the others stand still;
    /// and one key picture is asked for, which makes everything good.
    func testTheOtherStripsGoOnBehindALoss() throws {
        try VideoMachine.needHardware()
        let picture = 20
        for leavesOut in [false, true] {
            let film = try WovenStrips.make(width: 128, height: 32, pictures: 180, group: 60, leavesOut: { picture, place in
                leavesOut && (16..<57).contains(picture % 60) && picture % 3 == 2 && place == 3
            }, draw: { Pixels.pattern($0, 5 * $1 + 7 * $2) })
            for isHardware in [true, false] {
                let sums = try WovenStrips.sums(film, width: 128, height: 32, hardware: isHardware)
                XCTAssertGreaterThan(Set(sums).count, 100)
                for place in 0..<(leavesOut ? 3 : 4) {
                    let text = "\(leavesOut ? "left out, " : "")\(isHardware ? "hardware" : "software"), \(place)"
                    let road = Road { datagram, _ in
                        guard case .strip(picture, place, _, _, _) = datagram.label else { return .arrives }
                        return .lost
                    }
                    let session = try Session(film: film, limits: Self.holesOnly, road: road,
                                              make: isHardware ? VideoToolboxSession.hardware : StripDecoderVideoTests.software,
                                              prepare: { $0.answers = { _ in 250 * Self.ms } })
                    // However slow the machine is: the next group comes when it is
                    // asked for and not before, and the screen stands still some
                    // pictures behind that, with one that is whole.
                    XCTAssertTrue(session.wait { session in
                        var isStill = false
                        session.mac.change { mac in
                            guard let key = mac.pictures.dropFirst().firstIndex(where: \.isKey), mac.pictures.count > key + 10,
                                  let last = mac.last, film.weave!.strips[4 * last.picture + 3] != nil else { return }
                            mac.standsStill = { _ in true }
                            isStill = true
                        }
                        return isStill
                    }, text)
                    XCTAssertTrue(session.wait { $0.isUpToDate }, text)
                    check(session, text) { Array(sums[(4 * $0.picture)...].prefix(4)) }

                    let mac = session.mac.mac
                    XCTAssertEqual(mac.requests, 1, text)
                    XCTAssertEqual(session.receiver.counts.keyPicturesCame, 2, text)
                    let key = try XCTUnwrap(mac.pictures.dropFirst().first(where: \.isKey)?.number)
                    XCTAssertGreaterThan(key, picture + 5, text)
                    let whole = film.weave!.whole(without: [4 * picture + place])
                    let record = session.screen.record
                    var before = [UInt64](repeating: 0, count: 4)
                    var patched = 0
                    for sent in mac.pictures {
                        let strips = (0..<4).map { 4 * sent.picture + $0 }
                        let isNew = strips.map { sent.number < key ? whole.contains($0) : film.weave!.strips[$0] != nil }
                        let shown = record.shown.first { $0.timeStamp == sent.timeStamp }
                        guard isNew.contains(true) else {
                            XCTAssertNil(shown, "\(text), \(sent.number)")
                            continue
                        }
                        before = (0..<4).map { isNew[$0] ? sums[strips[$0]] : before[$0] }
                        XCTAssertEqual(shown?.sums, before, "\(text), \(sent.number)")
                        if sent.number < key, zip(isNew, strips).contains(where: { !$0 && film.weave!.strips[$1] != nil }) { patched += 1 }
                    }
                    XCTAssertGreaterThan(patched, 0, text)
                    XCTAssertEqual(session.receiver.counts.picturesPatched, patched, text)
                    XCTAssertEqual(record.waits, [], text)
                    session.end()
                }
            }
        }
    }

    /// A decoder that refuses such a strip gets none behind a loss any more, and
    /// that is told once.
    func testADecoderThatDoesNotGoOnBehindALoss() throws {
        let film = Film.woven(pictures: 60, groups: 8, bytes: 60, keyBytes: 200, room: 4, sets: CarriedStrips.small.sets)
        let decoder = ScriptedDecoder()
        decoder.answer { given in given.wovenMark == 4 * 24 ? .failed(-12_909) : ScriptedDecoder.pixels(given) }
        let road = Road { datagram, _ in
            guard case .strip(let picture, 1, _, _, _) = datagram.label, picture == 20 || picture == 90 else { return .arrives }
            return .lost
        }
        let session = try Session(film: film, limits: Self.holesOnly, road: road, screen: Screen(sums: false), make: decoder.maker,
                                  prepare: { mac in
            mac.goesOn = true
            mac.answers = { _ in 250 * Self.ms }
        })
        XCTAssertTrue(session.wait { $0.mac.mac.pictures.count > 130 })
        session.mac.change { $0.standsStill = { _ in true } }
        XCTAssertTrue(session.wait { $0.isUpToDate })
        session.receiver.queue.sync {}
        let record = session.screen.record
        XCTAssertEqual(record.waits, [.decoder(-12_909)])
        XCTAssertEqual(record.failures, [])
        XCTAssertEqual(session.mac.mac.requests, 2)
        XCTAssertEqual(session.receiver.counts.picturesPatched, 4)
        let shown = Set(record.shown.map(\.timeStamp))
        let missing = session.mac.mac.pictures.filter { !shown.contains($0.timeStamp) }.map(\.number)
        XCTAssertTrue(missing.contains(24) && missing.contains(90), "\(missing)")
        XCTAssertFalse(missing.contains { $0 < 24 }, "\(missing)")
        session.end()
    }

    // MARK: Pauses

    /// The line pauses for up to a second, inside a picture, between two and in
    /// the first one, and then brings everything at once (33.17). Nothing is
    /// lost, so nothing is asked for, and every picture is shown.
    func testPausesOfTheLine() throws {
        let script = ScriptedDecoder()
        script.answer { ScriptedDecoder.pixels($0) }
        var road = Road()
        road.pause = { datagram, _ in
            switch datagram.label {
            case .strip(0, 0, 3, _, _): 300 * Self.ms
            case .strip(30, 1, 0, _, _): 250 * Self.ms
            case .strip(60, 3, 0, _, _): 500 * Self.ms
            case .strip(100, 3, 1, _, _): 400 * Self.ms
            case .strip(140, 0, 1, _, _): 1_000 * Self.ms
            default: nil
            }
        }
        let session = try Session(film: .made(bytes: 60, sets: CarriedStrips.small.sets), road: road,
                                  screen: Screen(sums: false), make: script.maker, prepare: { $0.pieceBytes = 32 })
        XCTAssertTrue(session.wait { $0.screen.record.shown.count > 230 || $0.mac.mac.requests > 0 })
        session.mac.change { $0.standsStill = { _ in true } }
        XCTAssertTrue(session.wait { $0.isUpToDate })
        check(session) { _ in [] }
        XCTAssertEqual(session.mac.mac.requests, 0)
        let counts = session.receiver.counts
        XCTAssertEqual(counts.keyPicturesAsked, 0)
        XCTAssertEqual(counts.lost, 0)
        let shown = session.screen.record.shown.map(\.timeStamp)
        XCTAssertEqual(shown, session.mac.mac.pictures.prefix(shown.count).map(\.timeStamp), "every one of them")
        // The overlay sees them, and that nothing else was wrong.
        let stats = session.screen.record.stats
        XCTAssertGreaterThan(stats.count, 2)
        XCTAssertGreaterThan(stats.map(\.longestSilenceMilliseconds).max() ?? 0, 480)
        XCTAssertEqual(stats.last?.keyPicturesRequested, [:])
        XCTAssertEqual(stats.last?.keyPicturesReceived, 1)
        session.end()
    }

    /// The Mac shows another display: new keys, new sources, another size.
    /// The old pictures end, the new ones begin, and no key picture is asked
    /// for.
    func testANewSize() throws {
        try VideoMachine.needAnyDecoder()
        var limits = Self.veryPatient
        // This one comes sooner after the first than any Mac's.
        limits.decoderSessionSpacing = 0
        let session = try Session(limits: limits)
        XCTAssertTrue(session.wait { $0.screen.record.shown.count == 3 })
        check(session)
        session.receiver.expectNewDisplay()
        session.mac.change { mac in
            mac.isSilent = { _ in true }
            mac.restart(film: Film(CarriedStrips.tall, picturesInGroup: 3), seed: 9, at: FakeMediaMac.now())
        }
        session.receiver.begin(MediaReceiver.Round(keys: session.mac.mac.keys.offered, size: Self.tallSize, names: nil))
        session.receiver.answered()
        // The Mac's new video begins behind that.
        session.receiver.queue.sync {}
        session.mac.change { $0.isSilent = { _ in false } }
        XCTAssertTrue(session.wait { $0.screen.record.shown.count == 6 })
        check(session) { sent in
            Array((sent.round == 0 ? CarriedStrips.smallSums : CarriedStrips.tallSums)[(4 * sent.picture)...].prefix(4))
        }
        XCTAssertEqual(session.screen.record.shown.map(\.isFirst), [true, false, false, true, false, false])
        XCTAssertEqual(session.screen.record.shown.map(\.height), [128, 128, 128, 192, 192, 192])
        XCTAssertEqual(session.mac.mac.requests, 0)
        session.end()
    }

    // MARK: A queue that stands still

    /// A Mac says as much as it likes on the main connection. While the queue is
    /// busy that is one word, and not a queue of them.
    func testManyWordsAreOne() throws {
        let decoder = ScriptedDecoder()
        let session = try Session(film: Self.blank, limits: Self.veryPatient, make: decoder.maker)
        for _ in 0..<3 {
            let goOn = Self.hold(session.receiver)
            XCTAssertEqual((0..<100_000).filter { _ in session.receiver.macSpoke() }.count, 1)
            goOn()
            session.receiver.queue.sync {}
        }
        session.end()
    }

    /// Holds the receiver's queue until the returned call.
    static func hold(_ receiver: MediaReceiver) -> () -> Void {
        let (isIn, goOn) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        receiver.queue.async {
            isIn.signal()
            goOn.wait()
        }
        isIn.wait()
        return { goOn.signal() }
    }

    /// A packet is late, but not too late, and the queue stands still for longer
    /// than it would have been waited for. When the queue goes on, the first
    /// thing on it goes by the clock, and the packet is still in the socket: it
    /// is no loss, whether it is read in one go or behind others.
    func testWhatWaitsInTheSocketIsNotLost() throws {
        for readings in [256, 2] {
            var limits = Self.veryPatient
            limits.latePacketWait = 1_000 * Self.ms
            limits.flowReadings = readings
            // Until this machine is quick enough for a second.
            for attempt in 1... {
                let decoder = ScriptedDecoder()
                decoder.answer { ScriptedDecoder.pixels($0) }
                let session = try Session(film: Self.blank, limits: limits, screen: Screen(sums: false), make: decoder.maker,
                                          starts: false)
                defer { session.end() }
                var pictures: [[MediaMac.Datagram]] = []
                session.mac.change { mac in
                    mac.sendsReports = false
                    while pictures.count < 8 {
                        let sent = mac.send(until: mac.next).map(\.datagram)
                        if sent.contains(where: { $0.flow == .picture }) { pictures.append(sent) }
                    }
                }
                func send(_ datagrams: [MediaMac.Datagram]) {
                    for datagram in datagrams {
                        (datagram.flow == .picture ? session.mac.picture : session.mac.sound)
                            .send(datagram.bytes, to: session.ports[datagram.flow])
                    }
                }
                send(pictures[0])
                XCTAssertTrue(session.wait { $0.screen.record.shown.count == 1 })
                // The first packet of the second picture is late, and the third
                // picture shows that it is missing.
                let packets = session.receiver.counts.packets
                let start = FakeMediaMac.now()
                let early = Array(pictures[1].dropFirst()) + pictures[2]
                send(early)
                XCTAssertTrue(session.wait { $0.receiver.counts.packets == packets + early.count })
                let goOn = Self.hold(session.receiver)
                // Whatever this does, it lets time pass.
                session.receiver.keepDisplay()
                for picture in pictures[3...] { send(picture) }
                send([pictures[1][0]])
                let end = FakeMediaMac.now()
                guard end - start < limits.latePacketWait else {
                    goOn()
                    if attempt < 50 { continue }
                    return XCTFail("a second for some packets on the loopback, 50 times")
                }
                XCTAssertTrue(Self.wait { FakeMediaMac.now() > end + limits.latePacketWait })
                goOn()
                XCTAssertTrue(session.wait { $0.receiver.counts.keyPicturesAsked > 0 || $0.screen.record.shown.count == 8 })
                session.receiver.queue.sync {}
                XCTAssertEqual(session.receiver.counts.keyPicturesAsked, 0, "\(readings) at a time")
                XCTAssertEqual(session.screen.record.shown.count, 8, "\(readings) at a time")
                break
            }
        }
    }

    /// Whichever socket the sign of life is in: the clock is looked at only
    /// behind the reading of both. The first thing on a queue that stood still
    /// for longer than video may be silent is neither a packet nor a report.
    func testASignOfLifeInEitherSocket() throws {
        for channel in MediaChannel.allCases {
            var limits = Self.veryPatient
            limits.mediaSilenceWait = 2_000 * Self.ms
            // Here a pause counts in full.
            limits.unattendedGap = 600_000_000_000
            // Until this machine is quick enough for two seconds.
            for attempt in 1... {
                let decoder = ScriptedDecoder()
                decoder.answer { ScriptedDecoder.pixels($0) }
                let session = try Session(film: Self.blank, limits: limits, screen: Screen(sums: false), make: decoder.maker,
                                          starts: false)
                defer { session.end() }
                var datagrams: [MediaMac.Datagram] = []
                session.mac.change { mac in
                    while Set(datagrams.map(\.flow)).count < 2 || datagrams.count < 12 {
                        datagrams += mac.send(until: mac.next).map(\.datagram)
                    }
                }
                func send(_ datagram: MediaMac.Datagram) {
                    (datagram.flow == .picture ? session.mac.picture : session.mac.sound)
                        .send(datagram.bytes, to: session.ports[datagram.flow])
                }
                let last = try XCTUnwrap(datagrams.lastIndex { $0.flow == channel })
                let sign = datagrams.remove(at: last)
                let start = FakeMediaMac.now()
                datagrams.forEach(send)
                XCTAssertTrue(session.wait {
                    $0.receiver.counts.packets == datagrams.count || !$0.screen.record.failures.isEmpty
                })
                let goOn = Self.hold(session.receiver)
                let isQuick = FakeMediaMac.now() - start < limits.mediaSilenceWait
                    && session.screen.record.failures.isEmpty
                // The first thing on the queue.
                session.receiver.keepDisplay()
                send(sign)
                let end = FakeMediaMac.now() + limits.mediaSilenceWait + 100 * Self.ms
                XCTAssertTrue(Self.wait { FakeMediaMac.now() > end })
                let screen = session.screen
                let failures = Mutex<[MediaReceiver.Failure]?>(nil)
                session.receiver.queue.async { failures.withLock { $0 = screen.record.failures } }
                goOn()
                XCTAssertTrue(Self.wait { failures.withLock { $0 != nil } })
                guard isQuick else {
                    if attempt < 50 { continue }
                    return XCTFail("two seconds for some packets on the loopback, 50 times")
                }
                XCTAssertEqual(failures.withLock { $0 }, [], "\(channel)")
                break
            }
        }
    }

    /// An app that goes on behind a pause: what waited is read within
    /// milliseconds, and its times are those of the pause. A key picture was
    /// needed before it, and none is among what waited. No wait is over because
    /// of that (29.4).
    func testVideoGoesOnBehindAPause() throws {
        var limits = Self.patient
        // The pause is more than twice as long as each of these.
        for wait in [\.mediaSilenceWait, \.pictureSilenceWait, \.keyPictureWait, \.undecodedWait]
            as [WritableKeyPath<ARDLimits, UInt64>] { limits[keyPath: wait] = 1_500 * Self.ms }
        limits.unattendedGap = 100 * Self.ms
        // The first to read is a socket's own turn, or something else that was
        // waiting on the queue.
        for isSocketFirst in [true, false] {
            // Until this machine is quick enough for half a second.
            for attempt in 1... {
                let decoder = ScriptedDecoder()
                decoder.answer { ScriptedDecoder.pixels($0) }
                // Ten pictures a second, so that one reading has all of them.
                let session = try Session(film: Self.blank, limits: limits, screen: Screen(sums: false), make: decoder.maker,
                                          starts: false, prepare: { mac in
                    mac.answers = { _ in nil }
                    mac.standsStill = { $0 / (MediaMac.second / 60) % 6 > 0 }
                })
                defer { session.end() }
                /// What is due by now, without the first packet behind
                /// `isLosing`.
                var (isLosing, isLost, count) = (false, false, 0)
                func send() {
                    var due: [MediaMac.Datagram] = []
                    session.mac.change { due = $0.send(until: FakeMediaMac.now()).map(\.datagram) }
                    for datagram in due {
                        if isLosing, !isLost, case .strip(_, _, _, _, false) = datagram.label {
                            isLost = true
                        } else {
                            count += 1
                            (datagram.flow == .picture ? session.mac.picture : session.mac.sound)
                                .send(datagram.bytes, to: session.ports[datagram.flow])
                        }
                    }
                }
                func isSeen(_ condition: () -> Bool) -> Bool {
                    Self.wait {
                        send()
                        return condition()
                    }
                }
                XCTAssertTrue(isSeen { session.screen.record.shown.count > 3 })
                isLosing = true
                XCTAssertTrue(isSeen { isLost })
                let start = FakeMediaMac.now()
                XCTAssertTrue(isSeen { session.receiver.counts.keyPicturesAsked > 0 })
                let goOn = Self.hold(session.receiver)
                let begin = FakeMediaMac.now()
                guard begin - start < 500 * Self.ms, session.screen.record.failures.isEmpty else {
                    goOn()
                    if attempt < 50 { continue }
                    return XCTFail("half a second for some packets on the loopback, 50 times")
                }
                XCTAssertTrue(isSeen { FakeMediaMac.now() > begin + 4_000 * Self.ms })
                let (screen, receiver, sent) = (session.screen, session.receiver, count)
                let failures = Mutex<[MediaReceiver.Failure]?>(nil)
                /// What was told by the time that all is read.
                @Sendable func look() {
                    let told = screen.record.failures
                    guard told.isEmpty, receiver.counts.packets < sent else { return failures.withLock { $0 = told } }
                    receiver.queue.async(execute: look)
                }
                if !isSocketFirst { receiver.keepDisplay() }
                let wake = FakeMediaMac.now()
                goOn()
                receiver.queue.async(execute: look)
                XCTAssertTrue(Self.wait { failures.withLock { $0 != nil } })
                // Behind the pause the time counts as ever.
                if FakeMediaMac.now() - wake > 500 * Self.ms, attempt < 50 { continue }
                XCTAssertEqual(failures.withLock { $0 }, [], "\(isSocketFirst)")
                break
            }
        }
    }

    // MARK: Who sends

    /// Somebody else sends to our ports, and the Mac's own sockets send what
    /// is no packet: nothing of it is believed, and nothing stops.
    func testGarbageAndAWrongSender() throws {
        try VideoMachine.needAnyDecoder()
        let session = try Session(limits: Self.veryPatient, starts: false)
        let stranger = try XCTUnwrap(LoopbackSocket())
        var random = SplitMix64Local(seed: 3)
        for index in 0..<200 {
            var bytes = (0..<Int(random.next() % 200)).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            if index % 3 == 0, bytes.count > 2 { bytes.replaceSubrange(0..<2, with: [0x80, 100]) }
            for flow in MediaChannel.allCases {
                stranger.send(bytes, to: session.ports[flow])
                (flow == .picture ? session.mac.picture : session.mac.sound).send(bytes, to: session.ports[flow])
            }
        }
        XCTAssertTrue(session.wait { $0.receiver.counts.refused > 100 })
        XCTAssertEqual(session.screen.record.firstPackets, 0)
        XCTAssertEqual(session.receiver.counts.packets, 0)
        session.mac.start(to: session.ports)
        XCTAssertTrue(session.wait { $0.screen.record.shown.count == 3 })
        check(session)
        XCTAssertEqual(session.mac.mac.requests, 0)
        session.end()
    }

    /// Nothing comes at all, and that is told once.
    func testAMacThatSendsNothing() throws {
        var limits = Self.patient
        limits.firstMediaPacketWait = 100 * Self.ms
        let session = try Session(limits: limits, prepare: { $0.isSilent = { _ in true } })
        XCTAssertTrue(session.wait { !$0.screen.record.failures.isEmpty })
        XCTAssertEqual(session.screen.record.failures, [.nothingCame])
        // It has ended itself.
        XCTAssertTrue(session.wait { LoopbackSocket.descriptors(port: $0.ports.picture).isEmpty })
        session.end()
        XCTAssertEqual(session.screen.record.tooLate, 0)
    }

    /// Our port is taken: the flow gets another one and says so.
    func testAPortThatIsTaken() throws {
        let taken = try XCTUnwrap(LoopbackSocket())
        let mac = try XCTUnwrap(LoopbackSocket())
        let receiver = try MediaReceiver(
            path: LoopbackKind.ipv4.path, ports: PerChannel { _ in mac.port },
            wantedPorts: PerChannel { $0 == .picture ? 0 : taken.port }
        ) { _ in }
        XCTAssertFalse(receiver.hasWantedPorts)
        XCTAssertNotEqual(receiver.localPort(.sound), taken.port)
        XCTAssertNotEqual(receiver.localPort(.sound), 0)
        receiver.end()

        // And ports that are free, unless another program is quicker.
        XCTAssertTrue(try (0..<20).contains { _ in
            var free: [UInt16] = []
            do {
                let sockets = [try XCTUnwrap(LoopbackSocket()), try XCTUnwrap(LoopbackSocket())]
                free = sockets.map(\.port)
            }
            let receiver = try MediaReceiver(
                path: LoopbackKind.ipv4.path, ports: PerChannel { _ in mac.port },
                wantedPorts: PerChannel { free[$0.rawValue] }
            ) { _ in }
            defer { receiver.end() }
            return receiver.hasWantedPorts && receiver.localPort(.picture) == free[0]
                && receiver.localPort(.sound) == free[1]
        })
    }

    /// A flow that cannot be opened is an error for the caller and nothing
    /// else: nobody is told anything, and no socket stays open.
    func testAReceiverThatCannotBeOpened() throws {
        let mac = try XCTUnwrap(LoopbackSocket())
        // An address for documentation, which this device does not have: as
        // when its own has gone since the connection was made.
        let gone = RemoteStreamPath(address: LoopbackKind.ipv4.address,
                                    ownAddress: try XCTUnwrap(RemoteAddress(bytes: [192, 0, 2, 1])))
        for _ in 0..<20 {
            XCTAssertThrowsError(try MediaReceiver(path: gone, ports: PerChannel { _ in mac.port },
                                                   wantedPorts: PerChannel { _ in 0 }) { _ in XCTFail("told") }) {
                XCTAssertEqual($0 as? MediaFlowFailure, MediaFlowFailure(step: .bind, code: EADDRNOTAVAIL))
            }
        }
        // The picture's flow is open when that of the sound fails, because
        // nobody has the port 0.
        for _ in 0..<20 {
            let free = try XCTUnwrap(LoopbackSocket()).port
            XCTAssertThrowsError(try MediaReceiver(path: LoopbackKind.ipv4.path,
                                                   ports: PerChannel { $0 == .picture ? mac.port : 0 },
                                                   wantedPorts: PerChannel { $0 == .picture ? free : 0 }) { _ in XCTFail("told") }) {
                XCTAssertEqual($0 as? MediaFlowFailure, MediaFlowFailure(step: .connect, code: EADDRNOTAVAIL))
            }
            XCTAssertTrue(Self.wait { LoopbackSocket.descriptors(port: free).isEmpty })
        }
        // The end of that flow is no news. Many at a time, because it comes on
        // another thread while the receiver is let go on this one.
        let told = Mutex(0)
        let port = mac.port
        DispatchQueue.concurrentPerform(iterations: 2_000) { _ in
            _ = try? MediaReceiver(path: LoopbackKind.ipv4.path, ports: PerChannel { $0 == .picture ? port : 0 },
                                   wantedPorts: PerChannel { _ in 0 }) { _ in told.withLock { $0 += 1 } }
        }
        XCTAssertEqual(told.withLock { $0 }, 0)
    }

    /// What iOS does to a socket in the background (row 91).
    func testAFlowThatIsTakenAway() throws {
        for flow in MediaChannel.allCases {
            let session = try Session()
            let descriptor = try XCTUnwrap(LoopbackSocket.descriptors(port: session.ports[flow]).first)
            XCTAssertEqual(shutdown(descriptor, SHUT_RDWR), 0)
            XCTAssertTrue(session.wait { !$0.screen.record.failures.isEmpty })
            guard case .flowEnded(flow, .socketTaken)? = session.screen.record.failures.first else {
                return XCTFail("\(session.screen.record.failures)")
            }
            let ports = session.ports
            session.end()
            XCTAssertEqual(session.screen.record.failures.count, 1)
            XCTAssertEqual(session.screen.record.tooLate, 0)
            for flow in MediaChannel.allCases {
                XCTAssertTrue(Self.wait { LoopbackSocket.descriptors(port: ports[flow]).isEmpty })
            }
        }
    }

    // MARK: The decoder

    /// Pictures without video for a scripted decoder, and many of them.
    private static let blank = Film.made(pictures: 600, groups: 8, bytes: 60, keyBytes: 200, sets: CarriedStrips.small.sets)

    /// A decoder that keeps the thread it is called on: packets are read,
    /// checked and reported all the same. When it is back, so is the
    /// picture.
    func testASlowDecoderHoldsNothingUp() throws {
        let decoder = ScriptedDecoder()
        let (isIn, goOn) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        let isHeld = Mutex(true)
        decoder.answer { given in
            if isHeld.withLock({ $0 }) {
                isIn.signal()
                goOn.wait()
            }
            return ScriptedDecoder.pixels(given)
        }
        let session = try Session(film: Self.blank, screen: Screen(sums: false), make: decoder.maker)
        XCTAssertEqual(isIn.wait(timeout: .now() + 60), .success)
        let before = session.receiver.counts
        // More than the decoder's own queue takes, so some has to be left
        // out, and a key picture is asked for.
        XCTAssertTrue(session.wait { session in
            session.receiver.counts.packets > before.packets + 600 && session.receiver.counts.reports >= 2
                && session.mac.mac.heard.count >= 4
        })
        XCTAssertEqual(session.screen.record.shown.count, 0)
        isHeld.withLock { $0 = false }
        goOn.signal()
        XCTAssertTrue(session.wait { $0.screen.record.shown.count > 30 })
        session.mac.change { $0.standsStill = { _ in true } }
        XCTAssertTrue(session.wait { $0.isUpToDate })
        check(session) { _ in [] }
        XCTAssertGreaterThan(session.mac.mac.requests, 0)
        session.end()
    }

    /// One that never answers is the end of video, and it is told once.
    func testADecoderThatIsGone() throws {
        let decoder = ScriptedDecoder()
        var limits = Self.patient
        limits.firstVideoPictureWait = 1_000 * Self.ms
        let session = try Session(film: Self.blank, limits: limits, make: decoder.maker)
        XCTAssertTrue(session.wait { !$0.screen.record.failures.isEmpty })
        // The decoder's own watch over its strips, or the receiver's over
        // the pictures: whichever is first.
        let failures = session.screen.record.failures
        XCTAssertTrue(failures == [.noPicture] || failures == [.unreadable], "\(failures)")
        // What it answers now interests nobody.
        decoder.finishAll()
        session.end()
        XCTAssertEqual(session.screen.record.failures, failures)
        XCTAssertEqual(session.screen.record.tooLate, 0)
        XCTAssertEqual(session.screen.record.shown.count, 0)
        XCTAssertTrue(Self.wait { decoder.ended == Array(0..<decoder.opened.count) })
    }

    func testADeviceWithoutADecoder() throws {
        let decoder = ScriptedDecoder()
        decoder.refuse(-12_906, -12_906, -12_906)
        let session = try Session(film: Self.blank, make: decoder.maker)
        XCTAssertTrue(session.wait { !$0.screen.record.failures.isEmpty })
        guard case .cannotDecode(-12_906)? = session.screen.record.failures.first else {
            return XCTFail("\(session.screen.record.failures)")
        }
        session.end()
    }

    // MARK: The end

    /// The flows are closed to what comes from the moment `end` is called,
    /// although the receiver's queue is busy, and packets wait there already.
    func testTheEndClosesTheFlowsAtOnce() throws {
        let decoder = ScriptedDecoder()
        decoder.answer { ScriptedDecoder.pixels($0) }
        let session = try Session(film: Self.blank, limits: Self.veryPatient, screen: Screen(sums: false), make: decoder.maker)
        XCTAssertTrue(session.wait { $0.screen.record.shown.count >= 3 })
        session.mac.stop()
        let ports = session.ports
        let goOn = Self.hold(session.receiver)
        let before = MediaChannel.allCases.map { session.receiver.flowCounts($0).packets }
        // On the loopback a packet is in the other socket when `send` returns.
        session.mac.picture.send([1], to: ports.picture)
        session.mac.sound.send([1], to: ports.sound)
        // In front of the end on the queue, and it reads what waits (21.5).
        session.receiver.keepDisplay()
        session.receiver.end()
        goOn()
        session.receiver.queue.sync {}
        XCTAssertEqual(MediaChannel.allCases.map { session.receiver.flowCounts($0).packets }, before)
        for flow in MediaChannel.allCases {
            XCTAssertTrue(Self.wait { LoopbackSocket.descriptors(port: ports[flow]).isEmpty }, "\(flow)")
        }
        session.end()
    }

    /// 27, item 5: a further round waits for the first picture of the one in
    /// front of it. With the end its keys are wiped like all others.
    func testTheEndWipesTheKeysOfARoundThatWaits() throws {
        let decoder = ScriptedDecoder()
        let session = try Session(film: Self.blank, limits: Self.veryPatient, make: decoder.maker)
        XCTAssertTrue(session.wait { _ in decoder.inside > 0 })
        let keys = MediaMac.Keys(seed: 5).offered
        func bytes() -> [UInt8] { [keys.soundUp, keys.soundDown, keys.pictureUp, keys.pictureDown].flatMap(\.bytes) }
        session.receiver.begin(MediaReceiver.Round(keys: keys, size: Self.tallSize, names: nil))
        session.receiver.queue.sync {}
        XCTAssertTrue(bytes().contains { $0 != 0 }, "it does not wait")
        session.receiver.end()
        session.receiver.queue.sync {}
        XCTAssertTrue(bytes().allSatisfy { $0 == 0 })
        session.end()
    }

    /// At whatever moment: nothing is told any more, and both ports are free
    /// again.
    func testTheEndAtEveryMoment() throws {
        var random = SplitMix64Local(seed: 11)
        var shown = 0
        for index in 0..<60 {
            let decoder = ScriptedDecoder()
            // Some never answer.
            if index % 3 > 0 { decoder.answer { ScriptedDecoder.pixels($0) } }
            let session = try Session(film: Self.blank, screen: Screen(sums: false), make: decoder.maker,
                                      seed: random.next(), starts: index % 10 > 0)
            let ports = session.ports
            let wait = UInt32(random.next() % 50_000)
            if index % 10 > 0 { usleep(wait) }
            if index % 4 == 0 { session.receiver.expectNewDisplay() }
            // From two threads at a time, and more than once.
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { [receiver = session.receiver] in
                receiver.end()
                done.signal()
            }
            session.receiver.end()
            session.screen.ended()
            done.wait()
            // An offer that comes too late has its keys wiped and nothing
            // else.
            let keys = MediaMac.Keys(seed: 5).offered
            session.receiver.begin(MediaReceiver.Round(keys: keys, size: Self.smallSize, names: nil))
            session.receiver.answered()
            session.receiver.queue.sync {}
            let record = session.screen.record
            // One that was being told when `end` was called may still be
            // under way, and no other.
            XCTAssertLessThanOrEqual(record.tooLate, 1)
            XCTAssertEqual(record.failures, [])
            shown += record.shown.count
            for flow in MediaChannel.allCases {
                XCTAssertTrue(Self.wait { LoopbackSocket.descriptors(port: ports[flow]).isEmpty }, "\(index)")
            }
            session.mac.stop()
            decoder.finishAll()
            session.receiver.queue.sync {}
            XCTAssertEqual(session.screen.record.shown.count, record.shown.count)
        }
        print("media-receiver: ended 60 times, \(shown) pictures before")
    }

    private final class Holder: Sendable {
        let receiver = Mutex<MediaReceiver?>(nil)
    }

    /// From inside an event, which is on the receiver's own queue: that
    /// event was the last one.
    func testTheEndFromInsideAnEvent() throws {
        for wanted in 0..<3 {
            let decoder = ScriptedDecoder()
            decoder.answer { ScriptedDecoder.pixels($0) }
            let holder = Holder()
            let screen = Screen(sums: false)
            let endsHere: @Sendable (MediaReceiver.Event) -> Void = { event in
                let isIt: Bool
                switch event {
                case .firstPacket: isIt = wanted == 0
                case .picture: isIt = screen.record.shown.count == wanted
                case .rateLowered, .waitsBehindLoss, .stats, .soundFailed, .failed: isIt = false
                }
                guard isIt else { return }
                holder.receiver.withLock { $0 }?.end()
                screen.ended()
            }
            let session = try Session(film: Self.blank, screen: screen, make: decoder.maker, starts: false,
                                      tell: endsHere)
            holder.receiver.withLock { $0 = session.receiver }
            let ports = session.ports
            session.mac.start(to: ports)
            XCTAssertTrue(session.wait { $0.screen.record.hasEnded })
            for flow in MediaChannel.allCases {
                XCTAssertTrue(Self.wait { LoopbackSocket.descriptors(port: ports[flow]).isEmpty })
            }
            holder.receiver.withLock { $0 = nil }
            session.end()
            XCTAssertEqual(session.screen.record.tooLate, 0)
            XCTAssertEqual(session.screen.record.shown.count, wanted)
        }
    }

    /// An owner that lets go without a word leaves no socket open.
    func testLetGoWithoutAnEnd() throws {
        let decoder = ScriptedDecoder()
        decoder.answer { ScriptedDecoder.pixels($0) }
        let mac = FakeMediaMac(MediaMac(film: Self.blank, begin: FakeMediaMac.now()))
        let screen = Screen(sums: false)
        var receiver: MediaReceiver? = try MediaReceiver(
            path: LoopbackKind.ipv4.path, ports: PerChannel { $0 == .picture ? mac.picture.port : mac.sound.port },
            wantedPorts: PerChannel { _ in 0 }, limits: Self.patient, make: decoder.maker
        ) { screen.tell($0) }
        weak let gone = receiver
        let ports = PerChannel { receiver!.localPort($0) }
        receiver!.begin(MediaReceiver.Round(keys: mac.mac.keys.offered, size: Self.smallSize, names: mac.mac.clientNames))
        receiver!.answered()
        mac.start(to: ports)
        XCTAssertTrue(Self.wait { screen.record.shown.count > 3 })
        receiver = nil
        XCTAssertTrue(Self.wait { gone == nil })
        for flow in MediaChannel.allCases {
            XCTAssertTrue(Self.wait { LoopbackSocket.descriptors(port: ports[flow]).isEmpty })
        }
        XCTAssertTrue(Self.wait { decoder.ended == Array(0..<decoder.opened.count) })
        mac.stop()
    }
}
