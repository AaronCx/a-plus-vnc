import Foundation

/// Which strips a decoder has, so that behind a loss it goes on with those that
/// nothing is missing for (docs/protocol/ard.md 24.2 and 26.3, item 14).
///
/// All four places are one sequence for one decoder. In it each strip has a count
/// that is one higher than that of the strip before, like its decoding number, and
/// its head names the strips that it is made from by theirs. This keeps the counts
/// of those that a decoder still has, and whose own ones it had, back to a key
/// picture: never more than a head can name, and one (row 117).
///
/// Without a loss it only listens.
struct StripLedger {
    private let limits: ARDLimits
    /// The parameter sets that the decoder goes by, and what is in them.
    private var sets = ParameterSets()
    private var sequences: [Int: SequenceSet] = [:]
    private var pictures: [Int: PictureSet] = [:]
    /// The last strip whose head could be read. Nil while there is nothing to count
    /// from, before the first key picture and behind anything that empties the
    /// decoder: then no strip is known to be whole until the next one.
    private var last: (count: Int, number: UInt16)?
    /// The last one from which the decoder takes the higher bits of a count.
    private var anchor = 0
    private(set) var counts: Set<Int> = []
    /// The places whose newest strip was held back.
    private(set) var heldBack: Set<Int> = []

    init(limits: ARDLimits) {
        self.limits = limits
    }

    /// The next strip in decoding order. `isGiven`: the decoder gets it in any
    /// case. Returns whether it has all that the strip is made from; then it gets
    /// it behind a loss too.
    mutating func take(_ strip: VideoStrip, isGiven: Bool) -> Bool {
        let isWhole = enter(strip, isGiven: isGiven)
        if isGiven || isWhole { heldBack.remove(strip.place) } else { heldBack.insert(strip.place) }
        return isWhole
    }

    /// The decoder has nothing any more that could be continued.
    mutating func forget() {
        last = nil
        counts = []
    }

    private mutating func enter(_ strip: VideoStrip, isGiven: Bool) -> Bool {
        guard let unit = strip.units.first(where: \.isPicture) else { return false }
        var new = sets
        if new.take(strip.units.filter(\.isParameterSet).map(\.bytes), limits: limits) {
            // Another description: what is made from strips of the old one is not
            // whole, and the decoder does not see it if it does not get the strip.
            if !unit.isKey || !isGiven { forget() }
            guard isGiven else { return false }
            sets = new
            read()
        }
        let head = try? StripHead(unit.bytes, limits: limits) { id in
            pictures[id].flatMap { picture in sequences[picture.sequence].map { (picture, $0) } }
        }
        guard !unit.isKey else {
            // Behind a loss too it needs nothing. But the first one is the first
            // strip's to send, and nothing goes in front of it.
            let isWhole = head != nil && (isGiven || last != nil)
            forget()
            guard let head, isWhole else { return false }
            (last, anchor, counts) = ((head.count, unit.number), head.count, [head.count])
            return true
        }
        guard let head, let last else { return false }

        // The decoding number says how many strips are missing in between. If the
        // count says anything else, a key picture was among them, and what its head
        // names are strips behind that one.
        let step = Int(Int16(bitPattern: unit.number &- last.number))
        let count = last.count + step
        let round = 1 << head.countBits
        guard step > 0, count & (round - 1) == head.count else {
            forget()
            return false
        }
        self.last = (count, unit.number)
        // What a head does not name no later one names either (8.3.2).
        var named: Set<Int> = []
        var isWhole = true
        for reference in head.references {
            let other = count + reference.away
            if counts.contains(other) { named.insert(other) } else if reference.isUsed { isWhole = false }
        }
        counts = named
        // The decoder has seen none of those that are missing. Behind too many of
        // them it takes the count for another one.
        if count - anchor > round / 2 { isWhole = false }
        if isWhole { counts.insert(count) }
        if head.isAnchor, isWhole || isGiven { anchor = count }
        return isWhole
    }

    private mutating func read() {
        (sequences, pictures) = ([:], [:])
        for unit in sets.whole ?? [] {
            switch VideoUnit.type(unit[0]) {
            case 33: if let set = try? SequenceSet(unit) { sequences[set.id] = set }
            case 34: if let set = try? PictureSet(unit) { pictures[set.id] = set }
            default: break
            }
        }
    }
}
