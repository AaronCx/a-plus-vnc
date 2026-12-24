import Foundation
import RemoteCore
import Synchronization
@testable import PlusARD

/// The way of the sound from a packet to the app's ear, with a clock that the
/// test moves: a `SoundTrack`, the owner's place for the buffer, and somebody
/// who reads. Nobody plays it.
final class SoundLine {
    let outlet = SoundOutlet()
    let track: SoundTrack
    var heard = Heard()
    private let now: Shared
    private let told: Told

    private final class Shared: Sendable { let time = Mutex(SoundRun.begin) }
    private final class Told: Sendable { let failures = Mutex<[SoundTrack.Failure]>([]) }

    init(_ buffer: RemoteSoundBuffer? = RemoteSoundBuffer(), limits: ARDLimits = .standard,
         make: @escaping SoundDecoderMaker = SoundConverter.make) {
        let (now, told) = (Shared(), Told())
        (self.now, self.told) = (now, told)
        outlet.buffer = buffer
        track = SoundTrack(outlet: outlet, limits: limits, clock: { now.time.withLock { $0 } }, make: make) { failure in
            told.failures.withLock { $0.append(failure) }
        }
    }

    var failures: [SoundTrack.Failure] { told.failures.withLock { $0 } }
    var counts: SoundCounts { track.counts }

    /// A packet comes `time` nanoseconds from the beginning, and is decoded.
    func come(_ content: [UInt8], _ number: Int, at time: UInt64, round: Int = 1, source: UInt32 = 7) {
        let arrival = SoundRun.begin + time
        now.time.withLock { $0 = arrival }
        track.take(SoundMaker.packet(content, sequence: number, source: source), round: round, arrival: arrival)
        settle()
    }

    /// Until everything that was told to the track is done.
    func settle() { track.queue.sync {} }

    /// Lets packets come one every 10 milliseconds, those of `loses` never,
    /// and reads as much as they bring from the time on that there is a
    /// buffer.
    func play(_ numbers: Range<Int>, of packets: [[UInt8]] = SoundMaker.loop, loses: Set<Int> = [], round: Int = 1,
              source: UInt32 = 7) {
        for number in numbers {
            if !loses.contains(number) {
                come(packets[number % packets.count], number, at: UInt64(number) * SoundMaker.step, round: round,
                     source: source)
            }
            if let buffer = outlet.buffer { heard.read(buffer, SoundMaker.frames) }
        }
    }
}

/// A decoder that the test looks at: it says how many of its kind were made
/// and are there still, and does what it is told. Without `rule` it is Apple's.
final class WatchedSoundDecoder: SoundDecoder {
    /// What the decoders of one maker have in common.
    final class Log: Sendable {
        struct State {
            var made = 0
            var alive = 0
            var resets = 0
            /// The size of each packet.
            var given: [Int] = []
            var error: OSStatus?
        }
        let state = Mutex(State())
        /// The status for a packet; nil for what the real decoder says.
        let rule: @Sendable ([UInt8]) -> OSStatus?

        init(_ rule: @escaping @Sendable ([UInt8]) -> OSStatus? = { _ in nil }) { self.rule = rule }

        var made: Int { state.withLock { $0.made } }
        var alive: Int { state.withLock { $0.alive } }
        var resets: Int { state.withLock { $0.resets } }
        var given: [Int] { state.withLock { $0.given } }
        /// The next ones cannot be made, for this reason.
        func refuse(_ error: OSStatus?) { state.withLock { $0.error = error } }

        var maker: SoundDecoderMaker {
            { [self] in
                if let error = state.withLock({ $0.error }) { return .failure(DecoderError(status: error)) }
                return SoundConverter.make().map { WatchedSoundDecoder($0, self) }
            }
        }
    }

    private let real: any SoundDecoder
    private let log: Log

    private init(_ real: any SoundDecoder, _ log: Log) {
        (self.real, self.log) = (real, log)
        log.state.withLock { ($0.made, $0.alive) = ($0.made + 1, $0.alive + 1) }
    }

    deinit { log.state.withLock { $0.alive -= 1 } }

    func decode(_ packet: UnsafeRawBufferPointer, into samples: UnsafeMutableBufferPointer<Float>) -> OSStatus {
        log.state.withLock { $0.given.append(packet.count) }
        return log.rule(Array(packet)) ?? real.decode(packet, into: samples)
    }

    func reset() {
        log.state.withLock { $0.resets += 1 }
        real.reset()
    }
}
