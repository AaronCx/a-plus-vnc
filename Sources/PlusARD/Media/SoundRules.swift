/// What became of the sound's packets, for the owner's overlay.
struct SoundCounts: Equatable, Sendable {
    /// Packets that the decoder read.
    var decoded = 0
    /// Blocks of 10 milliseconds that were made up, for lost packets or
    /// because the buffer was about to run dry.
    var filled = 0
    /// Packets that the decoder did not read.
    var refused = 0
    /// Packets that it was not given: too late, too old, too many, or of a
    /// sound that another one has followed.
    var leftOut = 0
}

/// Everything about the sound that is decided and not done (docs/protocol/
/// ard.md 28.5): which packet the decoder gets and when, what it gets for one
/// that is lost, how much gathers in the app's buffer, and when it is no use.
///
/// It has no decoder, no buffer and no clock. The owner, `SoundTrack`, brings
/// what came and when, and then asks for one step after the other:
///
///     rules.take(packet, …)
///     while let step = rules.next(level, at: now) { … }
///
/// So minutes of sound can be tried in a second.
///
/// Two rules stand above the others. Whatever is wrong is put right in front
/// of the decoder: a hole behind it clicks, and in front of it the decoder
/// joins both sides (28.2). And nothing here is ever worth waiting for longer
/// than the buffer lasts: sound that is late is worse than sound that lacks
/// 10 milliseconds.
struct SoundRules {
    /// What the app's buffer says of itself.
    struct Level: Equatable, Sendable {
        /// The frames that wait in it.
        var waiting: Int
        /// How often it has run dry.
        var dryCount: Int
    }

    /// What to do next. After the last three the owner says with
    /// `decoderGave` how it went, before it asks again.
    enum Step: Equatable {
        /// So many frames are to gather in the buffer before one is heard.
        case gather(Int)
        /// The decoder forgets what it had, and what waits in the buffer goes:
        /// the packet behind this belongs to nothing before it.
        case startAnew
        /// The packets behind it cannot be decoded either. The last step.
        case giveUp
        case decode(MediaPacket)
        /// The decoder makes up a block from what it had last: it is given an
        /// empty packet.
        case conceal
        /// It is given a packet of silence.
        case silence
    }

    /// Whose sound is heard.
    private struct Stream {
        let round: Int
        let source: UInt32
        /// The sources that this one has followed in the same round. There
        /// are no more than row 58 allows.
        let former: [UInt32]
    }

    private static let frames = ARDNumbers.MediaType.soundFrames

    private let limits: ARDLimits
    private(set) var counts: SoundCounts
    private(set) var isOver = false

    private var stream: Stream?
    private var order: PacketOrder
    /// In their order, with nothing missing between them that may still come.
    private var ready: [PacketOrder.Item] = []
    private var startsAnew = true

    private var lostInARow = 0
    private var filledInARow = 0
    /// Row 110: the packets refused since a second of sound was read without
    /// one, and the packets of sound read since the last of them.
    private var refused = 0
    private var readSince = 0
    /// Blocks to make up before the next packet's turn.
    private var toFill = 0
    /// The decoder makes something of an empty packet.
    private var canConceal = true
    private var lastStep: Step?

    /// The buffer as the owner has seen it last.
    private var level: Level
    /// Row 111. It is told before anything else.
    private(set) var target: Int
    private var isTargetTold = false
    private var calmSince: UInt64?
    /// The frames written since the buffer was empty. From `target` on they
    /// are being heard.
    private var gathered = 0
    /// Row 112: since when the lowest level is looked for, and what it is.
    private var lowest: (since: UInt64, waiting: Int)?
    private var tooMany = 0
    private var sinceLeftOut = 0

    /// What waits here, for the test that nothing grows.
    var packetsKept: Int { ready.count + order.packetsWaiting }

    /// `level`: as the buffer is, which may have been somebody else's.
    /// `counts`: what was counted before, to go on from.
    init(limits: ARDLimits, level: Level, counts: SoundCounts = SoundCounts()) {
        self.limits = limits
        self.level = level
        self.counts = counts
        target = limits.soundTarget.lowerBound
        order = Self.order(limits)
    }

    /// The order of one source, with the sound's own bounds (rows 107 and
    /// 108).
    private static func order(_ limits: ARDLimits) -> PacketOrder {
        var own = limits
        own.videoSources = 1
        own.latePacketWait = limits.lateSoundWait
        own.packetsWaiting = limits.soundPacketsWaiting
        return PacketOrder(limits: own)
    }

    // MARK: What comes

    /// A packet that has passed its check. `round` rises with each new set of
    /// keys (27).
    mutating func take(_ packet: MediaPacket, round: Int, arrival: UInt64, _ level: Level) {
        guard !isOver else { return }
        guard isOfNewestStream(packet.header.source, round) else {
            counts.leftOut += 1
            return
        }
        let (waiting, passed) = (order.packetsWaiting, ready.count)
        order.receive(packet, at: arrival, into: &ready)
        // Row 107. The buffer goes on being emptied while a late packet is
        // waited for.
        order.expire(at: level.waiting < limits.lateSoundLevel ? .max : arrival, into: &ready)
        // What neither waits nor goes on came twice or too late, or waited
        // when the numbers leapt.
        let going = ready[passed...].count { if case .packet = $0 { true } else { false } }
        counts.leftOut += waiting + 1 - order.packetsWaiting - going
    }

    /// Row 108: so many had to go before anybody looked at them.
    mutating func passedOver(_ count: Int) { counts.leftOut += count }

    /// The Mac's sound follows its newest offer, and a source that is heard
    /// for the first time follows the one before it. What is behind goes.
    private mutating func isOfNewestStream(_ source: UInt32, _ round: Int) -> Bool {
        var former: [UInt32] = []
        if let stream {
            guard round >= stream.round else { return false }
            if round == stream.round {
                guard source != stream.source else { return true }
                guard !stream.former.contains(source) else { return false }
                former = stream.former + [stream.source]
            }
        }
        stream = Stream(round: round, source: source, former: former)
        counts.leftOut += order.packetsWaiting
        order = Self.order(limits)
        ready = []
        toFill = 0
        startsAnew = true
        return true
    }

    // MARK: What to do

    /// The next step, for the buffer as it is now. Nil when there is nothing
    /// to do before the next packet.
    mutating func next(_ level: Level, at now: UInt64) -> Step? {
        guard !isOver else { return nil }
        if refused >= limits.soundPacketsRefused {
            isOver = true
            // What has waited behind the last of them is of no use either.
            ready = []
            order = Self.order(limits)
            return .giveUp
        }
        if let target = newTarget(level, now) { return .gather(target) }
        self.level = level
        while true {
            if toFill > 0 {
                toFill -= 1
                return step(canConceal && filledInARow < limits.soundPacketsConcealed ? .conceal : .silence)
            }
            guard let item = ready.first else { return nil }
            guard case .packet(let packet, let arrival) = item else {
                if case .lost(_, let count) = item { lose(count) }
                ready.removeFirst()
                continue
            }
            // Row 72. It is as good as lost, and whatever was heard before it
            // has run out by now.
            if now > MediaOrder.later(arrival, by: limits.soundAge) {
                counts.leftOut += 1
                lostInARow += 1
                ready.removeFirst()
                continue
            }
            if startsAnew || lostInARow > limits.soundPacketsMadeUp {
                startsAnew = false
                lostInARow = 0
                begin(with: 0)
                return .startAnew
            }
            if isRunningLow(at: now) {
                toFill += 1
                continue
            }
            ready.removeFirst()
            sinceLeftOut += 1
            if tooMany > 0, sinceLeftOut >= limits.soundLeftOutSpacing {
                tooMany -= 1
                sinceLeftOut = 0
                counts.leftOut += 1
                continue
            }
            return step(.decode(packet))
        }
    }

    private mutating func step(_ step: Step) -> Step {
        lastStep = step
        return step
    }

    /// What the decoder made of the last step: a whole block, which is in the
    /// buffer now, or nothing.
    mutating func decoderGave(_ isWhole: Bool) {
        if isWhole { gathered += Self.frames }
        switch lastStep {
        case .decode(let packet) where isWhole:
            counts.decoded += 1
            (lostInARow, filledInARow) = (0, 0)
            // A Mac's silence can be read whatever its sound is like, and one
            // packet of sound can by chance.
            if !packet.bytes[packet.content].elementsEqual(ARDNumbers.MediaType.silence) { readSince += 1 }
            if readSince >= limits.soundPacketsRefused { refused = 0 }
        case .decode:
            // The decoder forgets what it had, so nothing joins what follows
            // to what was heard before (28.2).
            counts.refused += 1
            refused += 1
            readSince = 0
            startsAnew = true
        case .conceal where !isWhole:
            canConceal = false
            toFill += 1
        case .conceal, .silence:
            guard isWhole else { break }
            counts.filled += 1
            filledInARow += 1
        case .gather, .startAnew, .giveUp, nil:
            break
        }
        lastStep = nil
    }

    /// Row 109. Without its time being filled a lost packet would make the
    /// buffer run dry sooner. If it is dry already, silence has been heard for
    /// it, and to fill it now would only make the sound late. And what comes
    /// before a new beginning goes with it.
    private mutating func lose(_ count: Int) {
        lostInARow += count
        if !startsAnew, lostInARow <= limits.soundPacketsMadeUp, level.waiting > 0 { toFill += count }
    }

    // MARK: How much waits

    /// Row 111: more gathers each time the buffer has run dry, and less again
    /// when that has not happened for a while.
    private mutating func newTarget(_ level: Level, _ now: UInt64) -> Int? {
        let isFirst = !isTargetTold
        isTargetTold = true
        let before = target
        if level.dryCount != self.level.dryCount {
            begin(with: level.waiting)
            self.level = level
            calmSince = now
            target = min(target + limits.soundTargetRise, limits.soundTarget.upperBound)
        } else if now >= MediaOrder.later(calmSince ?? now, by: limits.soundCalmWait) {
            calmSince = now
            target = max(target - limits.soundTargetFall, limits.soundTarget.lowerBound)
        } else {
            calmSince = calmSince ?? now
        }
        return isFirst || target != before ? target : nil
    }

    /// The buffer gathers anew, and has so many frames.
    private mutating func begin(with frames: Int) {
        gathered = frames
        lowest = nil
        tooMany = 0
    }

    /// Row 112. The Mac's clock and this device's are never quite the same, so
    /// the buffer fills or empties slowly; and what a bad moment of the network
    /// leaves in it is heard late from then on. Right before a write it is at
    /// its lowest, and the lowest of a second is what is there all the time.
    /// Too much of that is worked off by leaving out packets. When there is
    /// less than one lost packet can cost, its own block and the wait for it
    /// (row 107), one more block is made up before it happens.
    private mutating func isRunningLow(at now: UInt64) -> Bool {
        guard gathered >= target, tooMany == 0 else { return false }
        let waiting = min(lowest?.waiting ?? level.waiting, level.waiting)
        let since = lowest?.since ?? now
        guard now >= MediaOrder.later(since, by: limits.soundLevelWait) else {
            lowest = (since, waiting)
            return false
        }
        lowest = nil
        if waiting > target + limits.soundExcess { tooMany = (waiting - target) / Self.frames }
        return waiting < limits.lateSoundLevel + Self.frames && level.waiting > 0
    }
}
