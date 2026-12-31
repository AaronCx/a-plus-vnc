/// When the picture's limit is lowered, because the network loses what the Mac
/// sends (docs/protocol/ard.md 26.4 and 32.4, rows 114 and 115).
///
/// The Mac does not slow down by itself, so one more offer with a lower limit is
/// made, once in a connection, and none that raises it again. It goes by lost
/// packets alone. Lateness and silences are no sign: a good wireless network
/// has them too.
struct PictureRate {
    private let limits: ARDLimits
    /// The count of a second ago.
    private var lostBefore = 0
    /// Of each of the last seconds, the newest at the end: whether so much was
    /// lost in it.
    private var crowded: [Bool] = []
    private var secondsToSettle: Int
    /// The lower limit has been asked for, here or in a connection before. There
    /// is no third one.
    private var isLow: Bool

    init(limits: ARDLimits, isLow: Bool = false) {
        self.limits = limits
        self.isLow = isLow
        secondsToSettle = limits.rateSecondsToSettle
    }

    /// Another video begins, and its first seconds do not count: what was lost
    /// in the change says nothing.
    mutating func videoBegan() { secondsToSettle = limits.rateSecondsToSettle }

    /// Once a second, with all packets lost since the start: true when the lower
    /// limit has to be asked for now. `isShown`: false while there is no video on
    /// the screen, or the next one is waited for; such a second does not count.
    mutating func second(packetsLost: Int, isShown: Bool) -> Bool {
        // A packet that comes late after all is taken off the count again.
        let lost = max(0, packetsLost - lostBefore)
        lostBefore = packetsLost
        let counts = isShown && secondsToSettle == 0
        if isShown, !counts { secondsToSettle -= 1 }
        crowded = (crowded + [counts && lost >= limits.crowdedSecondPackets]).suffix(limits.crowdedSecondsWatched)
        guard !isLow, crowded.count(where: { $0 }) >= limits.crowdedSeconds else { return false }
        isLow = true
        return true
    }
}
