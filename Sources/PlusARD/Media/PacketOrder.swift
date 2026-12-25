import Foundation

/// How the counters of a media flow are compared: by the shorter way round,
/// because each begins anew after its last value (docs/protocol/ard.md 23.1
/// and 23.2).
enum MediaOrder {
    /// How many steps `end` is ahead of `start`; below zero when it is
    /// behind.
    static func distance(from start: UInt16, to end: UInt16) -> Int {
        Int(Int16(bitPattern: end &- start))
    }

    static func isAfter(_ number: UInt16, _ other: UInt16) -> Bool { distance(from: other, to: number) > 0 }

    /// `time` and `wait`, which stops at the end of time.
    static func later(_ time: UInt64, by wait: UInt64) -> UInt64 {
        let (sum, overflow) = time.addingReportingOverflow(wait)
        return overflow ? .max : sum
    }
}

/// Puts the packets of a media flow in order, each source for itself
/// (23.3, item 1). It takes packets that have passed their check and has no
/// clock: the caller says when a packet arrived, and calls `expire` when
/// `deadline` has come.
///
/// Nothing is stored while packets come in order. A packet that comes too
/// early waits behind the hole in front of it, for at most
/// `latePacketWait`.
struct PacketOrder {
    enum Item: Equatable {
        /// The next packet of its source, with the time it arrived.
        case packet(MediaPacket, arrival: UInt64)
        /// So many packets of this source will not come any more. The packet
        /// behind them follows.
        case lost(source: UInt32, count: Int)
    }

    private struct Early {
        let packet: MediaPacket
        let arrival: UInt64
        var sequence: UInt16 { packet.header.sequence }
    }

    private struct Source {
        let id: UInt32
        /// The sequence number that goes on next, and the newest one seen,
        /// which is never more than the window ahead of it.
        var next: UInt16
        var newest: UInt16
        /// What waits, in order. There is a hole in front of the first.
        var early: [Early] = []
        /// The arrival of the first packet behind that hole.
        var holeSince: UInt64 = 0
    }

    private let limits: ARDLimits
    private var sources: [Source] = []
    private(set) var packetsWaiting = 0
    private(set) var bytesWaiting = 0
    /// Packets that came twice or too late, and those of a source too many.
    private(set) var dropped = 0

    init(limits: ARDLimits = .standard) {
        self.limits = limits
    }

    /// When `expire` has something to do, if nothing arrives until then.
    var deadline: UInt64? {
        var first: UInt64?
        for source in sources where !source.early.isEmpty {
            let due = MediaOrder.later(source.holeSince, by: limits.latePacketWait)
            first = min(first ?? due, due)
        }
        return first
    }

    /// Whether packets of this source wait behind a hole: some are missing.
    func isWaiting(_ id: UInt32) -> Bool { sources.contains { $0.id == id && !$0.early.isEmpty } }

    mutating func receive(_ packet: MediaPacket, at arrival: UInt64, into items: inout [Item]) {
        let sequence = packet.header.sequence
        guard let index = sources.firstIndex(where: { $0.id == packet.header.source }) else {
            guard sources.count < limits.videoSources else {
                dropped += 1
                return
            }
            // The first packet heard is the first there is: nothing says
            // where a source began.
            sources.append(Source(id: packet.header.source, next: sequence &+ 1, newest: sequence))
            items.append(.packet(packet, arrival: arrival))
            return
        }
        let jump = packet.distance(from: sources[index].newest)
        if jump > limits.mediaPacketWindow {
            // Row 62. What waited is older than anything still worth having.
            // Counted in two steps, because the whole way can be longer than
            // the shorter way round.
            let missing = MediaOrder.distance(from: sources[index].next, to: sources[index].newest) + jump
            letGo(sources[index].early.count, of: index)
            items.append(.lost(source: sources[index].id, count: missing))
            items.append(.packet(packet, arrival: arrival))
            sources[index].next = sequence &+ 1
            sources[index].newest = sequence
            return
        }
        let ahead = MediaOrder.distance(from: sources[index].next, to: sequence)
        guard ahead >= 0 else {
            dropped += 1
            return
        }
        if MediaOrder.isAfter(sequence, sources[index].newest) { sources[index].newest = sequence }
        if ahead == 0 {
            items.append(.packet(packet, arrival: arrival))
            sources[index].next &+= 1
            passOn(index, into: &items)
        } else {
            wait(Early(packet: packet, arrival: arrival), index)
            // Row 61: a packet this far behind would not be taken any more.
            while !sources[index].early.isEmpty,
                  MediaOrder.distance(from: sources[index].next, to: sources[index].newest) > limits.mediaPacketWindow {
                giveUp(at: index, into: &items)
            }
            // Row 63.
            while packetsWaiting > limits.packetsWaiting || bytesWaiting > limits.packetBytesWaiting,
                  let oldest = sources.indices.filter({ !sources[$0].early.isEmpty })
                  .min(by: { sources[$0].holeSince < sources[$1].holeSince }) {
                giveUp(at: oldest, into: &items)
            }
        }
    }

    /// Gives up every hole whose time is over at `now`.
    mutating func expire(at now: UInt64, into items: inout [Item]) {
        for index in sources.indices {
            while !sources[index].early.isEmpty,
                  now >= MediaOrder.later(sources[index].holeSince, by: limits.latePacketWait) {
                giveUp(at: index, into: &items)
            }
        }
    }

    /// Gives up the first hole of a source before its time if packets with
    /// this time stamp wait behind it.
    mutating func giveUp(_ id: UInt32, for timeStamp: UInt32, into items: inout [Item]) -> Bool {
        guard let index = sources.firstIndex(where: { $0.id == id }),
              sources[index].early.contains(where: { $0.packet.header.timeStamp == timeStamp }) else { return false }
        giveUp(at: index, into: &items)
        return true
    }

    /// Forgets a source and what waits of it. If it speaks again, it is a
    /// new one.
    mutating func forget(_ id: UInt32) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        letGo(sources[index].early.count, of: index)
        sources.remove(at: index)
    }

    // MARK: Work

    /// Nearly always the last in its row, so the place is looked for from
    /// the end.
    private mutating func wait(_ early: Early, _ index: Int) {
        var place = sources[index].early.count
        while place > 0, !MediaOrder.isAfter(early.sequence, sources[index].early[place - 1].sequence) {
            guard sources[index].early[place - 1].sequence != early.sequence else {
                dropped += 1
                return
            }
            place -= 1
        }
        let since = sources[index].early.isEmpty ? early.arrival : min(sources[index].holeSince, early.arrival)
        sources[index].holeSince = since
        sources[index].early.insert(early, at: place)
        packetsWaiting += 1
        bytesWaiting += early.packet.bytes.count
    }

    private mutating func giveUp(at index: Int, into items: inout [Item]) {
        let first = sources[index].early[0].sequence
        items.append(.lost(source: sources[index].id,
                           count: MediaOrder.distance(from: sources[index].next, to: first)))
        sources[index].next = first
        passOn(index, into: &items)
    }

    /// Passes on what waits up to the next hole.
    private mutating func passOn(_ index: Int, into items: inout [Item]) {
        var count = 0
        for early in sources[index].early {
            guard early.sequence == sources[index].next else { break }
            items.append(.packet(early.packet, arrival: early.arrival))
            sources[index].next &+= 1
            count += 1
        }
        guard count > 0 else { return }
        letGo(count, of: index)
        // The next hole has been known since the first of the packets that
        // are left.
        sources[index].holeSince = sources[index].early.map(\.arrival).min() ?? 0
    }

    private mutating func letGo(_ count: Int, of index: Int) {
        packetsWaiting -= count
        bytesWaiting -= sources[index].early.prefix(count).reduce(0) { $0 + $1.packet.bytes.count }
        sources[index].early.removeFirst(count)
    }
}
