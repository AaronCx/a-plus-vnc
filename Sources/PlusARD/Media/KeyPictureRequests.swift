import Foundation

/// When the Mac is asked for a key picture, and in which form
/// (docs/protocol/ard.md 26.3, items 3 and 7).
///
/// Whether one is needed is the caller's to know. This keeps the pace, and
/// tells a request that brought nothing from one whose answer is on its way.
/// It has no clock: every time is the caller's, in nanoseconds.
struct KeyPictureRequests {
    private let limits: ARDLimits
    /// The last request, whatever it was for, and the source it named.
    private var last: UInt64?
    private var asked: UInt32?
    /// When it has left, as far as the line tells: later, if it went out in a
    /// silence.
    private var left: UInt64?
    /// The first one since a key picture came.
    private var first: UInt64?
    /// The last packet of a key picture that came since the last request,
    /// asked for or not.
    private var part: UInt64?
    /// Something was lost behind the beginning of that picture.
    private var isDamaged = false
    /// The number of the second form: the same for a request that is
    /// repeated, another one once an answer has come (RFC 5104, 4.3.1.1).
    private var number: UInt8 = 0
    private var isNumberUsed = false
    /// What the caller knows of both flows. It keeps it up to date.
    var line: MediaLine {
        // Once only: a silence that begins with the packet that ended the one it
        // went out in does not hold it back again.
        didSet { if let last, left == last { left = line.departure(of: last) } }
    }

    init(limits: ARDLimits) {
        self.limits = limits
        line = MediaLine(limits: limits)
    }

    /// When the next one may go to this source, if one is needed. `isCutOff`:
    /// the network is gone, and whatever goes out may be the first to find the
    /// Mac again (26.3, item 11), so nothing waits for the line.
    func due(for source: UInt32, isCutOff: Bool = false) -> UInt64 {
        var due: UInt64 = 0
        if let last, let left {
            // Rows 84 and 92.
            let isRepeated = first != nil && source == asked && !isDamaged
            due = isRepeated ? answerEnd(last, MediaOrder.later(left, by: limits.keyRequestRepeat), isCutOff)
                : MediaOrder.later(last, by: limits.keyRequestSpacing)
        }
        // A key picture that is coming in is waited for, as long as it is.
        if let part, !isDamaged {
            due = max(due, answerEnd(part, MediaOrder.later(part, by: limits.silentLineWait), isCutOff))
        }
        return due
    }

    /// When the wait for an answer is over that began at `begin` and has its end
    /// at `end`. In a silence of the line it is late with all the rest, and
    /// another one would only make the next heap larger.
    private func answerEnd(_ begin: UInt64, _ end: UInt64, _ isCutOff: Bool) -> UInt64 {
        isCutOff ? end : line.end(end, latest: MediaOrder.later(begin, by: limits.unfinishedWait))
    }

    /// The request that goes now.
    mutating func next(for source: UInt32, at now: UInt64) -> ReportPackets.Request {
        let first = first ?? now
        self.first = first
        if part != nil { closeNumber() }
        last = now
        left = now
        asked = source
        part = nil
        isDamaged = false
        guard now >= MediaOrder.later(first, by: limits.keyRequestFormWait) else { return .pictureLost(source: source) }
        isNumberUsed = true
        return .keyPicture(source: source, request: number)
    }

    /// A packet of a key picture has come.
    mutating func partCame(at arrival: UInt64) { part = max(part ?? 0, arrival) }

    /// Something is lost. If it is a part of the key picture that is coming
    /// in, the wait for the rest is pointless. That strips came before their
    /// key strip says nothing about it.
    mutating func lossCame(_ loss: VideoLoss) {
        if part != nil, loss != .noKeyPicture { isDamaged = true }
    }

    /// A whole key strip is here: whatever is needed from now on is needed
    /// anew. Its picture's other strips can still be on their way, and until
    /// they are here a hole from before it looks like one in it.
    mutating func keyPictureCame() {
        closeNumber()
        first = nil
        isDamaged = false
    }

    private mutating func closeNumber() {
        if isNumberUsed { number &+= 1 }
        isNumberUsed = false
    }
}

/// Finds the one loss that shows nowhere in the packets that come: all of the
/// last picture before the screen stands still (docs/protocol/ard.md 23.3, at
/// the end).
///
/// The Mac's reports count the packets of the source they come from. That
/// count less the highest sequence number is the same in every report, and
/// more when the last packets in front of the report did not come. Whether
/// they are only late is known when the line has been silent for a while; and
/// when another packet comes first, the sequence numbers say what is missing.
struct TailLoss {
    /// What a report said, against what had come by then.
    private struct Sample: Equatable {
        var difference: UInt32
        var highest: UInt32
    }

    private struct Doubt {
        let source: UInt32
        /// The packets the report has counted.
        let packets: UInt32
        /// Nil when nothing of its source has come.
        let sample: Sample?
        let due: UInt64
    }

    private let limits: ARDLimits
    /// The difference when nothing is missing at the end, as far as it is
    /// known to be more than what follows from the first packet that came: then
    /// others were sent before that one.
    private var usual: UInt32?
    /// A report in a silence has said that nothing was missing. What speaks
    /// for a larger difference after that contradicts it.
    private var isConfirmed = false
    /// The loss that was told last.
    private var told: Doubt?
    private var doubt: Doubt?

    init(limits: ARDLimits) { self.limits = limits }

    var deadline: UInt64? { doubt?.due }

    /// `numbers`: what has come of the report's source, the last of it at
    /// `lastArrival`.
    mutating func take(_ report: SenderReport, _ numbers: Reception.Numbers?, lastArrival: UInt64?, at now: UInt64) {
        doubt = nil
        guard report.packets > 0 else { return }
        let due = MediaOrder.later(now, by: limits.silentLineWait)
        guard let numbers else {
            doubt = Doubt(source: report.source, packets: report.packets, sample: nil, due: due)
            return
        }
        // As if the lowest number that came was the first one sent. It cannot
        // be less than that.
        let least = 1 &- numbers.lowest
        if let before = told, before.sample == nil, before.source == report.source {
            // What was counted when nothing had come was sent before it.
            usual = least &+ before.packets
            told = nil
        }
        let sample = Sample(difference: report.packets &- numbers.highest, highest: numbers.highest)
        let expected = usual.map { Self.isMore($0, least) ? $0 : least } ?? least
        guard Self.isMore(sample.difference, expected) else {
            // Among packets, some may have overtaken it, and it says too
            // little.
            if MediaOrder.later(lastArrival ?? 0, by: limits.latePacketWait) <= now {
                usual = sample.difference
                isConfirmed = true
            }
            return
        }
        // Told, and nothing new since.
        if let told = told?.sample, told.highest == sample.highest, !Self.isMore(sample.difference, told.difference) {
            return
        }
        doubt = Doubt(source: report.source, packets: report.packets, sample: sample, due: due)
    }

    /// A packet of the picture has come. `numbers` has it already.
    mutating func heard(_ source: UInt32, _ numbers: Reception.Numbers?) {
        guard let numbers else { return }
        if let doubt, doubt.source == source, numbers.highest != doubt.sample?.highest { self.doubt = nil }
        // The very next one: nothing had been missing in front of it, or it is
        // so late that the report overtook it. That two reports in a row say the
        // same is no such sign, because each can lack as many.
        guard let told, told.source == source, let sample = told.sample, numbers.highest == sample.highest &+ 1 else {
            return
        }
        self.told = nil
        if !isConfirmed { usual = sample.difference }
        isConfirmed = false
    }

    /// Whether the wait is over, and the last packets are lost. Each loss is
    /// told once.
    mutating func expire(at now: UInt64) -> Bool {
        guard let doubt, now >= doubt.due else { return false }
        self.doubt = nil
        told = doubt
        return true
    }

    private static func isMore(_ one: UInt32, _ other: UInt32) -> Bool { Int32(bitPattern: one &- other) > 0 }
}
