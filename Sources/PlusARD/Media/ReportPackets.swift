import Foundation

/// What a receiver report says about one source (docs/protocol/ard.md
/// 26.2).
struct ReceptionBlock: Equatable, Sendable {
    var source: UInt32
    /// Lost since the last report, in 256ths of what was expected.
    var lostShare: UInt8
    /// Lost in all, below zero when packets came twice. Written with 3
    /// bytes, it stops at their limits.
    var lost: Int
    /// The highest sequence number, and in the upper half how often the
    /// numbers began anew.
    var highest: UInt32
    var jitter: UInt32
    /// `SenderReport.middleTime` of the last one, or 0.
    var lastSenderReport: UInt32
    /// The time since then, in 65,536ths of a second.
    var sinceSenderReport: UInt32
}

/// A sender report of the Mac's: what our next report has to name, and the
/// counts the loss can be compared with (26.2).
struct SenderReport: Equatable, Sendable {
    var source: UInt32
    /// The middle 4 of its 8 bytes of clock time.
    var middleTime: UInt32
    var timeStamp: UInt32
    var packets: UInt32
    var contentBytes: UInt32
    /// The source its first block is about, if it has one: us (26.5).
    var about: UInt32?
}

/// The report packets of a flow (26.2), before their protection. Type 192,
/// Apple's own request for a key picture, is not here: its layout is not in
/// the notes yet (36.3).
enum ReportPackets {
    /// A request that goes behind a report.
    enum Request: Equatable, Sendable {
        case pictureLost(source: UInt32)
        /// `request` rises by one with every new request, and stays for a
        /// repeated one.
        case keyPicture(source: UInt32, request: UInt8)
    }

    /// Types of the standards (26.2).
    private enum Kind {
        static let sender: UInt8 = 200
        static let receiver: UInt8 = 201
        static let names: UInt8 = 202
        static let picture: UInt8 = 206
        /// The formats of type 206.
        static let pictureLost = 1
        static let keyPicture = 4
        /// The one item of the names we send: the name that stays.
        static let lastingName: UInt8 = 1
    }

    private static let headBytes = 4
    private static let blockBytes = 24
    /// The sender's identifier and what a sender report says of itself.
    private static let senderBytes = 24
    /// What 5 bits can count.
    static let blocksMaximum = 31

    // MARK: Ours

    /// One datagram: the report first, also when it has nothing to say, the
    /// name, then the request.
    static func datagram(from us: UInt32, name: [UInt8], blocks: [ReceptionBlock], asking: Request? = nil) -> [UInt8] {
        var bytes = receiverReport(from: us, blocks: blocks) + names(from: us, name: name)
        switch asking {
        case .pictureLost(let source): bytes += pictureLost(from: us, source: source)
        case .keyPicture(let source, let request): bytes += keyPicture(from: us, source: source, request: request)
        case nil: break
        }
        return bytes
    }

    static func receiverReport(from us: UInt32, blocks: [ReceptionBlock]) -> [UInt8] {
        let blocks = blocks.prefix(blocksMaximum)
        var body: [UInt8] = []
        ARDNumbers.append(us, to: &body)
        for block in blocks {
            ARDNumbers.append(block.source, to: &body)
            // The share's byte and the count's three, as one number.
            let lost = UInt32(truncatingIfNeeded: min(max(block.lost, -0x80_0000), 0x7f_ffff)) & 0xff_ffff
            ARDNumbers.append(UInt32(block.lostShare) << 24 | lost, to: &body)
            ARDNumbers.append(block.highest, to: &body)
            ARDNumbers.append(block.jitter, to: &body)
            ARDNumbers.append(block.lastSenderReport, to: &body)
            ARDNumbers.append(block.sinceSenderReport, to: &body)
        }
        return packet(Kind.receiver, count: blocks.count, body)
    }

    /// `name`: made up anew for each session, because the standard's own
    /// proposal, an account at a host, says who and where we are.
    static func names(from us: UInt32, name: [UInt8]) -> [UInt8] {
        let name = name.prefix(255)
        var body: [UInt8] = []
        ARDNumbers.append(us, to: &body)
        body += [Kind.lastingName, UInt8(name.count)] + name
        body += [UInt8](repeating: 0, count: 4 - body.count % 4)
        return packet(Kind.names, count: 1, body)
    }

    static func pictureLost(from us: UInt32, source: UInt32) -> [UInt8] {
        var body: [UInt8] = []
        ARDNumbers.append(us, to: &body)
        ARDNumbers.append(source, to: &body)
        return packet(Kind.picture, count: Kind.pictureLost, body)
    }

    static func keyPicture(from us: UInt32, source: UInt32, request: UInt8) -> [UInt8] {
        var body: [UInt8] = []
        ARDNumbers.append(us, to: &body)
        ARDNumbers.append(UInt32(0), to: &body)
        ARDNumbers.append(source, to: &body)
        body += [request, 0, 0, 0]
        return packet(Kind.picture, count: Kind.keyPicture, body)
    }

    /// `body` is a whole number of 4-byte words, so their count is the
    /// length field: it leaves out the head's own word.
    private static func packet(_ kind: UInt8, count: Int, _ body: [UInt8]) -> [UInt8] {
        var bytes = [ARDNumbers.MediaType.version << 6 | UInt8(count), kind]
        ARDNumbers.append(UInt16(body.count / 4), to: &bytes)
        return bytes + body
    }

    // MARK: The Mac's

    /// The sender reports of an opened datagram, in their order; every other
    /// packet in it is passed over. Nil when one count or length in it is
    /// wrong: then none of it is believed (row 73).
    static func senderReports(_ raw: UnsafeRawBufferPointer, limits: ARDLimits) -> [SenderReport]? {
        guard raw.count >= headBytes, raw.count <= limits.reportBytes else { return nil }
        var found: [SenderReport] = []
        var blocks = 0
        var start = 0
        while start < raw.count {
            guard raw.count - start >= headBytes, raw[start] >> 6 == ARDNumbers.MediaType.version,
                  ARDNumbers.MediaType.isReport(raw[start + 1]) else { return nil }
            let length = headBytes + 4 * LayoutReader.u16(raw, start + 2)
            guard length <= raw.count - start else { return nil }
            var room = length - headBytes
            if raw[start] & 0x20 != 0 {
                // Only the last packet may have padding.
                guard start + length == raw.count else { return nil }
                let padding = Int(raw[raw.count - 1])
                guard padding > 0, padding % 4 == 0, padding <= room else { return nil }
                room -= padding
            }
            let kind = raw[start + 1]
            if kind == Kind.sender || kind == Kind.receiver {
                let count = Int(raw[start] & 0x1f)
                blocks += count
                let fixed = kind == Kind.sender ? senderBytes : 4
                guard blocks <= limits.reportBlocks, room >= fixed + blockBytes * count else { return nil }
            }
            if kind == Kind.sender {
                let at = start + headBytes
                found.append(SenderReport(source: LayoutReader.u32(raw, at), middleTime: LayoutReader.u32(raw, at + 6),
                                          timeStamp: LayoutReader.u32(raw, at + 12),
                                          packets: LayoutReader.u32(raw, at + 16),
                                          contentBytes: LayoutReader.u32(raw, at + 20),
                                          about: raw[start] & 0x1f > 0 ? LayoutReader.u32(raw, at + 24) : nil))
            }
            start += length
        }
        return found
    }
}

/// What has been received of each source, for our reports (26.2). It counts
/// packets that have passed their check, in the order they arrived, and has
/// no clock: every time is the caller's, in nanoseconds.
struct Reception {
    private struct Source {
        let id: UInt32
        var highest: UInt32
        let first: UInt32
        /// Below `first` when one that was sent before it came after it.
        var lowest: UInt32
        var received = 0
        var jitter = 0.0
        var lastArrival: UInt64
        var lastTimeStamp: UInt32
        var senderReport: (middleTime: UInt32, arrival: UInt64)?
        /// At the last report.
        var expectedThen = 0
        var receivedThen = 0

        var expected: Int { Int(highest) - Int(first) + 1 }
        /// Not below zero, unlike the count in the report.
        var leftOut: Int { max(0, Int(highest) - Int(lowest) + 1 - received) }
    }

    /// The time stamp's units in a second.
    private let clockRate: Double
    private let sourceMaximum: Int
    /// In those units: what is further off its time than this is not late.
    private let jump: Double
    /// In the order they were first heard.
    private var sources: [Source] = []
    /// Of sources that made room for others.
    private var lostBefore = 0

    /// Packets that did not come, all sources together: the numbers left out
    /// between those that did.
    var lost: Int { sources.reduce(lostBefore) { $0 + $1.leftOut } }

    /// The lowest and the highest sequence number of one source, in one count
    /// that does not begin anew.
    struct Numbers: Equatable {
        var lowest: UInt32
        var highest: UInt32
    }

    func numbers(of source: UInt32) -> Numbers? {
        sources.first { $0.id == source }.map { Numbers(lowest: $0.lowest, highest: $0.highest) }
    }

    func lastArrival(of source: UInt32) -> UInt64? { sources.first { $0.id == source }?.lastArrival }

    /// In milliseconds.
    func jitter(of source: UInt32) -> Double {
        (sources.first { $0.id == source }?.jitter ?? 0) / clockRate * 1_000
    }

    init(clockRate: Double = ARDNumbers.MediaType.pictureClock, limits: ARDLimits = .standard) {
        self.clockRate = clockRate
        sourceMaximum = limits.videoSources
        jump = Self.seconds(from: 0, to: limits.unfinishedWait) * clockRate
    }

    mutating func count(_ packet: MediaPacket, at arrival: UInt64) {
        let header = packet.header
        guard let index = sources.firstIndex(where: { $0.id == header.source }) else {
            // Row 58: the one that has been silent for longest makes room.
            if sources.count >= sourceMaximum,
               let oldest = sources.indices.min(by: { sources[$0].lastArrival < sources[$1].lastArrival }) {
                lostBefore += sources[oldest].leftOut
                sources.remove(at: oldest)
            }
            // One round ahead, so that a packet from before the first one
            // does not go below zero.
            let number = 0x1_0000 | UInt32(header.sequence)
            sources.append(Source(id: header.source, highest: number, first: number, lowest: number, received: 1,
                                  lastArrival: arrival, lastTimeStamp: header.timeStamp))
            return
        }
        sources[index].received += 1
        let ahead = packet.distance(from: UInt16(truncatingIfNeeded: sources[index].highest))
        if ahead > 0 {
            sources[index].highest &+= UInt32(truncatingIfNeeded: ahead)
        } else {
            sources[index].lowest = min(sources[index].lowest, sources[index].highest &- UInt32(truncatingIfNeeded: -ahead))
        }
        let apart = Self.seconds(from: sources[index].lastArrival, to: arrival) * clockRate
        let meant = Double(Int32(bitPattern: header.timeStamp &- sources[index].lastTimeStamp))
        let off = abs(apart - meant)
        // Time stamps that began anew say nothing about the network, and the
        // mean would be theirs for hundreds of packets (26.2).
        sources[index].jitter = off > jump ? 0 : sources[index].jitter + (off - sources[index].jitter) / 16
        sources[index].lastArrival = arrival
        sources[index].lastTimeStamp = header.timeStamp
    }

    /// A report of a source nothing else is known of is not kept.
    mutating func count(_ report: SenderReport, at arrival: UInt64) {
        guard let index = sources.firstIndex(where: { $0.id == report.source }) else { return }
        sources[index].senderReport = (report.middleTime, arrival)
    }

    /// One block for each source that sent something since the last call.
    mutating func blocks(at now: UInt64) -> [ReceptionBlock] {
        var blocks: [ReceptionBlock] = []
        for index in sources.indices where sources[index].received > sources[index].receivedThen {
            let source = sources[index]
            let expected = source.expected - source.expectedThen
            let lost = expected - (source.received - source.receivedThen)
            sources[index].expectedThen = source.expected
            sources[index].receivedThen = source.received
            var since: UInt32 = 0
            if let report = source.senderReport {
                since = UInt32(clamping: Int64(max(0, Self.seconds(from: report.arrival, to: now)) * 65_536))
            }
            blocks.append(ReceptionBlock(
                source: source.id, lostShare: lost > 0 ? UInt8(min(255, lost * 256 / expected)) : 0,
                lost: source.expected - source.received, highest: source.highest &- 0x1_0000,
                jitter: UInt32(min(source.jitter, Double(UInt32.max))),
                lastSenderReport: source.senderReport?.middleTime ?? 0, sinceSenderReport: since))
        }
        return blocks
    }

    /// Below zero when the clock went back.
    private static func seconds(from start: UInt64, to end: UInt64) -> Double {
        (end >= start ? Double(end - start) : -Double(start - end)) / 1_000_000_000
    }
}
