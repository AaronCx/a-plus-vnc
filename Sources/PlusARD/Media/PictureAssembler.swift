import Foundation

/// One strip of one picture, whole: what a decoder takes at a time.
struct VideoStrip: Equatable, Sendable {
    /// 0 is the top strip.
    var place: Int
    var source: UInt32
    var timeStamp: UInt32
    /// In decoding order; the parameter sets among them.
    var units: [VideoUnit]
    /// The strip that begins a key picture. Nothing before it is needed.
    var isKey: Bool
    /// Something in front of it, back to the last key strip, did not come,
    /// so the decoder may fail or show damage.
    var followsLoss: Bool
    /// Of its packets; the caller's clock.
    var firstArrival: UInt64
    var lastArrival: UInt64
}

/// No strip of this picture follows any more.
struct VideoPictureEnd: Equatable, Sendable {
    var timeStamp: UInt32
    /// All four strips were given out, and nothing they depend on is
    /// missing.
    var isWhole: Bool
    /// The places that the Mac left out (24.2), when nothing was lost: the rows
    /// there stay as they are, and what follows does not need those strips.
    var leftOut: [Int]
    /// Some of the rows are older than row 113 allows.
    var hasOldRows = false
    /// Behind a loss: the places whose newest strip was lost, in this picture or
    /// in one before it. Nil: nothing is missing.
    var lost: [Int]?
    var firstArrival: UInt64
    var lastArrival: UInt64
}

/// Why a key picture is needed (docs/protocol/ard.md 26.3, item 2).
enum VideoLoss: Equatable, Sendable {
    /// So many packets of one source did not come.
    case packets(Int)
    /// A payload that cannot be read.
    case refused(VideoUnitRefusal)
    /// More than rows 64 and 65 allow.
    case tooLarge
    /// The beginning or the end of a strip did not come, or its time was over
    /// before anything of it had.
    case unfinished
    /// A whole strip did not come, and it is not known that the Mac left it out
    /// (24.2): its source has gone on behind a hole, or was not heard before, or
    /// the strip came and had no place. Or the Mac left the same strip out of
    /// too many pictures in a row (row 113), and nothing is lost.
    case absent
    /// Strips came that belong to no picture here: the stream did not begin
    /// with a key picture, new sources came without one, or the time stamps
    /// went back.
    case noKeyPicture
}

enum VideoEvent: Equatable, Sendable {
    case strip(VideoStrip)
    case pictureEnd(VideoPictureEnd)
    /// Told for each loss. How often the Mac is asked is for the caller to
    /// limit (row 84), and `needsKeyPicture` says whether it still matters.
    case keyPictureNeeded(VideoLoss)
}

/// Makes strips and pictures of the packets of one set of keys (23.3): the
/// packets of each source in order, their units, the four strips of each
/// picture in decoding order, and its end; or it says that something is
/// lost.
///
/// It takes packets that have passed their check, and has no clock: the
/// caller says when a packet arrived, and calls `expire` when `deadline` has
/// come. A Mac can still send anything it likes, so whatever is kept is
/// bounded (32.4, rows 58 and 61 to 66).
///
/// No wait is without an end. A picture in front of another one has 50 ms
/// from the first packet of a later one, and the newest 200 ms from its own
/// last packet but never more than 2 s from its first; no packet moves a
/// first one to a later time. While nothing at all comes from the Mac, only
/// the 2 s end (`line`). And a key strip that is whole has a place wherever it
/// comes from: in its picture, or as a new beginning.
struct PictureAssembler {
    /// What is known of the packets in front of a strip.
    private enum Beginning {
        /// The packet before its first one has come as well.
        case seen
        /// Packets are missing there.
        case behindHole
        /// The source was not heard before.
        case unheard
    }

    private struct Strip {
        let source: UInt32
        let timeStamp: UInt32
        let beginning: Beginning
        /// The time stamp of the packet before its first one, if it has come.
        let previous: UInt32?
        var units: [VideoUnit] = []
        var bytes = 0
        var parameterSets = 0
        var hasPicture = false
        var isKey = false
        /// Something of it is missing: it is never given out.
        var isBroken = false
        var firstArrival: UInt64
        var lastArrival: UInt64

        var number: UInt16? { units.first(where: \.isPicture)?.number }
    }

    private struct Source {
        let id: UInt32
        var reader: VideoUnitReader
        /// The strip that is being put together.
        var open: Strip?
        /// What is in front of its next strip.
        var next: Beginning = .unheard
        /// The time stamp of its last packet, whatever became of it.
        var last: UInt32?
        /// It was waited for in vain in a picture, and has not spoken since.
        var isQuiet = false
        /// What it sends has no place in a picture, and only a key picture
        /// can give it one.
        var isAstray = false
        var lastArrival: UInt64
    }

    /// What a picture has from one source.
    private enum Part {
        case missing
        case open
        case whole(Strip)
        case given
        case lost
        /// The Mac did not send it (24.2): its source has gone on with a later
        /// picture, and no packet is missing in between. Or nothing says yet that
        /// one is; if so, the source's next strip will.
        case leftOut

        var isMissing: Bool { if case .missing = self { true } else { false } }
        var isLost: Bool { if case .lost = self { true } else { false } }
        var isGiven: Bool { if case .given = self { true } else { false } }
        var isLeftOut: Bool { if case .leftOut = self { true } else { false } }
    }

    private struct Picture {
        let timeStamp: UInt32
        /// By place.
        var parts = [Part](repeating: .missing, count: ARDNumbers.MediaType.strips)
        /// Packets in front of one of its strips are missing. That does not
        /// matter to a key picture.
        var followsHole = false
        /// The key strip is whole.
        var hasKey = false
        /// The arrival of the first packet of a later picture.
        var overtakenAt: UInt64?
        var firstArrival: UInt64
        var lastArrival: UInt64

        /// Something is missing here, whatever was before it.
        var isBroken: Bool { followsHole && !hasKey || parts.contains(where: \.isLost) }
    }

    private let limits: ARDLimits
    private var order: PacketOrder
    private var sources: [Source] = []
    /// The source of the top strip, which sends the key pictures (24.2);
    /// nil before the first of them.
    private var base: UInt32?
    /// Pictures whose end has not been told, in their order.
    private var pictures: [Picture] = []
    /// The time stamp of the last one that is over.
    private var over: UInt32 = 0
    /// The decoding number of the strip that was given out last.
    private var lastNumber: UInt16?
    /// Something before the front picture is missing.
    private var followsLoss = false
    /// The places whose newest strip was lost.
    private var lostPlaces: Set<Int> = []
    /// Row 113: how many pictures in a row the Mac left each place out of, and
    /// whether a key picture is to bring those rows. Nothing is lost then, and
    /// what comes meanwhile is given out.
    private var cut = [0, 0, 0, 0]
    private var needsRows = false
    /// Whole strips that have no place, but a key strip that is still on its
    /// way may give them one.
    private var strays: [Strip] = []
    /// What the caller knows of both flows. It keeps it up to date.
    var line: MediaLine

    init(limits: ARDLimits = .standard) {
        self.limits = limits
        order = PacketOrder(limits: limits)
        line = MediaLine(limits: limits)
    }

    // MARK: What the caller asks

    /// Whether a loss is known that no key picture behind it has made good, or
    /// rows are too old. It stays true until one is here, so whoever asks for
    /// one asks again as long as it is.
    var needsKeyPicture: Bool { followsKnownLoss || needsRows && !pictures.contains(where: \.hasKey) }

    /// The first of the two: nothing can be shown until a key picture is here.
    var followsKnownLoss: Bool {
        var isLost = followsLoss
        for picture in pictures { isLost = picture.isBroken || isLost && !picture.hasKey }
        return isLost || sources.contains {
            ($0.isAstray || $0.next == .behindHole && place($0.id) != nil) && !isAwaited($0.id)
        }
    }

    /// Whether a strip of this source is still to come for a key picture that
    /// is here. Then what was in front of it does not matter, and the wait for
    /// that picture says whether the strip is lost.
    private func isAwaited(_ id: UInt32) -> Bool {
        guard let place = place(id) else { return false }
        return pictures.contains { $0.hasKey && $0.parts[place].isMissing }
    }

    /// The source to ask for one: the first of the group (24.2). Before
    /// there is a group, and when new sources have come without a key
    /// picture, the lowest of those; the names of a new group may overlap
    /// the old ones, so it is looked for among all that still send.
    var firstSource: UInt32? {
        let others = sources.filter { place($0.id) == nil && (base == nil || $0.isAstray) }.map(\.id)
        guard var first = others.first else { return base }
        let newest = sources.map(\.lastArrival).max() ?? 0
        while sources.contains(where: {
            $0.id == first &- 1 && newest < MediaOrder.later($0.lastArrival, by: limits.silentLineWait)
        }) { first &-= 1 }
        return first
    }

    /// When `expire` has something to do, if nothing arrives until then.
    var deadline: UInt64? {
        var first = order.deadline ?? .max
        if let front = pictures.first { first = min(first, due(front)) }
        for strip in strays { first = min(first, silence(after: strip)) }
        for source in sources {
            if let open = source.open, isStray(open) { first = min(first, silence(after: open)) }
        }
        return first == .max ? nil : first
    }

    /// The content that waits here, for the limits and the statistics.
    var bytesHeld: Int { order.bytesWaiting + unfinishedBytes }

    /// Packets that came twice or too late (26.4).
    var packetsDropped: Int { order.dropped }

    mutating func receive(_ packet: MediaPacket, at arrival: UInt64) -> [VideoEvent] {
        // What is overdue goes first, so that the outcome does not depend on
        // how exactly the caller's timer works.
        var events = expire(at: arrival)
        // Heard now, also when the packet has to wait behind a hole: a source
        // of which something waits has not fallen silent.
        if let known = sources.firstIndex(where: { $0.id == packet.header.source }) {
            sources[known].lastArrival = max(sources[known].lastArrival, arrival)
        }
        makeRoom(for: packet.header.source, at: arrival)
        var items: [PacketOrder.Item] = []
        order.receive(packet, at: arrival, into: &items)
        work(&items, &events)
        // A picture that has come to the front with this packet may have
        // waited long enough already.
        events += expire(at: arrival)
        return stillTrue(events)
    }

    /// Gives up what has been waited for long enough at `now`.
    mutating func expire(at now: UInt64) -> [VideoEvent] {
        var events: [VideoEvent] = []
        var items: [PacketOrder.Item] = []
        // Each round ends a hole, a stray strip, or the front picture's wait
        // for a strip.
        while let deadline, now >= deadline {
            order.expire(at: now, into: &items)
            work(&items, &events)
            letStraysGo(at: now, &events)
            if let front = pictures.first, now >= due(front) {
                lapse(&items, &events)
                work(&items, &events)
            }
        }
        return stillTrue(events)
    }

    /// A loss is not told when a key picture that was here already has made
    /// it good.
    private func stillTrue(_ events: [VideoEvent]) -> [VideoEvent] {
        func isLoss(_ event: VideoEvent) -> Bool {
            if case .keyPictureNeeded = event { return true }
            return false
        }
        return events.contains(where: isLoss) && !needsKeyPicture ? events.filter { !isLoss($0) } : events
    }

    // MARK: Time

    /// When the wait for the rest of the front picture is over (23.3, items
    /// 5 and 6).
    private func due(_ picture: Picture) -> UInt64 {
        // Row 65: no more time.
        if pictures.count > limits.picturesUnfinished { return 0 }
        if let overtaken = picture.overtakenAt {
            // Row 113: a Mac may leave out the same strips for half a second.
            let lacksOnlyQuiet = picture.parts.indices.allSatisfy { place in
                switch picture.parts[place] {
                case .missing: isLeftOut(place, of: picture) && source(at: place)?.isQuiet == true
                case .open: false
                case .whole, .given, .lost, .leftOut: true
                }
            }
            return MediaOrder.later(overtaken, by: lacksOnlyQuiet ? limits.quietSourceWait : limits.latePacketWait)
        }
        return silence(picture.firstArrival, picture.lastArrival)
    }

    /// Whether nothing says that the picture's strip at this place, of which
    /// nothing is here, was lost: its source was heard before that picture and
    /// not since, and no packet of it waits behind a hole. Lost packets show
    /// when the source goes on.
    private func isLeftOut(_ place: Int, of picture: Picture) -> Bool {
        guard let source = source(at: place), source.next == .seen, let last = source.last,
              Self.isAfter(picture.timeStamp, last) else { return false }
        return !order.isWaiting(source.id)
    }

    private func source(at place: Int) -> Source? {
        base.flatMap { base in sources.first { $0.id == base &+ UInt32(place) } }
    }

    private func silence(after strip: Strip) -> UInt64 { silence(strip.firstArrival, strip.lastArrival) }

    /// When no packet has come for too long after a last one, though the line
    /// speaks; and packets that end nothing cannot put that off for good.
    private func silence(_ first: UInt64, _ last: UInt64) -> UInt64 {
        line.end(MediaOrder.later(last, by: limits.silentLineWait),
                 latest: MediaOrder.later(first, by: limits.unfinishedWait))
    }

    /// The time of the front picture is over.
    private mutating func lapse(_ items: inout [PacketOrder.Item], _ events: inout [VideoEvent]) {
        guard let picture = pictures.first, let base else { return }
        for place in picture.parts.indices {
            let id = base &+ UInt32(place)
            switch picture.parts[place] {
            case .whole, .given, .lost, .leftOut: continue
            // Its packets may be here, behind a hole that is not as old.
            case .missing, .open: if order.giveUp(id, for: picture.timeStamp, into: &items) { continue }
            }
            // Later pictures are here, and will show what was in front of them.
            if picture.overtakenAt != nil, picture.parts[place].isMissing, isLeftOut(place, of: picture),
               let index = sources.firstIndex(where: { $0.id == id }) {
                sources[index].isQuiet = true
                pictures[0].parts[place] = .leftOut
                continue
            }
            if let index = sources.firstIndex(where: { $0.id == id }), sources[index].open?.timeStamp == picture.timeStamp {
                breakOpen(index, .unfinished, &events)
            } else {
                events.append(.keyPictureNeeded(.unfinished))
            }
            pictures[0].parts[place] = .lost
        }
    }

    /// A strip without a place waits for a key strip, but not for long. If
    /// its source has said nothing since that has a place, a key picture is
    /// needed.
    private mutating func letStraysGo(at now: UInt64, _ events: inout [VideoEvent]) {
        for index in sources.indices {
            if let open = sources[index].open, isStray(open), now >= silence(after: open) {
                goAstray(index, &events)
                breakOpen(index, nil, &events)
            }
        }
        for strip in strays where now >= silence(after: strip) {
            if let index = sources.firstIndex(where: { $0.id == strip.source }) { goAstray(index, &events) }
        }
        strays = strays.filter { now < silence(after: $0) }
    }

    // MARK: Packets

    private mutating func work(_ items: inout [PacketOrder.Item], _ events: inout [VideoEvent]) {
        for item in items {
            switch item {
            case .lost(let id, let count): lost(count, of: id, &events)
            case .packet(let packet, let arrival): take(packet, at: arrival, &events)
            }
        }
        items.removeAll(keepingCapacity: true)
        settle(&events)
    }

    private mutating func lost(_ count: Int, of id: UInt32, _ events: inout [VideoEvent]) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        breakOpen(index, nil, &events)
        sources[index].next = .behindHole
        events.append(.keyPictureNeeded(.packets(count)))
    }

    private mutating func take(_ packet: MediaPacket, at arrival: UInt64, _ events: inout [VideoEvent]) {
        let header = packet.header
        // The marker ends a strip. Should it never have been set, the next
        // time stamp does.
        if let index = sources.firstIndex(where: { $0.id == header.source }),
           let open = sources[index].open, open.timeStamp != header.timeStamp {
            close(index, &events)
        }
        var index = sources.count
        if let known = sources.firstIndex(where: { $0.id == header.source }) {
            index = known
        } else {
            sources.append(Source(id: header.source, reader: VideoUnitReader(limits: limits), lastArrival: arrival))
        }
        packet.bytes.withUnsafeBytes { raw in
            let content = UnsafeRawBufferPointer(rebasing: raw[packet.content])
            guard VideoUnitReader.isVideo(content) else { return }
            begin(index, header, at: arrival, &events)
            read(content, index, &events)
        }
        sources[index].last = header.timeStamp
        // Parameter sets may have a marker of their own.
        if header.marker, let open = sources[index].open, open.hasPicture || open.isBroken { close(index, &events) }
    }

    /// The packet's place among the strips and pictures.
    private mutating func begin(_ index: Int, _ header: MediaPacketHeader, at arrival: UInt64,
                                _ events: inout [VideoEvent]) {
        if let open = sources[index].open {
            // Packets that waited behind a hole are older than the one that
            // filled it, and count for the time also when the strip is
            // broken.
            sources[index].open?.firstArrival = min(open.firstArrival, arrival)
            sources[index].open?.lastArrival = max(open.lastArrival, arrival)
            // What was lost in front of it is this strip's own.
            sources[index].next = .seen
            if place(open.source) != nil, let at = pictures.firstIndex(where: { $0.timeStamp == open.timeStamp }) {
                note(arrival, arrival, at)
            }
            return
        }
        let next = sources[index].next
        let strip = Strip(source: header.source, timeStamp: header.timeStamp, beginning: next,
                          previous: next == .seen ? sources[index].last : nil,
                          firstArrival: arrival, lastArrival: arrival)
        sources[index].next = .seen
        sources[index].isQuiet = false
        sources[index].open = strip
        guard enter(strip, as: .open, &events) else { return }
        // Strips of it that had no place cannot be given out any more, and
        // this one depends on them.
        if sources[index].isAstray || strays.contains(where: { $0.source == strip.source }), let spot = spot(of: strip) {
            if !needsKeyPicture { events.append(.keyPictureNeeded(.absent)) }
            pictures[spot.at].followsHole = true
            strays.removeAll { $0.source == strip.source }
        }
        sources[index].isAstray = false
    }

    /// Gives a strip its place in a picture, and a new picture its place
    /// among the others. False if there is none: its source is not of the
    /// group, or its time stamp does not lie behind what is over and what
    /// its source has sent before, or a later picture has begun to leave.
    private mutating func enter(_ strip: Strip, as part: Part, _ events: inout [VideoEvent]) -> Bool {
        guard let place = place(strip.source), Self.isAfter(strip.timeStamp, over), !pictures.contains(where: {
            (!$0.parts[place].isMissing || $0.parts.contains(where: \.isGiven) && strip.timeStamp != $0.timeStamp)
                && !Self.isAfter(strip.timeStamp, $0.timeStamp)
        }) else { return false }
        // The packets of a source are in order, so whatever it has gone past
        // will not come any more.
        let at: Int
        if let known = pictures.firstIndex(where: { $0.timeStamp == strip.timeStamp }) {
            at = known
        } else {
            at = pictures.firstIndex { Self.isAfter($0.timeStamp, strip.timeStamp) } ?? pictures.count
            var picture = Picture(timeStamp: strip.timeStamp, firstArrival: strip.firstArrival,
                                  lastArrival: strip.lastArrival)
            picture.overtakenAt = pictures[at...].map(\.firstArrival).min()
            for other in picture.parts.indices where pictures[at...].contains(where: { !$0.parts[other].isMissing }) {
                picture.parts[other] = .lost
                events.append(.keyPictureNeeded(.absent))
            }
            pictures.insert(picture, at: at)
        }
        pictures[at].parts[place] = part
        if strip.beginning == .behindHole { pictures[at].followsHole = true }
        note(strip.firstArrival, strip.lastArrival, at)
        for earlier in pictures[..<at].indices where pictures[earlier].parts[place].isMissing {
            // No packet is missing in front of this strip, and the one before
            // it is of a picture in front of that one: there never was any.
            if let previous = strip.previous, Self.isAfter(pictures[earlier].timeStamp, previous) {
                pictures[earlier].parts[place] = .leftOut
            } else {
                pictures[earlier].parts[place] = .lost
                events.append(.keyPictureNeeded(.absent))
            }
        }
        return true
    }

    /// Packets of a picture have arrived, and overtaken those in front.
    private mutating func note(_ first: UInt64, _ last: UInt64, _ at: Int) {
        pictures[at].firstArrival = min(pictures[at].firstArrival, first)
        pictures[at].lastArrival = max(pictures[at].lastArrival, last)
        for earlier in pictures[..<at].indices {
            pictures[earlier].overtakenAt = min(pictures[earlier].overtakenAt ?? .max, first)
        }
    }

    /// Adds the units of a payload to the open strip.
    private mutating func read(_ content: UnsafeRawBufferPointer, _ index: Int, _ events: inout [VideoEvent]) {
        guard let open = sources[index].open, !open.isBroken else { return }
        // Row 65, before anything is stored.
        guard open.bytes + sources[index].reader.openBytes + content.count
            <= limits.stripBytes + VideoUnitReader.headBytes else { return breakOpen(index, .tooLarge, &events) }
        if unfinishedBytes + content.count > limits.unfinishedBytes {
            letGoOfAll(but: index, &events)
            guard unfinishedBytes + content.count <= limits.unfinishedBytes else {
                return breakOpen(index, .tooLarge, &events)
            }
        }
        do throws(VideoUnitRefusal) {
            for unit in try sources[index].reader.read(content) { add(unit, index, &events) }
        } catch .tooLarge {
            breakOpen(index, .tooLarge, &events)
        } catch .pieces where open.beginning != .seen && open.units.isEmpty {
            breakOpen(index, withoutBeginning(open), &events)
        } catch {
            breakOpen(index, .refused(error), &events)
        }
    }

    /// The loss to tell when a strip lacks its beginning: none behind a
    /// hole, which has been told.
    private func withoutBeginning(_ strip: Strip) -> VideoLoss? {
        strip.beginning == .unheard ? .unfinished : nil
    }

    private mutating func add(_ unit: VideoUnit, _ index: Int, _ events: inout [VideoEvent]) {
        guard var strip = sources[index].open, !strip.isBroken else { return }
        if unit.isParameterSet {
            // Row 66: the set is dropped and nothing else.
            strip.parameterSets += 1
            sources[index].open?.parameterSets += 1
            guard unit.bytes.count <= limits.parameterSetBytes,
                  strip.parameterSets <= limits.parameterSetsKept else { return }
        }
        // A key strip has its parameter sets in front of it. If they were in
        // the hole, a decoder that has others would not notice. The other
        // strips of a key picture only repeat them.
        if unit.isPicture, !strip.hasPicture, strip.beginning != .seen, !unit.beginsPicture
            || unit.isKey && !(32...34).allSatisfy({ type in strip.units.contains { $0.type == type } }) {
            return breakOpen(index, withoutBeginning(strip), &events)
        }
        guard strip.units.count < limits.stripUnits, strip.bytes + unit.bytes.count <= limits.stripBytes else {
            return breakOpen(index, .tooLarge, &events)
        }
        sources[index].open = nil
        strip.units.append(unit)
        strip.bytes += unit.bytes.count
        strip.hasPicture = strip.hasPicture || unit.isPicture
        strip.isKey = strip.isKey || unit.isKey
        sources[index].open = strip
    }

    // MARK: Strips

    /// What is missing of the open strip will not come. Its content is let
    /// go, and its place in the picture is a hole.
    private mutating func breakOpen(_ index: Int, _ loss: VideoLoss?, _ events: inout [VideoEvent]) {
        sources[index].reader.abandon()
        guard let open = sources[index].open, !open.isBroken else { return }
        if let spot = spot(of: open) {
            pictures[spot.at].parts[spot.place] = .lost
        } else {
            sources[index].isAstray = true
        }
        sources[index].open?.isBroken = true
        sources[index].open?.units = []
        sources[index].open?.bytes = 0
        if let loss { events.append(.keyPictureNeeded(loss)) }
    }

    /// The open strip has ended.
    private mutating func close(_ index: Int, _ events: inout [VideoEvent]) {
        if sources[index].reader.isOpen || sources[index].open?.hasPicture == false {
            breakOpen(index, .unfinished, &events)
        }
        guard let strip = sources[index].open else { return }
        sources[index].open = nil
        guard !strip.isBroken else { return }
        let spot = spot(of: strip)
        if strip.isKey, beginsAnew(spot) { return start(strip, &events) }
        guard let spot else {
            // The first may be of the picture whose key strip is late.
            if strays.contains(where: { $0.source == strip.source }) { goAstray(index, &events) }
            strays.append(strip)
            if strays.count > limits.picturesUnfinished * ARDNumbers.MediaType.strips { strays.removeFirst() }
            return
        }
        pictures[spot.at].parts[spot.place] = .whole(strip)
        if strip.isKey, spot.place == 0 { pictures[spot.at].hasKey = true }
    }

    /// Where the open strip of a source stands, if it has a place.
    private func spot(of strip: Strip) -> (at: Int, place: Int)? {
        guard let place = place(strip.source),
              let at = pictures.firstIndex(where: { $0.timeStamp == strip.timeStamp }),
              case .open = pictures[at].parts[place] else { return nil }
        return (at, place)
    }

    private func isStray(_ open: Strip) -> Bool { !open.isBroken && spot(of: open) == nil }

    private mutating func goAstray(_ index: Int, _ events: inout [VideoEvent]) {
        if !sources.contains(where: \.isAstray) { events.append(.keyPictureNeeded(.noKeyPicture)) }
        sources[index].isAstray = true
    }

    /// Whether a key strip is a new beginning (23.3, item 8). It is not in
    /// the first place of its picture, nor in another one whose picture has
    /// something from a source in front of it.
    private func beginsAnew(_ spot: (at: Int, place: Int)?) -> Bool {
        guard let spot else { return true }
        return spot.place > 0 && pictures[spot.at].parts[..<spot.place].allSatisfy(\.isMissing)
    }

    /// Begins a group with a key strip of its first source. Everything
    /// before it is over.
    private mutating func start(_ key: Strip, _ events: inout [VideoEvent]) {
        findLeftOut(before: key)
        for picture in pictures {
            tellEnd(picture, isSound: false, isBehindLoss: followsLoss || picture.isBroken, &events)
        }
        pictures = []
        base = key.source
        cut = cut.map { _ in 0 }
        needsRows = false
        over = key.timeStamp &- 1
        forget(sources.filter { place($0.id) == nil }.map(\.id))
        let waiting = strays.filter { $0.source != key.source }
        strays = []
        _ = enter(key, as: .whole(key), &events)
        pictures[0].hasKey = true
        for strip in waiting { _ = enter(strip, as: .whole(strip), &events) }
        for index in sources.indices {
            sources[index].isAstray = false
            if let open = sources[index].open { _ = enter(open, as: open.isBroken ? .lost : .open, &events) }
        }
    }

    // MARK: Pictures

    /// Gives out what has its turn, and tells the end of pictures.
    private mutating func settle(_ events: inout [VideoEvent]) {
        while !pictures.isEmpty {
            skipToKeyPicture(&events)
            for place in pictures[0].parts.indices {
                switch pictures[0].parts[place] {
                case .missing, .open: return
                case .whole(let strip): give(strip, place, &events)
                case .given, .lost, .leftOut: break
                }
            }
            end(&events)
        }
    }

    /// With a loss in front of it, a whole key strip makes everything before
    /// it worthless.
    private mutating func skipToKeyPicture(_ events: inout [VideoEvent]) {
        guard let at = pictures.lastIndex(where: \.hasKey), at > 0,
              followsLoss || pictures[..<at].contains(where: \.isBroken) else { return }
        findLeftOut()
        for picture in pictures[..<at] { tellEnd(picture, isSound: false, isBehindLoss: true, &events) }
        pictures.removeFirst(at)
    }

    /// A key picture ends the front picture before the sources can say what became of
    /// the strips of which nothing is here. The decoding numbers do: when none is
    /// missing between the last strip that was given out and the next one that is
    /// here, the Mac left them out (24.2). `key`: a key strip behind all pictures.
    private mutating func findLeftOut(before key: Strip? = nil) {
        guard let front = pictures.first, front.parts.contains(where: \.isGiven), let lastNumber else { return }
        let next = pictures.dropFirst().lazy.flatMap(\.parts).compactMap { if case .whole(let strip) = $0 { strip } else { nil } }
        guard (next.first ?? key)?.number == lastNumber &+ 1 else { return }
        for place in front.parts.indices where front.parts[place].isMissing { pictures[0].parts[place] = .leftOut }
    }

    /// The strips of a picture leave by their places, which is the order of
    /// their decoding numbers (23.2).
    private mutating func give(_ strip: Strip, _ place: Int, _ events: inout [VideoEvent]) {
        let picture = pictures[0]
        pictures[0].parts[place] = .given
        lastNumber = strip.number
        events.append(.strip(VideoStrip(
            place: place, source: strip.source, timeStamp: strip.timeStamp, units: strip.units,
            isKey: picture.hasKey && place == 0,
            followsLoss: !picture.hasKey && (followsLoss || picture.followsHole)
                || picture.parts[..<place].contains(where: \.isLost),
            firstArrival: strip.firstArrival, lastArrival: strip.lastArrival)))
    }

    private mutating func end(_ events: inout [VideoEvent]) {
        let picture = pictures.removeFirst()
        followsLoss = picture.isBroken || followsLoss && !picture.hasKey
        if !followsLoss { countLeftOut(picture, &events) }
        over = picture.timeStamp
        tellEnd(picture, isSound: !followsLoss, isBehindLoss: followsLoss, &events)
        lostPlaces = lost(with: picture)
        // The group is well, so nobody waits for other sources that have
        // fallen silent.
        guard !followsLoss else { return }
        // Nothing behind a key picture builds on what was lost before it, also
        // where the Mac left its strip out.
        if picture.hasKey, let base {
            for place in picture.parts.indices where picture.parts[place].isLeftOut {
                let id = base &+ UInt32(place)
                strays.removeAll { $0.source == id && !Self.isAfter($0.timeStamp, picture.timeStamp) }
                guard let index = sources.firstIndex(where: { $0.id == id }) else { continue }
                sources[index].isAstray = false
            }
        }
        forget(sources.filter {
            place($0.id) == nil && picture.lastArrival >= MediaOrder.later($0.lastArrival, by: limits.latePacketWait)
        }.map(\.id))
    }

    /// Row 113: rows that stay old for too long. One request for each time that
    /// so many pictures more go by.
    private mutating func countLeftOut(_ picture: Picture, _ events: inout [VideoEvent]) {
        for place in cut.indices { cut[place] = picture.parts[place].isLeftOut ? cut[place] + 1 : 0 }
        if picture.hasKey || !hasOldRows { needsRows = false }
        guard hasOldRows, !needsRows, cut.contains(where: { $0 > 0 && $0 % (limits.picturesCut + 1) == 0 }) else { return }
        needsRows = true
        events.append(.keyPictureNeeded(.absent))
    }

    private var hasOldRows: Bool { cut.contains { $0 > limits.picturesCut } }

    /// Every picture of which a strip was given out gets an end.
    private func tellEnd(_ picture: Picture, isSound: Bool, isBehindLoss: Bool, _ events: inout [VideoEvent]) {
        guard picture.parts.contains(where: \.isGiven) else { return }
        let leftOut = isSound ? picture.parts.indices.filter { picture.parts[$0].isLeftOut } : []
        events.append(.pictureEnd(VideoPictureEnd(timeStamp: picture.timeStamp, isWhole: isSound && leftOut.isEmpty,
                                                  leftOut: leftOut, hasOldRows: isSound && hasOldRows,
                                                  lost: isBehindLoss ? lost(with: picture).sorted() : nil,
                                                  firstArrival: picture.firstArrival, lastArrival: picture.lastArrival)))
    }

    /// `lostPlaces` with what has become of this picture. What has not been given
    /// out by its end, and was not left out, will not be.
    private func lost(with picture: Picture) -> Set<Int> {
        var places = lostPlaces
        for place in picture.parts.indices where !picture.parts[place].isLeftOut {
            if picture.parts[place].isGiven { places.remove(place) } else { places.insert(place) }
        }
        return places
    }

    // MARK: Limits

    /// Row 65: too much waits. All of it goes but the strip that is being
    /// added to, because it is the newest and may be a key strip; and
    /// nothing leaves before one is whole, as at the start.
    private mutating func letGoOfAll(but own: Int, _ events: inout [VideoEvent]) {
        for picture in pictures { tellEnd(picture, isSound: false, isBehindLoss: true, &events) }
        pictures = []
        strays = []
        base = nil
        followsLoss = true
        for index in sources.indices where index != own { breakOpen(index, nil, &events) }
        events.append(.keyPictureNeeded(.tooLarge))
    }

    private var unfinishedBytes: Int {
        var bytes = 0
        for source in sources { bytes += source.reader.openBytes + (source.open?.bytes ?? 0) }
        for strip in strays { bytes += strip.bytes }
        for picture in pictures {
            for case .whole(let strip) in picture.parts { bytes += strip.bytes }
        }
        return bytes
    }

    // MARK: The group

    /// The strip's place, from the distance to the first source (23.3, item
    /// 3); nil outside the group.
    private func place(_ id: UInt32) -> Int? {
        guard let base, id &- base < UInt32(ARDNumbers.MediaType.strips) else { return nil }
        return Int(id &- base)
    }

    /// By the shorter way round, like all counters.
    private static func isAfter(_ timeStamp: UInt32, _ other: UInt32) -> Bool {
        Int32(bitPattern: timeStamp &- other) > 0
    }

    /// Sources outside the group that have fallen silent while others send
    /// are of an old one: nobody waits for them, and they must not be asked
    /// for a key picture. Row 58: a new source takes the place of the one
    /// that has been silent for longest. Otherwise the sources of old groups
    /// would shut out the new one for good.
    private mutating func makeRoom(for id: UInt32, at now: UInt64) {
        forget(sources.filter {
            $0.id != id && place($0.id) == nil && now >= MediaOrder.later($0.lastArrival, by: limits.silentLineWait)
        }.map(\.id))
        guard sources.count >= limits.videoSources, !sources.contains(where: { $0.id == id }),
              let oldest = sources.min(by: { $0.lastArrival < $1.lastArrival })?.id else { return }
        forget([oldest])
    }

    private mutating func forget(_ ids: [UInt32]) {
        guard !ids.isEmpty else { return }
        for id in ids { order.forget(id) }
        sources.removeAll { ids.contains($0.id) }
    }
}
