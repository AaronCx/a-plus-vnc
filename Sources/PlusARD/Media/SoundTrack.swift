import Foundation
import PlusRFB
import RemoteCore
import Synchronization

/// Takes the Mac's sound from the receiver to the app's buffer
/// (docs/protocol/ard.md 28.5): the place where the decoder of the sound is
/// called. `SoundRules` decides, and this does it.
///
/// Decoding a packet takes some millionths of a second, but making a decoder
/// can take long, and the receiver's queue never waits for anything. So all of
/// it is done on this one serial queue.
///
/// Nothing of it is there while the owner has set no buffer: the decoder is
/// made with the first packet behind that, and goes as soon as the buffer is
/// taken away.
actor SoundTrack {
    /// Why there is no more sound in this connection.
    enum Failure: Equatable, Sendable {
        /// The system has no decoder for it; its error.
        case noDecoder(OSStatus)
        /// Row 110; the error of the last packet.
        case unreadable(OSStatus)
    }

    private struct Arrived: Sendable {
        let packet: MediaPacket
        let round: Int
        let arrival: UInt64
    }

    private struct Inbox: Sendable {
        var packets: [Arrived] = []
        /// Row 108: those that had to go for newer ones.
        var passedOver = 0
    }

    nonisolated let queue = DispatchSerialQueue(label: "plusard.sound", qos: .userInteractive)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let outlet: SoundOutlet
    private let limits: ARDLimits
    private let clock: @Sendable () -> UInt64
    private let make: SoundDecoderMaker
    private let tell: @Sendable (Failure) -> Void
    private nonisolated let inbox = Mutex(Inbox())
    private nonisolated let shared = Mutex(SoundCounts())

    private var claim: Int?
    private var decoder: (any SoundDecoder)?
    private var rules: SoundRules?
    /// One block, left and right in turn.
    private var samples = [Float](repeating: 0, count: ARDNumbers.MediaType.soundFrames * RemoteSoundBuffer.channelCount)
    private var lastError: OSStatus = noErr
    private var isOver = false

    /// `tell` is called once at most, on this actor's queue.
    init(outlet: SoundOutlet, limits: ARDLimits = .standard,
         clock: @escaping @Sendable () -> UInt64 = RFBOptions.standard.clock,
         make: @escaping SoundDecoderMaker = SoundConverter.make, tell: @escaping @Sendable (Failure) -> Void) {
        self.outlet = outlet
        self.limits = limits
        self.clock = clock
        self.make = make
        self.tell = tell
        // Without this a decoder would live on until the next packet, which
        // may never come.
        outlet.listen { [weak self] in self?.wake() }
    }

    // MARK: From outside, on any thread

    /// The next packet, as it came. Returns at once.
    nonisolated func take(_ packet: MediaPacket, round: Int, arrival: UInt64) {
        let isFirst = inbox.withLock { inbox in
            inbox.packets.append(Arrived(packet: packet, round: round, arrival: arrival))
            if inbox.packets.count > limits.soundPacketsWaiting {
                inbox.packets.removeFirst()
                inbox.passedOver += 1
            }
            return inbox.packets.count == 1
        }
        if isFirst { wake() }
    }

    nonisolated var counts: SoundCounts { shared.withLock { $0 } }

    /// No more sound. Returns at once; what is in the buffer is still heard.
    nonisolated func end() {
        queue.async {
            self.assumeIsolated {
                $0.isOver = true
                $0.letGo()
            }
        }
    }

    private nonisolated func wake() { queue.async { self.assumeIsolated { $0.work() } } }

    // MARK: On the queue

    private func work() {
        let arrived = inbox.withLock { inbox in
            defer { inbox = Inbox() }
            return inbox
        }
        guard !isOver else { return }
        guard outlet.isOn else { return letGo() }
        for (index, next) in arrived.packets.enumerated() {
            // Another buffer than for the last packet, or the first one.
            if level() == nil, !begin() { return }
            guard let level = level() else { continue }
            if index == 0 { rules?.passedOver(arrived.passedOver) }
            rules?.take(next.packet, round: next.round, arrival: next.arrival, level)
            carryOut()
            guard !isOver else { return }
        }
        if let rules { shared.withLock { $0 = rules.counts } }
    }

    /// Nil when the buffer is not this one's to write to.
    private func level() -> SoundRules.Level? {
        guard let claim else { return nil }
        return outlet.use(claim) { SoundRules.Level(waiting: $0.waiting, dryCount: $0.dryCount) }
    }

    /// A buffer is there, and nothing that was decoded before belongs to it.
    private func begin() -> Bool {
        letGo()
        claim = outlet.claim()
        guard let level = level() else { return false }
        switch make() {
        case .success(let made): decoder = made
        case .failure(let error):
            giveUp(.noDecoder(error.status))
            return false
        }
        rules = SoundRules(limits: limits, level: level, counts: counts)
        return true
    }

    private func letGo() {
        if let rules { shared.withLock { $0 = rules.counts } }
        (claim, decoder, rules) = (nil, nil, nil)
    }

    private func giveUp(_ failure: Failure) {
        isOver = true
        letGo()
        tell(failure)
    }

    private func carryOut() {
        while let claim, let level = level(), let step = rules?.next(level, at: clock()) {
            switch step {
            case .gather(let frames): outlet.use(claim) { $0.target = frames }
            case .startAnew:
                decoder?.reset()
                outlet.use(claim) { $0.clear() }
            case .giveUp: giveUp(.unreadable(lastError))
            case .decode(let packet):
                packet.bytes.withUnsafeBytes { decode(UnsafeRawBufferPointer(rebasing: $0[packet.content]), claim) }
            case .conceal: decode(UnsafeRawBufferPointer(start: nil, count: 0), claim)
            case .silence: ARDNumbers.MediaType.silence.withUnsafeBytes { decode($0, claim) }
            }
        }
    }

    private func decode(_ packet: UnsafeRawBufferPointer, _ claim: Int) {
        guard let decoder else { return }
        let status = samples.withUnsafeMutableBufferPointer { decoder.decode(packet, into: $0) }
        if status == noErr {
            // Nonsense can be read without an error and be a million times as
            // loud as sound can be (28.2). `minimum` and `maximum` bring in
            // what is no number as well.
            for index in samples.indices { samples[index] = .minimum(1, .maximum(-1, samples[index])) }
            samples.withUnsafeBufferPointer { samples in outlet.use(claim) { $0.write(samples) } }
        } else {
            lastError = status
        }
        rules?.decoderGave(status == noErr)
    }
}
