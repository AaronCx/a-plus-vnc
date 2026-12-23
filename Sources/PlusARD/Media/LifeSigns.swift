/// What the main connection says about the network while nothing comes on the
/// two flows (docs/protocol/ard.md 29.4). A Mac gives a sign of life there
/// every 2 to 2.4 seconds for as long as it sends video. If two have come since
/// the flows fell silent, only the video is blocked; if none comes, the
/// network is gone, and the video behind it can go on when it is back.
///
/// Why two: one can have been under way when the network went. When it is back,
/// TCP hands over in one moment all that the Mac has said meanwhile, perhaps
/// before the first packet of the video. So what comes together counts once,
/// and behind the second sign the video has a moment more.
///
/// It has no clock: every time is the caller's, in nanoseconds.
struct LifeSigns {
    private let limits: ARDLimits
    /// A sign has come while there was video, so this Mac gives them.
    private(set) var isKnown = false
    /// When the second one since the last packet of the video came.
    private(set) var provedAt: UInt64?
    /// Those since that packet.
    private var count = 0
    /// The last one that counted. Before there is one: the first packet,
    /// because the answer to the offer can come right behind it.
    private var last: UInt64?
    /// The first and the last valid packet.
    private var media: ClosedRange<UInt64>?

    init(limits: ARDLimits) { self.limits = limits }

    /// Whether the main connection's silence says something, now that the flows
    /// are silent. That of a Mac which gives no signs does not, and it is taken
    /// for one when there was video for long enough and none has come.
    var areExpected: Bool {
        isKnown || media.map { $0.upperBound - $0.lowerBound < limits.firstLifeSignsWait } ?? false
    }

    /// A valid packet has come on one of the flows.
    mutating func mediaCame(at now: UInt64) {
        last = last ?? now
        media = min(media?.lowerBound ?? now, now)...now
        count = 0
        provedAt = nil
    }

    /// Another offer leaves. The signs before it, when no video was due, say
    /// nothing about a silence behind it.
    mutating func offerLeaves() {
        count = 0
        provedAt = nil
    }

    /// Something has come on the main connection. Returns whether it counts.
    mutating func came(at now: UInt64) -> Bool {
        guard let last, now >= MediaOrder.later(last, by: limits.lifeSignSpacing) else { return false }
        self.last = now
        isKnown = true
        count += 1
        if count == 2 { provedAt = now }
        return true
    }
}

/// Whether the Mac has just been away: for `limits.lull` nothing was heard of
/// it, neither video nor a word on the main connection, up to now or to a moment
/// ago, whether the network was gone or this client did not run. If the main
/// connection ends then, that is nobody's wish (docs/protocol/ard.md 29.5). A
/// display that sleeps can leave a Mac without video, and it is there all the
/// same.
///
/// Its clock has to go on while the device sleeps.
struct MediaLull {
    private let wait: UInt64
    private var last: UInt64?
    /// When the last one was over.
    private var end: UInt64?

    init(limits: ARDLimits) { wait = limits.lull }

    /// A valid packet has come on one of the flows.
    mutating func mediaCame(at now: UInt64) {
        if let last, now >= MediaOrder.later(last, by: wait) { end = now }
        last = now
    }

    /// Something has come on the main connection. It counts from the first
    /// packet of the video on.
    mutating func macSpoke(at now: UInt64) {
        if last != nil { mediaCame(at: now) }
    }

    func isRecent(at now: UInt64) -> Bool {
        guard let last else { return false }
        return now >= MediaOrder.later(last, by: wait) || end.map { now < MediaOrder.later($0, by: wait) } ?? false
    }
}
