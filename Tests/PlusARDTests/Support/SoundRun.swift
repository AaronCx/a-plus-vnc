import Foundation
@testable import PlusARD

/// `SoundRules` with a decoder and a buffer that are models, and a clock that
/// jumps from one event to the next: minutes of sound in a moment.
struct SoundRun {
    /// `RemoteSoundBuffer`, without the samples.
    struct Buffer {
        static let capacity = 32_768
        static let limit = 9_600

        private(set) var waiting = 0
        private(set) var dryCount = 0
        private(set) var isPlaying = false
        var target = 1_920

        mutating func write() {
            waiting = waiting + 480 > Self.capacity ? 0 : waiting + 480
        }

        mutating func clear() { (waiting, isPlaying) = (0, false) }

        /// Returns how many frames were heard.
        mutating func read(_ frames: Int) -> Int {
            if waiting > Self.limit { waiting = target }
            if waiting >= target { isPlaying = true }
            guard isPlaying else { return 0 }
            let given = min(waiting, frames)
            waiting -= given
            if given < frames { (isPlaying, dryCount) = (false, dryCount + 1) }
            return given
        }
    }

    /// One step, short enough to be compared: a packet is its number.
    enum Done: Equatable {
        case gather(Int), startAnew, giveUp, conceal, silence, decode(Int)
    }

    static let ms = SoundMaker.ms
    static let begin: UInt64 = 5_000_000_000_000

    var rules: SoundRules
    var buffer = Buffer()
    /// All steps, unless they are too many to keep.
    var done: [Done] = []
    var keepsSteps = true
    /// Packets the decoder does not read, by their number.
    var refuses: (Int) -> Bool = { _ in false }
    var conceals = true
    /// Packets of silence, by their number.
    var isSilent: (Int) -> Bool = { _ in false }
    /// The most and the least that waited when a packet came, since these
    /// were set to nil.
    var most: Int?
    var least: Int?
    /// The most packets the rules ever kept.
    private(set) var mostKept = 0

    init(limits: ARDLimits = .standard) {
        rules = SoundRules(limits: limits, level: SoundRules.Level(waiting: 0, dryCount: 0))
    }

    var level: SoundRules.Level { SoundRules.Level(waiting: buffer.waiting, dryCount: buffer.dryCount) }
    /// The packets that were decoded, and everything else that was heard.
    var heard: [Done] {
        done.filter {
            if case .gather = $0 { false } else { true }
        }
    }

    /// A packet comes at `time`, in nanoseconds from the beginning, and is
    /// looked at `late` after that.
    mutating func come(_ number: Int, at time: UInt64, late: UInt64 = 0, round: Int = 1, source: UInt32 = 7) {
        most = max(most ?? 0, buffer.waiting)
        least = min(least ?? .max, buffer.waiting)
        let arrival = Self.begin + time
        let content = isSilent(number) ? ARDNumbers.MediaType.silence : [UInt8(truncatingIfNeeded: number)]
        rules.take(SoundMaker.packet(content, sequence: number, source: source), round: round, arrival: arrival, level)
        while let step = rules.next(level, at: arrival + late) { carryOut(step) }
        mostKept = max(mostKept, rules.packetsKept)
    }

    private mutating func carryOut(_ step: SoundRules.Step) {
        let done: Done
        switch step {
        case .gather(let frames):
            buffer.target = frames
            done = .gather(frames)
        case .startAnew:
            buffer.clear()
            done = .startAnew
        case .giveUp: done = .giveUp
        case .conceal:
            if conceals { buffer.write() }
            done = .conceal
            rules.decoderGave(conceals)
        case .silence:
            buffer.write()
            done = .silence
            rules.decoderGave(true)
        case .decode(let packet):
            let number = Int(packet.header.sequence)
            let isRead = !refuses(number)
            if isRead { buffer.write() }
            done = .decode(number)
            rules.decoderGave(isRead)
        }
        if keepsSteps { self.done.append(done) }
    }

    /// Lets packets come one every 10 milliseconds from `time` on while the
    /// buffer is read, `block` frames at a time. With as many as a packet has,
    /// 1,440 are the least that ever wait, and row 112 has nothing to do.
    mutating func play(_ numbers: Range<Int>, from time: UInt64, block: Int = SoundMaker.frames) {
        var clock = Reader(block: block, from: time)
        for (index, number) in numbers.enumerated() {
            let now = time + UInt64(index) * SoundMaker.step
            clock.read(&buffer, until: now)
            come(number, at: now)
        }
        clock.read(&buffer, until: time + UInt64(numbers.count) * SoundMaker.step)
    }

    /// An app's audio thread, whose clock goes a little wrong.
    struct Reader {
        let block: Int
        /// So many millionths faster than the Mac's.
        var error = 0.0
        private var next: Double

        init(block: Int = 512, error: Double = 0, from time: UInt64 = 0) {
            (self.block, self.error, next) = (block, error, Double(time))
        }

        mutating func read(_ buffer: inout Buffer, until time: UInt64) {
            while next < Double(time) {
                _ = buffer.read(block)
                next += Double(block) / 48_000 * 1e9 * (1 - error / 1e6)
            }
        }
    }
}
