import Foundation
import PlusRFB
import RemoteCore
import Synchronization

/// The receiving side of a session with video (docs/protocol/ard.md 21 to
/// 29): it owns the two UDP flows, puts whole pictures together, and sends
/// the Mac the reports and requests it needs.
///
/// Its order of use, by the session that talks to the Mac over TCP:
///
/// 1. `init`, before the offer is made: both sockets are open then.
/// 2. `begin` with the offer's keys, right before the offer leaves, because
///    the Mac's first packet can be here before its answer.
/// 3. `answered`, when the Mac's answer has come.
/// 4. When the display is to change: `expectNewDisplay` right before the
///    display request, then `begin` with the keys of a new offer when the
///    layout is here, or `keepDisplay` when it turned out that the size of
///    the video stays.
/// 5. When the picture gets a lower limit while the video runs: `begin` with a
///    round that `isForRate`, and `rateRefused` if the Mac will not have it.
/// 6. `end`, at any time.
///
/// `tell` is called on the receiver's queue, one event after the other, and
/// has to return at once. `failed` is the last one: the receiver has ended
/// itself, and the session goes on in Standard (29.4).
///
/// Everything it decides stands in `MediaRules`. All of that runs on one queue
/// of its own, which never waits for anything: the decoder has queues of its
/// own.
actor MediaReceiver {
    /// What belongs to one offer.
    ///
    /// Unchecked because of the keys' memory: whoever hands a round over has
    /// written its offer already, and does not touch the keys again. The
    /// receiver wipes them.
    struct Round: @unchecked Sendable {
        var keys: MediaOffer.Keys
        /// The size of the video: the display's logical size times its own
        /// scale, and not the layout's size in pixels (24.3).
        var size: RemotePixelSize
        /// The source identifiers that the offer's proposals name for us, one
        /// for each flow (20.6). Nil when they are not known: then they are
        /// those of the round before, or learned from the Mac's first report
        /// on each flow (26.5), and until then nothing is asked for.
        var names: PerChannel<UInt32>?
        /// The offer has the picture's lower limit (26.4).
        var isLow = false
        /// It was made for that alone, while the video runs: until the Mac sends
        /// the picture under its keys, that video goes on (29.5).
        var isForRate = false

        func wipe() {
            for key in [keys.soundUp, keys.soundDown, keys.pictureUp, keys.pictureDown] { key.wipe() }
        }
    }

    enum Event: Sendable {
        /// The first packet that passed its check: the Mac sends, and its
        /// packets reach us.
        case firstPacket
        /// The next picture, with old rows for what is missing of it. `isFirst`: of
        /// the last round that is not `isForRate`, so the video's size is another
        /// one from here on, or video begins.
        case picture(RemoteVideoPicture, isFirst: Bool)
        /// The Mac has taken the round that `isForRate`: the picture comes under
        /// its keys.
        case rateLowered
        /// The decoder has refused a strip that it got behind a loss: from here on
        /// the picture stands still behind each until a key picture comes (26.3,
        /// item 14).
        case waitsBehindLoss(StripDecoder.Trouble)
        /// For the owner's overlay, once a second from the first packet on.
        case stats(RemoteVideoStats)
        /// The sound cannot be decoded, and none follows. The video goes on.
        case soundFailed(SoundTrack.Failure)
        /// Video cannot go on. The last event.
        case failed(Failure)
    }

    /// Why Standard has to take over: the lines of 29.4's table that can be
    /// found out here, and what the system can do to a flow.
    enum Failure: Equatable, Sendable {
        /// No answer to the media offer.
        case noAnswer
        /// It answered, and nothing came on either flow.
        case nothingCame
        /// So many packets came, and none passed its check.
        case noneValid(Int)
        /// Packets passed, and no whole picture came of them.
        case noPicture
        /// Nothing valid has come for too long, reports included, and the main
        /// connection says that the network is there; or nothing of a key
        /// picture that is needed; or so much was lost that no picture could be
        /// shown for too long (row 68).
        case stopped
        /// Row 68, by the decoder: strips come whole, and none can be decoded.
        case unreadable
        /// No whole picture of a new size (row 74).
        case newSizeNotShown
        /// This device has no decoder for the format; the system's error.
        case cannotDecode(OSStatus)
        /// It has one, and it is not to be had now.
        case decoderUnavailable
        /// Row 67: strips of this size do not make up the video's.
        case wrongSize(width: Int, height: Int)
        /// The system closed a flow, or let nothing out of it (row 91).
        case flowEnded(MediaChannel, MediaFlowEnd)
        /// The system refused a cipher for the keys.
        case noCipher
    }

    private struct Flows: Sendable {
        let picture: MediaFlow
        let sound: MediaFlow

        subscript(channel: MediaChannel) -> MediaFlow { channel == .picture ? picture : sound }
    }

    nonisolated let queue = DispatchSerialQueue(label: "plusard.media", qos: .userInteractive)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let limits: ARDLimits
    private let make: DecoderMaker
    private let outlet: SoundOutlet
    private let makeSound: SoundDecoderMaker
    private let tell: @Sendable (Event) -> Void
    private nonisolated let clock = RFBOptions.standard.clock
    /// Nil only while `init` runs.
    private nonisolated let flows = Mutex<Flows?>(nil)
    private nonisolated let shared: Mutex<(counts: MediaCounts, lull: MediaLull)>
    /// A word of the main connection waits for its turn on the queue.
    private nonisolated let hasWord = Atomic<Bool>(false)
    /// Set by `end()` on the caller's thread, so that nothing is told after
    /// it, however much is still on its way.
    private nonisolated let isSilent = Atomic<Bool>(false)

    private var rules: MediaRules
    private var decoder: StripDecoder?
    /// Nil until there is sound that the app wants to hear.
    private var track: SoundTrack?
    private let timer: any DispatchSourceTimer
    /// When the timer comes, if it is set.
    private var alarm: UInt64?
    private var isOver = false

    /// Opens both flows. `ports`: the Mac's, which it names before any offer
    /// (20.1). `wantedPorts`: ours, and only there the Mac finds us (21.2).
    /// `outlet`: where the sound goes, while the app has put a buffer there.
    init(
        path: RemoteStreamPath,
        ports: PerChannel<UInt16>,
        wantedPorts: PerChannel<UInt16>,
        limits: ARDLimits = .standard,
        random: MediaOffer.RandomSource = RFBOptions.standard.random,
        make: @escaping DecoderMaker = VideoToolboxSession.hardware,
        outlet: SoundOutlet = SoundOutlet(),
        makeSound: @escaping SoundDecoderMaker = SoundConverter.make,
        tell: @escaping @Sendable (Event) -> Void
    ) throws(MediaFlowFailure) {
        self.limits = limits
        self.make = make
        self.outlet = outlet
        self.makeSound = makeSound
        self.tell = tell
        shared = Mutex((MediaCounts(), MediaLull(limits: limits)))
        // One 4-byte number for each flow and three for the name.
        var drawn = [UInt8](repeating: 0, count: 20)
        _ = drawn.withUnsafeMutableBytes { random($0) }
        rules = MediaRules(
            limits: limits, name: drawn[8...].map { String(format: "%02x", $0) }.joined().utf8.map { $0 },
            strangers: PerChannel { channel in
                drawn.withUnsafeBytes { LayoutReader.u32($0, 4 * channel.rawValue) }
            },
            at: clock()
        )
        timer = DispatchSource.makeTimerSource(queue: queue)
        // Before anything can fail: the system ends a program that lets go of
        // a source which was never activated. It is not set yet.
        timer.setEventHandler { [weak self] in self?.assumeIsolated { $0.alarmRang() } }
        timer.activate()

        // A flow can speak before anybody has it. Its first words wait until
        // both are in their place.
        queue.suspend()
        defer { queue.resume() }
        do throws(MediaFlowFailure) {
            let picture = try Self.open(.picture, path, ports, wantedPorts, queue, limits) { [weak self] in
                self?.came($0, on: .picture)
            }
            let sound = try Self.open(.sound, path, ports, wantedPorts, queue, limits) { [weak self] in
                self?.came($0, on: .sound)
            }
            flows.withLock { $0 = Flows(picture: picture, sound: sound) }
        } catch {
            // The error is the caller's only word: that the other flow ends is
            // no event.
            isSilent.store(true, ordering: .sequentiallyConsistent)
            throw error
        }
    }

    deinit {
        timer.cancel()
        decoder?.end()
        track?.end()
    }

    private static func open(
        _ channel: MediaChannel, _ path: RemoteStreamPath, _ ports: PerChannel<UInt16>,
        _ wantedPorts: PerChannel<UInt16>, _ queue: DispatchSerialQueue, _ limits: ARDLimits,
        handler: @escaping @Sendable (MediaFlowEvent) -> Void
    ) throws(MediaFlowFailure) -> MediaFlow {
        try MediaFlow(path: path, port: ports[channel], wantedPort: wantedPorts[channel], queue: queue,
                      limits: limits, handler: handler)
    }

    // MARK: From outside, on any thread

    /// Whether both flows have the ports the Mac sends to. If not, nothing
    /// is expected to come (21.2, item 2).
    nonisolated var hasWantedPorts: Bool {
        flows.withLock { flows in MediaChannel.allCases.allSatisfy { flows?[$0].hasWantedPort == true } }
    }

    nonisolated func localPort(_ channel: MediaChannel) -> UInt16 { flows.withLock { $0?[channel].localPort ?? 0 } }

    /// As of the last packets or the last alarm.
    nonisolated var counts: MediaCounts { shared.withLock { $0.counts } }

    /// Whether the Mac has just been away (29.5).
    nonisolated var hasJustBeenAway: Bool { shared.withLock { $0.lull.isRecent(at: Self.steadyClock()) } }

    /// Goes on while the device sleeps, which `clock` does not.
    private static func steadyClock() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }

    /// What the socket of a flow has counted, which is before any check.
    nonisolated func flowCounts(_ channel: MediaChannel) -> MediaFlowCounts {
        flows.withLock { $0?[channel].counts ?? MediaFlowCounts() }
    }

    /// An offer with these keys is about to leave. The first one begins the
    /// video; each further one a new size, whose first picture follows with
    /// `isFirst`. A round of another size that comes before that picture waits
    /// for it, and what the Mac sends meanwhile under its keys is refused (27,
    /// item 5).
    nonisolated func begin(_ round: Round) {
        onQueue { receiver, actions in receiver.rules.begin(round, at: receiver.clock(), &actions) }
    }

    /// The Mac will not have the round that `isForRate`: the video goes on
    /// without it, unless it has begun to use its keys.
    nonisolated func rateRefused() {
        onQueue { receiver, _ in receiver.rules.rateRefused(at: receiver.clock()) }
    }

    /// The Mac's answer to the last offer has come.
    nonisolated func answered() {
        onQueue { receiver, _ in receiver.rules.answered(at: receiver.clock()) }
    }

    /// The Mac is about to be asked for another display, or its display goes to
    /// sleep. From here to the first picture of the next round silence is no
    /// fault, and no key picture is asked for. How long that may take is the
    /// session's to watch (row 80).
    nonisolated func expectNewDisplay() {
        onQueue { receiver, _ in receiver.rules.displayChanges(true, at: receiver.clock()) }
    }

    /// The display, or at least the size of the video, stays as it was.
    nonisolated func keepDisplay() {
        onQueue { receiver, _ in receiver.rules.displayChanges(false, at: receiver.clock()) }
    }

    /// Something has come on the main connection, so the network is there
    /// (29.4). What comes before the queue has had its turn is one word with it,
    /// however much a Mac says. Returns whether this one began it.
    @discardableResult
    nonisolated func macSpoke() -> Bool {
        guard !hasWord.exchange(true, ordering: .sequentiallyConsistent) else { return false }
        onQueue { receiver, _ in
            receiver.hasWord.store(false, ordering: .sequentiallyConsistent)
            receiver.rules.macSpoke(at: receiver.clock())
            receiver.shared.withLock { $0.lull.macSpoke(at: Self.steadyClock()) }
        }
        return true
    }

    /// No more video. No event begins after this returns; one that is being
    /// told on the queue at this moment may still be under way. Both ports are
    /// free again shortly after, and the keys are wiped.
    nonisolated func end() {
        isSilent.store(true, ordering: .sequentiallyConsistent)
        flows.withLock { flows in MediaChannel.allCases.forEach { flows?[$0].cancel() } }
        queue.async { self.assumeIsolated { $0.close() } }
    }

    /// Does something with the rules on the queue, then what follows from it.
    private nonisolated func onQueue(_ work: @escaping @Sendable (isolated MediaReceiver, inout [MediaRules.Action]) -> Void) {
        queue.async {
            self.assumeIsolated { receiver in
                var actions: [MediaRules.Action] = []
                work(receiver, &actions)
                receiver.goOn(&actions)
            }
        }
    }

    // MARK: On the queue

    private nonisolated func came(_ event: MediaFlowEvent, on channel: MediaChannel) {
        assumeIsolated { $0.take(event, on: channel) }
    }

    private func take(_ event: MediaFlowEvent, on channel: MediaChannel) {
        guard !isOver else { return }
        var actions: [MediaRules.Action] = []
        switch event {
        case .packets(let packets):
            let now = clock()
            for packet in packets { rules.receive(packet, on: channel, at: now, &actions) }
            goOn(&actions)
        case .ended(let end):
            rules.fail(.flowEnded(channel, end), &actions)
            carryOut(actions)
        }
    }

    private func alarmRang() {
        alarm = nil
        guard !isOver else { return }
        var actions: [MediaRules.Action] = []
        goOn(&actions)
    }

    /// What is due by now, what follows from it, and the next alarm.
    private func goOn(_ actions: inout [MediaRules.Action]) {
        guard !isOver else { return }
        let (now, read) = readUntilNow(&actions)
        rules.pass(at: now, readUntil: read, &actions)
        var counts = rules.counts
        counts.sound = track?.counts ?? counts.sound
        shared.withLock { shared in
            if counts.packets > shared.counts.packets { shared.lull.mediaCame(at: Self.steadyClock()) }
            shared.counts = counts
        }
        carryOut(actions)
        // An alarm that comes too early finds nothing to do and sets the next
        // one: that is cheaper than to move it with every packet.
        guard !isOver, let deadline = rules.deadline, deadline < alarm ?? .max else { return }
        alarm = deadline
        timer.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline))
    }

    /// When this queue was busy with something else, packets that came long
    /// ago still wait in the sockets, and by the time alone they would be given
    /// up as lost (21.5). Reads them, and says what time it is and until when
    /// nothing is left unread.
    private func readUntilNow(_ actions: inout [MediaRules.Action]) -> (now: UInt64, read: UInt64) {
        // Before the reading: what comes during it can be from after this.
        let now = clock()
        var read = now
        guard let flows = flows.withLock({ $0 }) else { return (now, read) }
        for channel in MediaChannel.allCases {
            let (packets, isEmptied) = flows[channel].read()
            for packet in packets { rules.receive(packet, on: channel, at: now, &actions) }
            if !isEmptied { read = min(read, packets.last?.arrival ?? 0) }
        }
        return (now, read)
    }

    private func carryOut(_ actions: [MediaRules.Action]) {
        for action in actions {
            switch action {
            case .send(let packet, let channel): _ = flows.withLock { $0?[channel].send(packet) }
            case .expect(let size): expect(size)
            case .decode(let strip): decoder?.decode(strip)
            case .leftOut(let places, let timeStamp): decoder?.leaveOut(places, of: timeStamp)
            case .sound(let packet, let round, let arrival):
                // Off: counted, as always, and that is all.
                if outlet.isOn { soundTrack().take(packet, round: round, arrival: arrival) }
            case .firstPacket: say(.firstPacket)
            case .rateLowered: say(.rateLowered)
            case .waitsBehindLoss(let trouble): say(.waitsBehindLoss(trouble))
            case .stats(let stats): say(.stats(stats))
            case .fail(let failure):
                close()
                say(.failed(failure))
            }
        }
    }

    private func expect(_ size: RemotePixelSize) {
        if let decoder { return decoder.expect(size: size) }
        decoder = StripDecoder(size: size, limits: limits, clock: clock, make: make) { [weak self] event in
            guard let self else { return }
            // One queue for all that is told, so one order, and one end.
            self.queue.async { self.assumeIsolated { $0.take(event) } }
        }
    }

    private func soundTrack() -> SoundTrack {
        if let track { return track }
        let made = SoundTrack(outlet: outlet, limits: limits, clock: clock, make: makeSound) { [weak self] failure in
            guard let self else { return }
            // The same queue again, and nothing behind `failed`.
            self.queue.async {
                self.assumeIsolated { receiver in
                    if !receiver.isOver { receiver.say(.soundFailed(failure)) }
                }
            }
        }
        track = made
        return made
    }

    private func take(_ event: StripDecoder.Event) {
        guard !isOver else { return }
        var actions: [MediaRules.Action] = []
        switch event {
        case .picture(let picture):
            if case .show(let isFirst) = rules.decoded(picture.timeStamp, at: clock(), &actions) {
                say(.picture(picture, isFirst: isFirst))
            }
        case .needsKeyPicture(let trouble, let timeStamp):
            rules.decoderIsInTrouble(trouble, about: timeStamp, at: clock(), &actions)
        case .failed(let failure):
            rules.fail(Self.failure(for: failure), &actions)
            return carryOut(actions)
        }
        goOn(&actions)
    }

    static func failure(for failure: StripDecoder.Failure) -> Failure {
        switch failure {
        case .cannotDecode(let status): .cannotDecode(status)
        case .unavailable: .decoderUnavailable
        case .unreadable: .unreadable
        case .wrongSize(let width, let height): .wrongSize(width: width, height: height)
        }
    }

    private func close() {
        guard !isOver else { return }
        isOver = true
        timer.cancel()
        flows.withLock { flows in MediaChannel.allCases.forEach { flows?[$0].cancel() } }
        decoder?.end()
        decoder = nil
        track?.end()
        track = nil
        rules.end()
    }

    private func say(_ event: Event) {
        guard !isSilent.load(ordering: .sequentiallyConsistent) else { return }
        tell(event)
    }
}
