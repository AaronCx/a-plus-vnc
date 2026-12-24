/// Whether anything at all comes from the Mac (docs/protocol/ard.md 23.3, item
/// 9, and 33.17).
///
/// A Mac sends a packet of the sound every 10 milliseconds, also of silence
/// (28.1). When neither these nor the picture's come, the line has fallen
/// silent, and what is missing is late with all the rest: it says nothing about
/// a loss. So a wait whose end falls into such a silence goes on until the line
/// speaks again, and what was on its way then has the time of a late packet to
/// get here.
///
/// Without the sound nobody knows that, and each wait ends when it ends.
///
/// It has no clock: every time is a packet's arrival, or the caller's.
struct MediaLine: Sendable {
    private let limits: ARDLimits
    /// The last packet of either flow, and the last one of the sound. At the
    /// start nobody knows whether there is any, and it counts as there.
    private var last: UInt64?
    private var lastSound: UInt64 = 0
    /// The last silence, and its end.
    private var silence: Range<UInt64>?
    /// The longest time between two packets, for the owner's overlay.
    private var longest: UInt64 = 0

    init(limits: ARDLimits) { self.limits = limits }

    /// A valid packet has come, on either flow and of any kind. `isSound`: it is
    /// one of the sound's, and no report.
    ///
    /// Of two flows that are read one after the other, the first one's packets
    /// can make a silence that the second one's fill. That puts off a wait by
    /// the time of a late packet at the most, and a second request for the same
    /// loss by as long as the client did not read.
    mutating func heard(isSound: Bool, at arrival: UInt64) {
        let before = last
        let hadSound = before.map(isWitness) ?? false
        if isSound || before == nil { lastSound = max(lastSound, arrival) }
        last = max(before ?? 0, arrival)
        if let before, arrival > before { longest = max(longest, arrival - before) }
        if let before, hadSound, arrival > quiet(before) { silence = before..<arrival }
    }

    /// When a wait is over that has its end at `due`, but in no case later than
    /// `latest`. While the line is silent only that one is left.
    func end(_ due: UInt64, latest: UInt64) -> UInt64 {
        guard let last else { return min(due, latest) }
        if due > quiet(last), isWitness(last) { return latest }
        if let silence, due > quiet(silence.lowerBound), due < quiet(silence.upperBound) {
            return min(quiet(silence.upperBound), latest)
        }
        return min(due, latest)
    }

    /// When what was sent at this time has left. A silence holds back what goes
    /// out like what comes, and a Mac that is busy answers no sooner either. In
    /// one that is longer than any wait the network was gone, and what was sent
    /// is lost.
    func departure(of sent: UInt64) -> UInt64 {
        guard let silence, silence.contains(sent),
              silence.upperBound <= MediaOrder.later(silence.lowerBound, by: limits.unfinishedWait) else { return sent }
        return silence.upperBound
    }

    /// The longest time without a packet since this was last asked, the one that
    /// goes on at `now` included, however long ago it began.
    mutating func takeLongest(at now: UInt64) -> UInt64 {
        defer { longest = 0 }
        guard let last, now > last else { return longest }
        return max(longest, now - last)
    }

    /// So long behind a packet the next one is late.
    private func quiet(_ arrival: UInt64) -> UInt64 { MediaOrder.later(arrival, by: limits.latePacketWait) }

    /// Whether there was sound up to this packet.
    private func isWitness(_ arrival: UInt64) -> Bool {
        MediaOrder.later(lastSound, by: limits.silentLineWait) >= arrival
    }
}
