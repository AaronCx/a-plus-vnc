import Foundation
import RemoteCore

/// The two UDP flows of a session with video (docs/protocol/ard.md 21.1).
enum MediaChannel: Int, CaseIterable, Sendable {
    case picture
    case sound

    var payloadType: UInt8 { self == .picture ? ARDNumbers.MediaType.picture : ARDNumbers.MediaType.sound }
    var clockRate: Double { self == .picture ? ARDNumbers.MediaType.pictureClock : ARDNumbers.MediaType.soundClock }
}

/// One value for each of the two.
struct PerChannel<Value> {
    var picture: Value
    var sound: Value

    init(_ make: (MediaChannel) throws -> Value) rethrows {
        picture = try make(.picture)
        sound = try make(.sound)
    }

    subscript(channel: MediaChannel) -> Value {
        get { channel == .picture ? picture : sound }
        set { if channel == .picture { picture = newValue } else { sound = newValue } }
    }
}

extension PerChannel: Sendable where Value: Sendable {}

/// What a session with video has counted, for the owner's overlay.
struct MediaCounts: Equatable, Sendable {
    /// Datagrams that passed their check, on both flows, and all their
    /// bytes, protection included. A report counts as one.
    var packets = 0
    var bytes = 0
    var soundPackets = 0
    /// What became of those, while the app wants to hear them.
    var sound = SoundCounts()
    var reports = 0
    /// Packets that never came, by the numbers left out between those that
    /// did.
    var lost = 0
    /// What failed its check or made no sense, and what came twice or too
    /// late.
    var refused = 0
    var repeated = 0
    /// Requests sent, and whole key pictures' first strips that came, asked
    /// for or not.
    var requests: [RemoteVideoStats.KeyPictureReason: Int] = [:]
    var keyPicturesAsked: Int { requests.values.reduce(0, +) }
    var keyPicturesCame = 0
    /// Pictures of which the Mac left out a strip (24.2).
    var picturesCut = 0
    /// Pictures that were shown, and those among them of which rows are old
    /// because of a loss.
    var pictures = 0
    var picturesPatched = 0
    /// What came on the main connection and counted as a sign of life.
    var lifeSigns = 0
    /// For how long video has run since its first picture, in nanoseconds: of a
    /// silence of the network, or a pause of the client, a second counts, and
    /// nothing of a display that sleeps.
    var running: UInt64 = 0
}

/// Everything a session with video decides by itself: which packet is
/// believed, what the decoder is given, when the Mac gets a report or a
/// request, and when video is over (docs/protocol/ard.md 21.2, 26.3, 27 and
/// 29.4).
///
/// It has no socket, no decoder, no timer and no clock. The owner,
/// `MediaReceiver`, says what came and when, calls `pass` when `deadline` has
/// come, and carries out the actions in their order. So minutes of a session
/// can be tried in a second.
///
/// Two times come in, and they are never mixed (29.4). A packet's arrival, and
/// until when all that has come is read, say what is lost. `now`, which every
/// call brings, says how long something has been waited for.
///
/// All of it comes from a network on which anybody can send, and from a Mac
/// that may be hostile: whatever is kept has its bound in `ARDLimits`.
struct MediaRules {
    enum Action {
        /// One protected datagram for the Mac.
        case send([UInt8], MediaChannel)
        /// The strips behind this are of a new video of this size.
        case expect(RemotePixelSize)
        case decode(StripDecoder.Strip)
        /// No more strips of this picture follow: these places keep their old rows.
        case leftOut([Int], of: UInt32)
        /// The decoder has refused a strip that it got behind a loss: from here on
        /// everything behind one waits for the key picture (26.3, item 14).
        case waitsBehindLoss(StripDecoder.Trouble)
        /// A packet of the sound, under the keys of this round. In the order
        /// they came: `SoundRules` does the rest.
        case sound(MediaPacket, round: Int, arrival: UInt64)
        case firstPacket
        /// The Mac has taken an offer for the lower limit.
        case rateLowered
        case stats(RemoteVideoStats)
        /// The last action there is.
        case fail(MediaReceiver.Failure)
    }

    /// What to do with a picture out of the decoder.
    enum Verdict: Equatable {
        case show(isFirst: Bool)
        case drop
    }

    /// One offer's keys, and what has come under them.
    private struct Round {
        let number: Int
        let size: RemotePixelSize
        /// See `MediaReceiver.Round`.
        let isLow: Bool
        let isForRate: Bool
        let openers: PerChannel<PacketOpener>
        let sealers: PerChannel<ReportSealer>
        var assembler: PictureAssembler
        var tail: TailLoss
        var ledger: StripLedger
        /// The Mac's own time of its pictures.
        var hostClock = HostClock()
        /// The last packets in front of a still screen are lost.
        var hasLostTail = false
        /// The source the Mac's reports come from: that of the first strip,
        /// and no other sends one (26.5).
        var reporter: UInt32?
        /// Whether a packet has come under its keys, reports included, and
        /// whether the Mac has sent the first one of the picture. See `takeOver`.
        var isHeard = PerChannel { _ in false }
        var hasPictureBegun = false
        /// What the picture's flow lacked when it began, and whether there
        /// was a payload since that nobody could read.
        var lostBefore: Int
        var hasUnread = false
        /// Whether the decoder has been given a strip of it, and a picture of
        /// it been shown.
        var hasBegun = false
        var isShown = false

        var isHeardAtAll: Bool { isHeard.picture || isHeard.sound }
        /// It was offered for the lower limit, and the video before it goes on.
        var isAwaited: Bool { isForRate && !hasPictureBegun }

        /// Whom to ask for a key picture (24.2). When nothing of the first
        /// strip has come, only the reports know its source.
        var source: UInt32? {
            guard let first = assembler.firstSource else { return reporter }
            guard let reporter, first &- reporter < UInt32(ARDNumbers.MediaType.strips) else { return first }
            return reporter
        }
    }

    /// A picture whose strips the decoder has.
    private struct Given {
        let timeStamp: UInt32
        let round: Int
        let number: Int
        /// The number of the key picture that all of it builds on.
        let key: Int
        /// The places that the decoder got, and whether one of them behind a loss.
        var places: Set<Int> = []
        var isBehindLoss = false
        /// It is no picture that makes good what was asked for: the Mac has left
        /// some of its rows out for too long (row 113), or it lacks a strip behind
        /// a loss.
        var hasOldRows = false
        /// The second of the two; and whether the loss is why its rows are old, or
        /// the Mac left them out.
        var lacksStrips = false
        var isPatched = false
    }

    private let limits: ARDLimits
    private let name: [UInt8]
    /// Our identifiers as long as nobody has told us the ones the Mac listens
    /// to.
    private let strangers: PerChannel<UInt32>

    /// What the clock said last, and never earlier than before.
    private var time: UInt64
    /// The clock of 29.4's waits. It leaves out what row 93 leaves out.
    private var attended: UInt64 = 0
    /// Since when there has always been something left to read, on the same
    /// clock.
    private var behindSince: UInt64?

    /// The set of keys in use, and behind it a new one of which nothing has
    /// been shown yet (row 59).
    private var rounds: [Round] = []
    /// The one whose video counts: its losses are asked for, and its silence is
    /// watched. It is the last one, unless that was offered for the lower limit
    /// and nothing shows yet that the Mac sends its picture (29.5).
    private var leading: Int? {
        guard let last = rounds.indices.last else { return nil }
        return last > 0 && rounds[last].isAwaited ? last - 1 : last
    }
    private var leader: Round? { leading.map { rounds[$0] } }
    private var lastRound = 0
    /// A further one, which waits for that picture.
    private var held: MediaReceiver.Round?
    private var isDisplayChanging = false

    // These belong to the flows, and live as long.
    private let reportNumbers: PerChannel<ReportNumbers>
    private var receptions: PerChannel<Reception>
    private var names = PerChannel<UInt32?> { _ in nil }
    private var nextReport = PerChannel<UInt64?> { _ in nil }
    private var nextOpening = PerChannel<UInt64?> { _ in nil }
    private var isHeard = PerChannel { _ in false }

    /// Whether anything comes at all, for those that wait for something.
    private var line: MediaLine
    private var requests: KeyPictureRequests
    /// Why a key picture is needed: what came first since the last one, and what
    /// came last, which may have been found while that one was on its way out.
    private var reason: RemoteVideoStats.KeyPictureReason?
    private var lastReason = RemoteVideoStats.KeyPictureReason.packetsMissing
    /// When the owner's overlay gets its figures next.
    private static let statsSpacing: UInt64 = 1_000_000_000
    private var nextStats: UInt64?
    /// What the decoder has cannot be continued: it gets nothing before the
    /// next key strip.
    private var isChainBroken = false
    private var given: [Given] = []
    private var lastGiven = 0
    /// The numbers of the last key picture, and of the first picture that
    /// may be shown.
    private var lastKey = 0
    private var firstGood = 0
    /// Whether strips that lack nothing go to the decoder behind a loss too (26.3,
    /// item 14); the key picture behind which the decoder was in trouble last, for
    /// what it says behind that is of the same trouble; and the round of which a
    /// picture without a loss was shown last, so that it has old rows.
    private var goesOnBehindLoss = true
    private var troubledKey = 0
    private var roundWithRows = 0

    /// Row 68's clock: it stands still while no packet of the picture comes.
    private var motion: UInt64 = 0
    /// When the last one was read, on the clock of `attended`.
    private var lastPicturePacket: UInt64?
    /// Since when something has been missing and no picture was shown, on that
    /// clock.
    private var troubledSince: UInt64?

    /// The ends of 29.4's waits, on the clock of `attended`.
    private var answerDue: UInt64?
    private var firstPacketDue: UInt64?
    private var firstPictureDue: UInt64?
    private var silenceDue: UInt64?
    /// Rows 96 and 97: the picture's flow alone, and a key picture that is
    /// needed and of which nothing comes.
    private var pictureSilenceDue: UInt64?
    private var keyPictureDue: UInt64?
    /// What the main connection says while both flows are silent.
    private var signs: LifeSigns
    /// The last valid packet, on the same clock.
    private var lastHeard: UInt64 = 0

    private(set) var isOver = false
    private var counted = MediaCounts()

    init(limits: ARDLimits, name: [UInt8], strangers: PerChannel<UInt32>, at now: UInt64) {
        self.limits = limits
        self.name = name
        self.strangers = strangers
        time = now
        reportNumbers = PerChannel { _ in ReportNumbers(limits: limits) }
        receptions = PerChannel { Reception(clockRate: $0.clockRate, limits: limits) }
        line = MediaLine(limits: limits)
        requests = KeyPictureRequests(limits: limits)
        signs = LifeSigns(limits: limits)
    }

    var counts: MediaCounts {
        var counts = counted
        counts.lost = receptions.picture.lost + receptions.sound.lost
        return counts
    }

    /// What waits here, for the test that nothing grows.
    var bytesHeld: Int { rounds.reduce(0) { $0 + $1.assembler.bytesHeld } }
    var picturesGiven: Int { given.count }

    // MARK: What the owner says

    /// An offer with these keys is about to leave (27, step 3).
    mutating func begin(_ round: MediaReceiver.Round, at now: UInt64, _ actions: inout [Action]) {
        guard !isOver else { return round.wipe() }
        advance(to: now)
        guard !round.isForRate else { return beginBeside(round, &actions) }
        // Behind an offer the silence begins anew, however long there was no
        // video before it, and with it what the main connection says of it.
        startSilence()
        signs.offerLeaves()
        // The decoder has been told of the last one's size, and can take no
        // further one before a picture of it: row 59. The same one again is
        // none, and need not wait for a picture of a video that the Mac has
        // ended with its display. An offer for the lower limit had the size
        // there was.
        if let newest = rounds.last, newest.hasBegun, !newest.isShown, newest.size != round.size, !newest.isForRate {
            held?.wipe()
            held = round
            isDisplayChanging = false
            return
        }
        defer { round.wipe() }
        held?.wipe()
        held = nil
        guard let new = made(round) else { return fail(.noCipher, &actions) }
        for channel in MediaChannel.allCases {
            if let name = round.names?[channel] { names[channel] = name }
        }
        // One of which the decoder has nothing is over: the Mac's video
        // follows the last offer. Of one for the lower limit it may go on until
        // the Mac has read this offer, so if it was heard its keys stay.
        if let newest = rounds.last, !newest.hasBegun, !newest.isForRate || !newest.isHeardAtAll { rounds.removeLast() }
        let isFirst = lastRound == 1
        rounds.append(new)
        reason = nil
        isDisplayChanging = false
        troubledSince = nil
        if isFirst {
            answerDue = MediaOrder.later(attended, by: limits.mediaAnswerWait)
        } else {
            // Row 74, for all there is to wait for.
            answerDue = nil
            firstPacketDue = nil
            firstPictureDue = MediaOrder.later(attended, by: limits.firstVideoPictureWait)
        }
    }

    /// An offer for the lower limit, which the Mac may take or not: the video it
    /// sends goes on, and so does all that is waited for (29.5). The new keys stay
    /// beside the old ones however long the Mac takes: without them nobody could
    /// read the video of one that takes it late.
    private mutating func beginBeside(_ round: MediaReceiver.Round, _ actions: inout [Action]) {
        defer { round.wipe() }
        // The offer leaves all the same, and a Mac that takes it ends the video
        // there is.
        guard let new = made(round) else { return fail(.noCipher, &actions) }
        rounds.append(new)
    }

    /// The Mac has refused it, or has answered without the picture: its keys go,
    /// unless something has come under them. Then the Mac uses them.
    mutating func rateRefused(at now: UInt64) {
        advance(to: now)
        guard let newest = rounds.last, newest.isForRate, !newest.isHeardAtAll else { return }
        rounds.removeLast()
    }

    /// The first packet of the picture has come under its keys, or a report has
    /// that counts some of which none came: from here on its video counts, and has
    /// row 74's time. What the one before lacked does not matter any more.
    private mutating func takeOver(_ index: Int, _ actions: inout [Action]) {
        rounds[index].hasPictureBegun = true
        // With an offer for another display behind it nothing has to come of it.
        guard index == rounds.count - 1 else { return }
        rounds[index].lostBefore = receptions.picture.lost
        reason = nil
        troubledSince = nil
        firstPictureDue = MediaOrder.later(attended, by: limits.firstVideoPictureWait)
        actions.append(.rateLowered)
    }

    private mutating func made(_ round: MediaReceiver.Round) -> Round? {
        let keys = round.keys
        guard let picture = PacketOpener(mediaKey: keys.pictureDown, sources: limits.videoSources, limits: limits),
              let sound = PacketOpener(mediaKey: keys.soundDown, sources: limits.soundSources, limits: limits),
              let pictureUp = ReportSealer(mediaKey: keys.pictureUp, numbers: reportNumbers.picture),
              let soundUp = ReportSealer(mediaKey: keys.soundUp, numbers: reportNumbers.sound) else { return nil }
        lastRound += 1
        return Round(number: lastRound, size: round.size, isLow: round.isLow, isForRate: round.isForRate,
                     openers: PerChannel { $0 == .picture ? picture : sound },
                     sealers: PerChannel { $0 == .picture ? pictureUp : soundUp },
                     assembler: PictureAssembler(limits: limits), tail: TailLoss(limits: limits),
                     ledger: StripLedger(limits: limits), lostBefore: receptions.picture.lost)
    }

    /// The Mac's answer to the offer is here.
    mutating func answered(at now: UInt64) {
        advance(to: now)
        guard !isOver, !rounds.isEmpty else { return }
        // A valid packet can have been here before it.
        if answerDue != nil {
            answerDue = nil
            firstPacketDue = MediaOrder.later(attended, by: limits.firstMediaPacketWait)
        }
        for channel in MediaChannel.allCases where !isHeard[channel] && nextOpening[channel] == nil {
            nextOpening[channel] = MediaOrder.later(time, by: limits.openingWait)
        }
    }

    /// Something has come on the main connection.
    mutating func macSpoke(at now: UInt64) {
        advance(to: now)
        guard !isOver else { return }
        let wasCutOff = isCutOff
        if signs.came(at: attended) { counted.lifeSigns += 1 }
        if wasCutOff, !isCutOff { beginAnew() }
    }

    /// The Mac has been asked for another display, or its display sleeps; or it
    /// turned out that there will be no other one. What an offer waits for
    /// stands still meanwhile, and begins again.
    mutating func displayChanges(_ isChanging: Bool, at now: UInt64) {
        advance(to: now)
        guard !isOver, isDisplayChanging != isChanging else { return }
        isDisplayChanging = isChanging
        troubledSince = nil
        startSilence()
        if answerDue != nil { answerDue = MediaOrder.later(attended, by: limits.mediaAnswerWait) }
        if firstPacketDue != nil { firstPacketDue = MediaOrder.later(attended, by: limits.firstMediaPacketWait) }
        if firstPictureDue != nil { firstPictureDue = MediaOrder.later(attended, by: limits.firstVideoPictureWait) }
    }

    /// Nothing more is done, and the keys are wiped.
    mutating func end() {
        isOver = true
        rounds = []
        held?.wipe()
        held = nil
        given = []
    }

    mutating func fail(_ failure: MediaReceiver.Failure, _ actions: inout [Action]) {
        guard !isOver else { return }
        end()
        actions.append(.fail(failure))
    }

    // MARK: Time

    /// When `pass` has something to do, if nothing comes until then.
    var deadline: UInt64? {
        guard !isOver else { return nil }
        var first = UInt64.max
        for round in rounds { first = min(first, round.assembler.deadline ?? .max) }
        for round in rounds[(leading ?? 0)...] { first = min(first, round.tail.deadline ?? .max) }
        if names.picture != nil, needsKeyPicture, let source = leader?.source {
            first = min(first, requestDue(for: source))
        }
        for channel in MediaChannel.allCases {
            if names[channel] != nil { first = min(first, nextReport[channel] ?? .max) }
            first = min(first, nextOpening[channel] ?? .max)
        }
        first = min(first, nextStats ?? .max)
        // More than row 93's gap would not count in full.
        if let due = waits.map(\.due).min() {
            first = min(first, MediaOrder.later(time, by: min(due - min(due, attended), limits.unattendedGap)))
        }
        return first == .max ? nil : first
    }

    /// Does what is due at `now`. Until `read`, nothing that has come is left
    /// unread.
    mutating func pass(at now: UInt64, readUntil read: UInt64, _ actions: inout [Action]) {
        guard !isOver else { return }
        advance(to: now)
        for number in rounds.map(\.number) {
            guard let index = rounds.firstIndex(where: { $0.number == number }) else { continue }
            work(rounds[index].assembler.expire(at: read), of: number, &actions)
        }
        // Of the leading one, and of one that is awaited: all of its picture is
        // lost so far, and nothing but this report would ever tell.
        for index in (leading ?? 0)..<rounds.count where rounds[index].tail.expire(at: read) {
            if rounds[index].isAwaited { takeOver(index, &actions) }
            rounds[index].hasLostTail = true
            lossCame(.streamEndMissing)
        }
        measure(read, &actions)
        // What seems to be missing may be in the rest.
        guard !isFarBehind(read) else { return }
        // Row 97: from here on, or from the last packet of an answer.
        let due = keyPictureDue ?? MediaOrder.later(attended, by: limits.keyPictureWait)
        keyPictureDue = needsKeyPicture ? due : nil
        lookForTrouble(&actions)
        guard !isOver else { return }
        ask(&actions)
        report(&actions)
        if let wait = waits.first(where: { attended >= $0.due }) { fail(wait.failure, &actions) }
    }

    private mutating func measure(_ read: UInt64, _ actions: inout [Action]) {
        guard let due = nextStats, time >= due else { return }
        nextStats = MediaOrder.later(time, by: Self.statsSpacing)
        let source = leader?.source
        actions.append(.stats(RemoteVideoStats(
            packetsLost: counts.lost, keyPicturesRequested: counted.requests,
            keyPicturesReceived: counted.keyPicturesCame, picturesCut: counted.picturesCut,
            picturesPatched: counted.picturesPatched,
            // Of the one that the Mac hears of in our reports too.
            jitterMilliseconds: source.map { receptions.picture.jitter(of: $0) } ?? 0,
            longestSilenceMilliseconds: Double(line.takeLongest(at: read)) / 1_000_000,
            isRateLowered: leader?.isLow == true
        )))
    }

    private mutating func advance(to now: UInt64) {
        guard now > time else { return }
        let gap = now - time
        attended += min(gap, limits.unattendedGap)
        time = now
    }

    /// Whether packets from before a pause are still being read. A receiver
    /// that is too slow for the stream is always behind, and that is no reason
    /// to do nothing for ever.
    private mutating func isFarBehind(_ read: UInt64) -> Bool {
        guard MediaOrder.later(read, by: limits.silentLineWait) < time else {
            behindSince = nil
            return false
        }
        let since = behindSince ?? attended
        behindSince = since
        return attended - since < limits.unattendedGap
    }

    /// What is being waited for, and what it means when it does not come
    /// (29.4).
    private var waits: [(due: UInt64, failure: MediaReceiver.Failure)] {
        var waits: [(due: UInt64, failure: MediaReceiver.Failure)] = []
        // Without a network all that is waited for stands still, up to row 103.
        if isCutOff, let silenceDue { return [(MediaOrder.later(silenceDue, by: limits.networkGapWait), .stopped)] }
        guard !isDisplayChanging else { return [] }
        let nothingValid = counted.refused > 0 ? MediaReceiver.Failure.noneValid(counted.refused) : .nothingCame
        if let answerDue { waits.append((answerDue, .noAnswer)) }
        if let firstPacketDue { waits.append((firstPacketDue, nothingValid)) }
        if let firstPictureDue {
            let noPicture = lastRound == 1 ? MediaReceiver.Failure.noPicture : .newSizeNotShown
            waits.append((firstPictureDue, counted.packets == 0 ? nothingValid : isIncomplete ? .stopped : noPicture))
        }
        if lastRound == 1 || leader?.isShown == true {
            // Behind the sign that proves it the video has a moment more.
            let proof = signs.provedAt.map { MediaOrder.later($0, by: limits.lifeSignWait) } ?? 0
            for due in [silenceDue.map { max($0, proof) }, pictureSilenceDue, keyPictureDue] {
                if let due { waits.append((due, .stopped)) }
            }
        }
        return waits
    }

    /// Nothing comes on the flows, and nothing on the main connection, where
    /// this Mac has something to say all the time: the network is gone, and
    /// what is waited for can come when it is back (29.4).
    private var isCutOff: Bool {
        guard signs.areExpected, signs.provedAt == nil, let silenceDue else { return false }
        return attended >= silenceDue
    }

    /// The network is back: these waits begin again.
    private mutating func beginAnew() {
        if firstPictureDue != nil { firstPictureDue = MediaOrder.later(attended, by: limits.firstVideoPictureWait) }
        if pictureSilenceDue != nil { pictureSilenceDue = MediaOrder.later(attended, by: limits.pictureSilenceWait) }
        keyPictureDue = nil
    }

    /// Something of the newest video did not come, so it is the network's
    /// doing if there is no picture of it, and not the format's.
    private var isIncomplete: Bool {
        guard let leader else { return false }
        return receptions.picture.lost > leader.lostBefore || leader.assembler.needsKeyPicture && !leader.hasUnread
            || leader.hasLostTail || !leader.isHeard.picture
    }

    /// From here on nothing has been heard: on this flow, or on both.
    private mutating func startSilence(on channel: MediaChannel? = nil) {
        guard isHeard.picture || isHeard.sound else { return }
        silenceDue = MediaOrder.later(attended, by: limits.mediaSilenceWait)
        // The sound comes all the time and says nothing about the picture.
        guard isHeard.picture, channel != .sound else { return }
        pictureSilenceDue = MediaOrder.later(attended, by: limits.pictureSilenceWait)
    }

    // MARK: Datagrams

    /// A datagram has been read, some time after its arrival. The caller lets
    /// `pass` follow behind the last one of those that were read together.
    mutating func receive(_ packet: FlowPacket, on channel: MediaChannel, at now: UInt64,
                          _ actions: inout [Action]) {
        // Without keys nothing can be believed, not even that it counts.
        guard !isOver, !rounds.isEmpty else { return }
        advance(to: now)
        var bytes = packet.bytes
        let kind = bytes.withUnsafeBytes { MediaDatagram($0, flow: channel.payloadType, limits: limits) }
        guard let kind, kind == .report || channel == .picture || bytes.count <= limits.soundPacketBytes else {
            counted.refused += 1
            return
        }
        // The new keys first, then the old ones. The check says whose it is,
        // and not its source, whose name can be the same in both (27, item 2).
        var isRepeated = false
        var ahead: Int?
        for index in rounds.indices.reversed() {
            let opener = rounds[index].openers[channel]
            let opened = bytes.withUnsafeMutableBytes { raw in
                Result { () throws(PacketRefusal) -> OpenedReport? in
                    guard kind == .report else {
                        ahead = try opener.openMedia(raw).ahead
                        return nil
                    }
                    return try opener.openReport(raw)
                }
            }
            switch opened {
            case .success(let report):
                line.heard(isSound: channel == .sound && report == nil, at: packet.arrival)
                requests.line = line
                for round in rounds.indices { rounds[round].assembler.line = line }
                heard(on: channel, index, bytes.count, &actions)
                if channel == .picture, report == nil, rounds[index].isAwaited { takeOver(index, &actions) }
                if let report {
                    take(report, bytes, at: packet.arrival, on: channel, index)
                } else {
                    bytes.removeLast(ARDNumbers.MediaProtection.tagBytes)
                    take(bytes, ahead, at: packet.arrival, on: channel, index, &actions)
                }
                return
            case .failure(.repeated), .failure(.late): isRepeated = true
            // The bytes may not be the ones that came any more.
            case .failure(.system):
                counted.refused += 1
                return
            case .failure: break
            }
        }
        if isRepeated { counted.repeated += 1 } else { counted.refused += 1 }
    }

    /// A packet has passed its check: the Mac is there, and our keys are
    /// right.
    private mutating func heard(on channel: MediaChannel, _ index: Int, _ bytes: Int, _ actions: inout [Action]) {
        counted.packets += 1
        counted.bytes += bytes
        if !isHeard.picture, !isHeard.sound {
            answerDue = nil
            firstPacketDue = nil
            if lastRound == 1 { firstPictureDue = MediaOrder.later(attended, by: limits.firstVideoPictureWait) }
            nextStats = MediaOrder.later(time, by: Self.statsSpacing)
            actions.append(.firstPacket)
        }
        if isCutOff { beginAnew() }
        signs.mediaCame(at: attended)
        if counted.pictures > 0, !isDisplayChanging { counted.running += min(attended - lastHeard, limits.unattendedGap) }
        lastHeard = attended
        rounds[index].isHeard[channel] = true
        if !isHeard[channel] {
            isHeard[channel] = true
            nextOpening[channel] = nil
            // The first report goes out with the first packet (26.3, item 1).
            nextReport[channel] = time
        }
        startSilence(on: channel)
    }

    private mutating func take(_ report: OpenedReport, _ bytes: [UInt8], at arrival: UInt64, on channel: MediaChannel,
                               _ index: Int) {
        let reports = bytes.withUnsafeBytes {
            ReportPackets.senderReports(UnsafeRawBufferPointer(rebasing: $0[..<report.bytes]), limits: limits)
        }
        guard let reports else {
            counted.refused += 1
            return
        }
        counted.reports += 1
        for report in reports {
            receptions[channel].count(report, at: arrival)
            // The one the Mac listens to, whatever the offer was thought to
            // say (26.5). A late report of the old video knows nothing of the
            // new offer.
            let isOld = index < leading ?? 0
            if let name = report.about, !isOld || names[channel] == nil { names[channel] = name }
            if channel == .picture, !isOld {
                rounds[index].reporter = report.source
                let numbers = receptions.picture.numbers(of: report.source)
                // A source that has spoken is the old video's, as long as the new
                // one is awaited, and says nothing about the new one's packets.
                guard !rounds[index].isAwaited || numbers == nil else { continue }
                rounds[index].tail.take(report, numbers,
                                        lastArrival: receptions.picture.lastArrival(of: report.source), at: arrival)
            }
        }
    }

    private mutating func take(_ bytes: [UInt8], _ ahead: Int?, at arrival: UInt64, on channel: MediaChannel,
                               _ index: Int, _ actions: inout [Action]) {
        guard let packet = try? MediaPacket(opened: bytes, ahead: ahead) else {
            counted.refused += 1
            return
        }
        receptions[channel].count(packet, at: arrival)
        guard channel == .picture else {
            counted.soundPackets += 1
            // The session has sound once its video is on the screen (28.5).
            if counted.pictures > 0 {
                actions.append(.sound(packet, round: rounds[index].number, arrival: arrival))
            }
            return
        }
        motion += min(attended - (lastPicturePacket ?? attended), limits.troubleGap)
        lastPicturePacket = attended
        if index == leading {
            let source = packet.header.source
            rounds[index].tail.heard(source, receptions.picture.numbers(of: source))
            let isAnswer = packet.bytes.withUnsafeBytes {
                VideoUnitReader.isOfKeyPicture(UnsafeRawBufferPointer(rebasing: $0[packet.content]))
            }
            if isAnswer {
                requests.partCame(at: arrival)
                keyPictureDue = nil
            }
        }
        work(rounds[index].assembler.receive(packet, at: arrival), of: rounds[index].number, &actions)
    }

    // MARK: Strips

    private mutating func work(_ events: [VideoEvent], of number: Int, _ actions: inout [Action]) {
        for event in events {
            // An old one may be dropped on the way.
            guard let index = rounds.firstIndex(where: { $0.number == number }) else { return }
            switch event {
            case .strip(let strip): give(strip, index, &actions)
            case .pictureEnd(let end) where end.lost != nil: patch(end, index, &actions)
            case .pictureEnd(let end):
                // Not when the decoder is in trouble and has got none of it.
                guard !end.leftOut.isEmpty, !isChainBroken, given.last?.timeStamp == end.timeStamp else { break }
                counted.picturesCut += 1
                given[given.count - 1].hasOldRows = end.hasOldRows
                actions.append(.leftOut(end.leftOut, of: end.timeStamp))
            case .keyPictureNeeded(let loss):
                if case .refused = loss { rounds[index].hasUnread = true }
                if index == leading {
                    requests.lossCame(loss)
                    lossCame(Self.reason(for: loss))
                }
            }
        }
    }

    private mutating func lossCame(_ found: RemoteVideoStats.KeyPictureReason) {
        reason = reason ?? found
        lastReason = found
    }

    private static func reason(for loss: VideoLoss) -> RemoteVideoStats.KeyPictureReason {
        switch loss {
        case .packets: .packetsMissing
        case .unfinished: .pictureUnfinished
        case .absent: .partLeftOut
        case .refused, .tooLarge: .unreadable
        case .noKeyPicture: .noBeginning
        }
    }

    private static func reason(for trouble: StripDecoder.Trouble) -> RemoteVideoStats.KeyPictureReason {
        switch trouble {
        case .decoder, .sessionPause, .withheld: .decoderRefused
        case .fellBehind: .decoderFellBehind
        case .noFormat, .unfitting: .unreadable
        }
    }

    /// Hands a strip to the decoder, if it can be decoded: one that is made from a
    /// lost one would come out damaged or not at all, and the decoder would refuse
    /// everything behind it (26.3, items 5 and 14).
    private mutating func give(_ strip: VideoStrip, _ index: Int, _ actions: inout [Action]) {
        let isBehindLoss = strip.followsLoss || !strip.isKey && isChainBroken
        if goesOnBehindLoss {
            guard rounds[index].ledger.take(strip, isGiven: !isBehindLoss) || !isBehindLoss else { return }
        } else if isBehindLoss {
            return
        }
        let hostTime = rounds[index].hostClock.time(of: strip.timeStamp)
        let round = rounds[index]
        if !round.hasBegun {
            // Right in front of the first strip of a group, and none of the
            // old one behind it (27).
            actions.append(.expect(round.size))
            rounds[index].hasBegun = true
            rounds.removeFirst(index)
        }
        if given.last?.timeStamp != strip.timeStamp || given.last?.round != round.number || strip.isKey {
            lastGiven += 1
            given.append(Given(timeStamp: strip.timeStamp, round: round.number, number: lastGiven,
                               key: strip.isKey ? lastGiven : lastKey))
            // The decoder keeps less than this (row 69).
            if given.count > limits.stripsWaiting + limits.stripsInDecoder { given.removeFirst() }
        }
        given[given.count - 1].places.insert(strip.place)
        if isBehindLoss { given[given.count - 1].isBehindLoss = true }
        if strip.isKey {
            counted.keyPicturesCame += 1
            if let leading, rounds[leading].number == round.number {
                requests.keyPictureCame()
                reason = nil
                rounds[leading].hasLostTail = false
            }
            if isChainBroken { firstGood = lastGiven }
            isChainBroken = false
            lastKey = lastGiven
        }
        actions.append(.decode(StripDecoder.Strip(
            units: strip.units.map(\.bytes), place: strip.place, timeStamp: strip.timeStamp,
            arrival: strip.firstArrival, hostTime: hostTime, isBehindLoss: isBehindLoss
        )))
    }

    /// No strip follows of a picture behind a loss, or with one in it. What the
    /// decoder got of it is shown, with the old rows for the rest.
    private mutating func patch(_ end: VideoPictureEnd, _ index: Int, _ actions: inout [Action]) {
        guard goesOnBehindLoss, !isChainBroken, let picture = given.last, picture.timeStamp == end.timeStamp,
              let lost = end.lost else { return }
        let missing = (0..<ARDNumbers.MediaType.strips).filter { !picture.places.contains($0) }
        guard !missing.isEmpty else { return }
        given[given.count - 1].hasOldRows = true
        given[given.count - 1].lacksStrips = true
        given[given.count - 1].isPatched = !rounds[index].ledger.heldBack.union(lost).isDisjoint(with: missing)
        actions.append(.leftOut(missing, of: end.timeStamp))
    }

    // MARK: The decoder

    /// A picture has come out of the decoder, with all that it was given of it.
    mutating func decoded(_ timeStamp: UInt32, at now: UInt64, _ actions: inout [Action]) -> Verdict {
        guard !isOver, let at = given.firstIndex(where: { $0.timeStamp == timeStamp }) else { return .drop }
        advance(to: now)
        let picture = given[at]
        given.removeFirst(at + 1)
        guard !isChainBroken, picture.number >= firstGood else { return .drop }
        if !picture.lacksStrips {
            roundWithRows = picture.round
        } else if picture.round != roundWithRows {
            // Nothing of this video has been shown yet.
            return .drop
        }
        counted.pictures += 1
        if picture.isPatched { counted.picturesPatched += 1 }
        // One of which the Mac goes on leaving out the same part is no picture
        // that makes good what was asked for (row 113).
        if !picture.hasOldRows { troubledSince = nil }
        guard let leading, picture.round == rounds[leading].number, !rounds[leading].isShown else {
            return .show(isFirst: false)
        }
        rounds[leading].isShown = true
        let isForRate = rounds[leading].isForRate
        firstPictureDue = nil
        startSilence()
        if let next = held {
            held = nil
            begin(next, at: now, &actions)
        }
        // The size and the display are what they were.
        return .show(isFirst: !isForRate)
    }

    /// The decoder says that it needs a key picture, because of a strip of the
    /// picture with this time stamp.
    mutating func decoderIsInTrouble(_ trouble: StripDecoder.Trouble, about timeStamp: UInt32, at now: UInt64,
                                     _ actions: inout [Action]) {
        let isRefusal = isRefusalBehindLoss(trouble, about: timeStamp, &actions)
        // For a loss that is known one is asked for anyway, and what is
        // wrong behind the next one is said again. Rows that are only old
        // (row 113) are no loss, and the request for them may come to nothing.
        guard !isOver, !isChainBroken, isRefusal || leader?.assembler.followsKnownLoss == false else { return }
        advance(to: now)
        // It speaks of a strip that it was given some time ago. If a key strip
        // has been given to it since, or a later picture has come out whole,
        // all is well again.
        guard let picture = given.last(where: { $0.timeStamp == timeStamp }), picture.number >= lastKey else { return }
        isChainBroken = true
        lossCame(Self.reason(for: trouble))
    }

    /// What the trouble says of the strips that it has: nothing can be continued
    /// before the next key picture. If a strip that it got behind a loss was the
    /// first that it refused, it is a decoder with which that does not work.
    private mutating func isRefusalBehindLoss(_ trouble: StripDecoder.Trouble, about timeStamp: UInt32,
                                              _ actions: inout [Action]) -> Bool {
        guard !isOver, goesOnBehindLoss, let picture = given.last(where: { $0.timeStamp == timeStamp }),
              picture.key > troubledKey else { return false }
        troubledKey = picture.key
        if picture.key == lastKey, let index = rounds.firstIndex(where: { $0.number == picture.round }) {
            rounds[index].ledger.forget()
        }
        guard picture.isBehindLoss, trouble.isRefusal else { return false }
        goesOnBehindLoss = false
        actions.append(.waitsBehindLoss(trouble))
        return true
    }

    // MARK: What goes to the Mac

    /// Whether to ask. Nothing is asked for between a display request and the
    /// new video (27).
    private var needsKeyPicture: Bool {
        guard !isDisplayChanging, let leader else { return false }
        return leader.assembler.needsKeyPicture || leader.hasLostTail || leader.hasBegun && isChainBroken
    }

    /// Row 68, seen from the packets: they come, something is missing, and no
    /// picture can be shown for too long. That is a bad network. What is whole
    /// and cannot be decoded is the decoder's to tell, and sooner. Before the
    /// first picture of a size, 29.4's own wait holds.
    private mutating func lookForTrouble(_ actions: inout [Action]) {
        if needsKeyPicture { troubledSince = troubledSince ?? motion }
        guard let troubledSince, !isDisplayChanging, leader?.isShown == true else { return }
        if motion - troubledSince >= limits.noPictureWait { fail(.stopped, &actions) }
    }

    /// Without a network a request goes no sooner than the next report.
    private func requestDue(for source: UInt32) -> UInt64 {
        max(requests.due(for: source, isCutOff: isCutOff), isCutOff ? nextReport.picture ?? 0 : 0)
    }

    private mutating func ask(_ actions: inout [Action]) {
        guard needsKeyPicture, names.picture != nil, let source = leader?.source,
              time >= requestDue(for: source) else { return }
        counted.requests[reason ?? lastReason, default: 0] += 1
        send(on: .picture, asking: requests.next(for: source, at: time), &actions)
    }

    /// The reports that are due, and the packets that open a way through a
    /// router (21.2, item 4).
    private mutating func report(_ actions: inout [Action]) {
        for channel in MediaChannel.allCases {
            if let next = nextReport[channel], time >= next, names[channel] != nil { send(on: channel, &actions) }
            if let next = nextOpening[channel], time >= next {
                nextOpening[channel] = MediaOrder.later(time, by: limits.openingSpacing)
                send(on: channel, &actions)
            }
        }
    }

    /// A report on this flow, with a request behind it or without.
    private mutating func send(on channel: MediaChannel, asking request: ReportPackets.Request? = nil,
                               _ actions: inout [Action]) {
        // With the keys the Mac uses there now.
        guard let round = rounds.last(where: { $0.isHeard[channel] }) ?? leader else { return }
        let report = ReportPackets.datagram(from: names[channel] ?? strangers[channel], name: name,
                                            blocks: receptions[channel].blocks(at: time), asking: request)
        if isHeard[channel] { nextReport[channel] = MediaOrder.later(time, by: limits.reportSpacing) }
        if let packet = round.sealers[channel].seal(report) { actions.append(.send(packet, channel)) }
    }
}
