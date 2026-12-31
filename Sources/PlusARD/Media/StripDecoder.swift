import CoreVideo
import Foundation
import PlusRFB
import RemoteCore
import Synchronization
import VideoToolbox

/// Turns the strips of a video stream into whole pictures
/// (docs/protocol/ard.md 24.2, 24.3 and 25).
///
/// One decoder reads the strips of all sources in turn, because a strip may
/// be predicted from one of another source. The strips of one moment become
/// one `RemoteVideoPicture`, and only when all of them are there, or no more of
/// it is to come: the Mac left out the rest (24.2), or it is lost, or held back
/// for a loss (26.3, item 14). Then the picture has the old rows there.
///
/// Nobody waits for anybody. `decode` and the other calls return at
/// once. The rules run on this actor's queue, which nothing ever blocks; the
/// system's decoder, which does block, is called on the queue of
/// `DecoderLane`. `tell` is called on this actor's queue, one event after the
/// other, and has to return at once.
///
/// Everything here comes from a host that may be hostile: the number and the
/// size of what waits, how often a decoder is made and how long errors are
/// borne all have their bound in `ARDLimits`.
actor StripDecoder {
    /// One strip as it came, whole.
    struct Strip: Sendable {
        /// Its units in decoding order, each with its own header of 2 bytes
        /// and nothing in front. Parameter sets are among them where the
        /// host sent them.
        var units: [[UInt8]]
        /// Its place in the picture, 0 at the top.
        var place: Int
        /// The time stamp of its packets: the strips of one picture have the
        /// same.
        var timeStamp: UInt32
        /// When its first packet arrived, in nanoseconds on the clock of
        /// `RFBOptions.clock`.
        var arrival: UInt64
        /// `timeStamp` as a time that a sink can count with.
        var hostTime: RemoteVideoPicture.HostTime?
        /// Something in front of it is lost, and it lacks nothing all the same (26.3,
        /// item 14).
        var isBehindLoss = false

        /// Whether decoding can start with it (25.1).
        var isKeyPicture: Bool {
            units.contains { (16...23).contains(StripDecoder.type(of: $0)) }
        }
        fileprivate var byteCount: Int { units.reduce(0) { $0 + $1.count } }
    }

    enum Event: Sendable {
        /// The next picture to show.
        case picture(RemoteVideoPicture)
        /// Nothing more can be decoded until a key picture comes. Said for
        /// every strip that is in trouble, so that a request that was lost is
        /// made again; whoever sends the requests keeps their pace (section
        /// 32, row 84). On a still screen no strip comes and nothing is said,
        /// so he sees by himself that the last picture has a hole (24.2), and
        /// repeats a request that brought nothing (26.3).
        ///
        /// With the time stamp of the strip's picture: when this is heard, a
        /// key picture may be here already that came after it.
        case needsKeyPicture(Trouble, of: UInt32)
        /// Video cannot go on in this session. The last event.
        case failed(Failure)
    }

    /// Why a strip was lost.
    enum Trouble: Sendable, Equatable {
        /// The system's error, or 0 when it dropped the strip without one.
        case decoder(OSStatus)
        /// No parameter sets have come yet that can be read.
        case noFormat
        /// A new session is due, and the last one is too young (25.4).
        case sessionPause
        /// Strips came faster than they were decoded (row 69).
        case fellBehind
        /// The system decoded strips and did not hand them out (25.4). Never
        /// a reason to ask for a key picture, only one to end video.
        case withheld
        /// The strip has no place in a picture of the video's size, or
        /// what was decoded is smaller than the stream said.
        case unfitting

        /// Whether the decoder was there and would not have the strip. A device
        /// may say of one that builds on something missing that its decoder has
        /// failed, so that counts too (26.3, item 14).
        var isRefusal: Bool {
            guard case .decoder(let status) = self else { return false }
            return ![kVTInvalidSessionErr, kVTVideoDecoderNotAvailableNowErr, kVTCouldNotFindVideoDecoderErr]
                .contains(status)
        }
    }

    /// Why Standard mode has to take over (29.4).
    enum Failure: Sendable, Equatable {
        /// The system has no decoder for this stream, also not after waiting
        /// where that can help.
        case cannotDecode(OSStatus)
        /// The decoder was not to be had, also not after waiting.
        case unavailable
        /// Row 68: for too long, no whole picture. The last trouble.
        case unreadable(Trouble)
        /// Row 67: strips of this size do not make up a picture of the
        /// video's.
        case wrongSize(width: Int, height: Int)
    }

    /// A picture some of whose strips have been given to the decoder.
    private struct OpenPicture {
        let number: Int
        let shape: Shape
        let timeStamp: UInt32
        let hostTime: RemoteVideoPicture.HostTime?
        /// The arrival of the strip that came first.
        var arrival: UInt64
        /// The places given to the decoder.
        var given: Set<Int> = []
        /// How many of those are still inside.
        var inside = 0
        var pixels: [Int: CVPixelBuffer] = [:]
        /// The places of which no strip comes, once it is known: nothing else is
        /// to come.
        var leftOut: Set<Int> = []
    }

    /// A strip that waits for the decoder.
    private struct Waiting {
        let strip: Strip
        /// The size that `expect` named right in front of it.
        let newSize: RemotePixelSize?
        /// When it began to wait, on `stripClock`.
        let since: UInt64
        /// It is the last strip of its picture, and these places were left out.
        var leftOut: Set<Int> = []
    }

    /// Counts time in which strips come. It stands still while none do, as on a
    /// screen on which nothing moves.
    private struct StripClock {
        private(set) var time: UInt64 = 0
        private var last: UInt64?

        mutating func stripCame(at now: UInt64, limits: ARDLimits) {
            if let last, now > last { time += min(now - last, limits.troubleGap) }
            last = now
        }
    }

    /// How strips of the current format make up a picture.
    private struct Shape: Equatable {
        /// Which video, by the calls of `expect`: rows of the one before are of
        /// no use, though its size may be the same.
        let video: Int
        let size: RemotePixelSize
        let matrix: RemoteVideoPicture.Matrix
        let count: Int
        /// The rows of a strip. All of them are shown, but for the last strip,
        /// which hangs over the lower edge with what is too much (24.3).
        let rows: Int
    }

    nonisolated let queue = DispatchSerialQueue(label: "plusard.strips", qos: .userInteractive)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let limits: ARDLimits
    private let clock: @Sendable () -> UInt64
    private let tell: @Sendable (Event) -> Void
    nonisolated let lane: DecoderLane
    /// Set by `end()` on the caller's thread, so that nothing is told after
    /// it, however much is still on its way.
    private nonisolated let isSilent = Atomic<Bool>(false)

    private var size: RemotePixelSize
    /// The size that `expect` named last, until the next strip comes, ...
    private var namedSize: RemotePixelSize?
    /// ... and from when that strip has its turn, until parameter sets come
    /// that fit it. What waited in front of the strip is older than the size.
    private var nextSize: RemotePixelSize?
    private var video = 0
    private var sets = ParameterSets()
    private var format: StripFormat?
    /// How the strips of `format` lie. Nil when they fit no size.
    private var shape: Shape?

    private var waiting: [Waiting] = []
    private var waitingBytes = 0
    /// After falling behind: what comes before the next key picture is let
    /// go.
    private var skipsToKeyPicture = false
    /// Strips given to the lane that have not come back.
    private var inside = 0
    /// In the order of the stream. The last one may still get strips.
    private var pictures: [OpenPicture] = []
    private var lastPicture = 0

    /// The session the next strip wants, by number.
    private var session = 1
    /// How often the decoder was not available since the last picture.
    private var unavailable = 0
    /// For row 69.
    private var stripClock = StripClock()
    /// For row 68, which strips behind a loss make no shorter: this one stands still
    /// for them too.
    private var troubleClock = StripClock()
    /// Since when there has been trouble and no picture, on the second one.
    private var troubleSince: UInt64?
    /// No whole picture of this size has come yet.
    private var isBeginning = true
    /// The strips of the picture told last, by their places: the old rows for
    /// what the next one lacks. Before the first one, what has come.
    private var shown: (shape: Shape, pixels: [Int: CVPixelBuffer])?
    private var isOver = false

    /// `size`: the size of the video in pixels, which is the display's logical
    /// size times its own scale, and not the size in pixels that the layout
    /// names: that one follows the host scale (24.3).
    init(
        size: RemotePixelSize,
        limits: ARDLimits = .standard,
        clock: @escaping @Sendable () -> UInt64 = RFBOptions.standard.clock,
        make: @escaping DecoderMaker = VideoToolboxSession.hardware,
        tell: @escaping @Sendable (Event) -> Void
    ) {
        self.size = size
        self.limits = limits
        self.clock = clock
        self.tell = tell
        lane = DecoderLane(make: make, spacing: limits.decoderSessionSpacing, clock: clock)
    }

    // MARK: From outside, on any thread

    /// The next strip in decoding order.
    nonisolated func decode(_ strip: Strip) {
        queue.async { self.assumeIsolated { $0.take(strip) } }
    }

    /// No more strips follow of the picture that was given last: the Mac left
    /// these out (24.2), or they are lost or held back for a loss (26.3, item 14).
    /// Its rows there are those of the picture before it. Without this call a
    /// picture that lacks a strip is not told.
    nonisolated func leaveOut(_ places: [Int], of timeStamp: UInt32) {
        queue.async { self.assumeIsolated { $0.take(leftOut: Set(places), of: timeStamp) } }
    }

    /// The video gets another size, as in `init`. It holds from the next
    /// parameter sets on that fit it: they come with each change of size
    /// (24.1). Until then everything still has the old one, also a key picture
    /// that was on its way when the size changed, with sets of its own. What
    /// was given before this call has it in any case, however long it waits.
    ///
    /// The strips do not say which stream they belong to, and the caller
    /// knows it: a new size comes with a new group of sources (27). So he
    /// calls this when the first strip of the new group is there, right in
    /// front of it, and holds back:
    ///
    /// - every strip of the old group from then on. Its sets do not fit the
    ///   new size, and once the new one holds, that ends video. Or they do fit
    ///   it, as strips of 352 rows make up 1,408 rows and 1,344 as well: then
    ///   an old key picture is taken for the new stream's, and is shown cut
    ///   until that one's own comes. Neither can be told from here;
    /// - a further size until the first picture of this one has been told (27,
    ///   item 5). Only one is remembered, and the sets of a size that was
    ///   passed over fit neither the last one nor the next, which ends video.
    nonisolated func expect(size: RemotePixelSize) {
        queue.async { self.assumeIsolated { $0.namedSize = size } }
    }

    /// No more video. No event begins after this returns; one that is being
    /// told on the queue at this moment may still be under way. What is
    /// inside the decoder is finished and let go in its own time.
    nonisolated func end() {
        isSilent.store(true, ordering: .sequentiallyConsistent)
        queue.async { self.assumeIsolated { $0.close() } }
    }

    // MARK: What waits (row 69)

    private func take(_ strip: Strip) {
        guard !isOver else { return }
        let now = clock()
        stripClock.stripCame(at: now, limits: limits)
        if !strip.isBehindLoss { troubleClock.stripCame(at: now, limits: limits) }
        let next = Waiting(strip: strip, newSize: namedSize, since: stripClock.time)
        namedSize = nil
        if skipsToKeyPicture {
            guard strip.isKeyPicture else {
                reach(next)
                return trouble(.fellBehind, of: strip.timeStamp)
            }
            skipsToKeyPicture = false
        }
        waiting.append(next)
        waitingBytes += strip.byteCount
        pump()
        if tooMuchWaits { catchUp() }
    }

    private func take(leftOut places: Set<Int>, of timeStamp: UInt32) {
        guard !isOver else { return }
        if let last = waiting.indices.last {
            if waiting[last].strip.timeStamp == timeStamp { waiting[last].leftOut = places }
        } else if let last = pictures.indices.last, pictures[last].timeStamp == timeStamp {
            pictures[last].leftOut = places
            // Its last strip may be out already.
            tellIfComplete(last)
        }
    }

    /// Whether every strip that came has been dealt with.
    var isEmpty: Bool { waiting.isEmpty && inside == 0 }
    /// How many pictures are not whole yet.
    var openPictures: Int { pictures.count }

    /// What came at once behind a pause of the line is decoded, though much of it
    /// will never be shown: later strips build on it, and to let it go would
    /// cost a key picture. The time ends that for a decoder that is too slow for
    /// good. One that is only a little quicker than the stream does not reach it,
    /// and its pictures stay late until it has caught up (26.3, item 13).
    private var tooMuchWaits: Bool {
        waiting.count > limits.stripsWaiting || waitingBytes > limits.stripBytesWaiting
            || waiting.first.map { stripClock.time - $0.since > limits.stripWait } == true
    }

    /// The decoder is too slow for the stream. A key picture starts afresh
    /// for all strips (24.2), so nothing is lost by beginning at the newest
    /// one, and nothing after a hole can be decoded without one.
    private func catchUp() {
        if let newest = waiting.lastIndex(where: \.strip.isKeyPicture), newest > 0 {
            letGo(newest)
            // Nothing to ask for, but trouble all the same: a decoder that
            // never answers would let the picture stand still for good.
            if isTooMuch(.fellBehind) { return }
        }
        guard tooMuchWaits, let newest = waiting.last?.strip else { return }
        letGo(waiting.count)
        skipsToKeyPicture = true
        trouble(.fellBehind, of: newest.timeStamp)
    }

    /// The first `count` strips that wait are not decoded. Parameter sets
    /// among them, and a new size, still hold for what comes after.
    private func letGo(_ count: Int) {
        waiting.prefix(count).forEach(reach)
        waiting.removeFirst(count)
        waitingBytes = waiting.reduce(0) { $0 + $1.strip.byteCount }
    }

    private func pump() {
        while !isOver, inside < limits.stripsInDecoder, !waiting.isEmpty {
            let next = waiting.removeFirst()
            waitingBytes -= next.strip.byteCount
            reach(next)
            give(next.strip, leftOut: next.leftOut)
        }
    }

    /// A strip has its turn, to be decoded or let go: what it changes for
    /// itself and for those behind it.
    private func reach(_ next: Waiting) {
        if let newSize = next.newSize {
            nextSize = newSize
            // The old stream's trouble is not the new one's.
            troubleSince = nil
        }
        takeSets(of: next.strip)
    }

    // MARK: Into the decoder

    private func give(_ strip: Strip, leftOut: Set<Int>) {
        // A unit without a whole header has no type and is no unit.
        let units = strip.units.filter { $0.count >= 2 && !ParameterSets.types.contains(Self.type(of: $0)) }
        guard !units.isEmpty else { return }

        guard let format else { return trouble(.noFormat, of: strip.timeStamp) }
        guard let shape else { return finish(.wrongSize(width: format.width, height: format.height)) }
        guard (0..<shape.count).contains(strip.place) else { return trouble(.unfitting, of: strip.timeStamp) }

        let number = open(strip, shape)
        if !leftOut.isEmpty { pictures[pictures.count - 1].leftOut = leftOut }
        let session = session
        let (place, timeStamp) = (strip.place, strip.timeStamp)
        inside += 1
        lane.decode(DecoderLane.Job(units: units, format: format, session: session)) { result in
            self.queue.async {
                self.assumeIsolated {
                    $0.took(result, place: place, picture: number, of: timeStamp, session: session)
                }
            }
        }
    }

    /// The strip's parameter sets, which may be the old ones again. Sets that
    /// fit both sizes are taken for the new one: which they were made for
    /// cannot be seen, and to go by the height a strip should have would rest
    /// on a rule that was found at three sizes (24.3). Where it did not hold,
    /// the new stream would keep the old size.
    private func takeSets(of strip: Strip) {
        let found = strip.units.filter { ParameterSets.types.contains(Self.type(of: $0)) }
        guard !found.isEmpty else { return }
        if sets.take(found, limits: limits) {
            // When the new ones cannot be read, the last ones do not hold
            // either: what follows was not made for them.
            format = sets.whole.flatMap(StripFormat.init(sets:))
        }
        guard let format else { return }
        if let nextSize, let new = fit(format, nextSize, video: video + 1) {
            video += 1
            size = nextSize
            self.nextSize = nil
            shape = new
            isBeginning = true
        } else {
            shape = fit(format, size, video: video)
        }
    }

    /// Row 67: how strips of this format make up a picture of this size; nil
    /// when they do not. There are as many as it takes to cover its height
    /// (24.2 and 24.3).
    private func fit(_ format: StripFormat, _ size: RemotePixelSize, video: Int) -> Shape? {
        guard format.width == size.width, format.height > 0, size.height > 0 else { return nil }
        let count = (size.height - 1) / format.height + 1
        guard count <= RemoteVideoPicture.maximumStripCount,
              format.height - ((size.height - 1) / count + 1) <= limits.stripPaddingRows else { return nil }
        return Shape(video: video, size: size, matrix: format.matrix, count: count, rows: format.height)
    }

    /// The number of the picture the strip belongs to: the last one, or a new
    /// one when the time stamp or the shape is another or the place is taken.
    private func open(_ strip: Strip, _ shape: Shape) -> Int {
        if let last = pictures.indices.last, pictures[last].number == lastPicture,
           pictures[last].timeStamp == strip.timeStamp, pictures[last].shape == shape,
           !pictures[last].given.contains(strip.place) {
            pictures[last].given.insert(strip.place)
            pictures[last].inside += 1
            pictures[last].arrival = min(pictures[last].arrival, strip.arrival)
            return lastPicture
        }
        lastPicture += 1
        pictures.append(OpenPicture(number: lastPicture, shape: shape, timeStamp: strip.timeStamp,
                                    hostTime: strip.hostTime, arrival: strip.arrival, given: [strip.place],
                                    inside: 1))
        return lastPicture
    }

    // MARK: Out of the decoder

    private func took(_ result: DecodedStrip, place: Int, picture number: Int, of timeStamp: UInt32, session: Int) {
        inside -= 1
        guard !isOver else { return }
        if let index = pictures.firstIndex(where: { $0.number == number }) {
            pictures[index].inside -= 1
            if case .pixels(let pixels) = result { pictures[index].pixels[place] = pixels }
            if !tellIfComplete(index) { letGoOlder(than: number) }
        }
        switch result {
        case .pixels: break
        // What comes after it can be decoded, so nothing is asked for.
        case .withheld: _ = isTooMuch(.withheld)
        case .tooSoon: trouble(.sessionPause, of: timeStamp)
        case .failed(let status): failed(status, of: timeStamp, session: session)
        }
        pump()
    }

    /// Tells a picture that has all its strips, or all that are to come.
    @discardableResult
    private func tellIfComplete(_ index: Int) -> Bool {
        var picture = pictures[index]
        guard picture.pixels.count + picture.leftOut.count == picture.shape.count else { return false }
        // What is older would come too late now.
        pictures.removeFirst(index + 1)
        if let shown, shown.shape == picture.shape {
            for place in picture.leftOut { picture.pixels[place] = shown.pixels[place] }
        }
        if picture.pixels.count == picture.shape.count {
            deliver(picture)
        } else {
            // Right behind the start or a new video there are no old rows. What
            // is on the screen stays, and these wait for the rest.
            shown = (picture.shape, picture.pixels)
        }
        return true
    }

    /// An older picture with nothing inside will not get whole any more.
    /// Nothing is told of it. For a strip that came and failed, the decoder's
    /// error is; one that was withheld is no trouble by itself. And whether one
    /// that never came was lost, or the Mac left it out, only the receiver
    /// knows, which sees the packets (24.2).
    private func letGoOlder(than number: Int) {
        pictures.removeAll { $0.number < number && $0.inside == 0 }
    }

    private func deliver(_ whole: OpenPicture) {
        let shape = whole.shape
        let strips = whole.pixels.sorted { $0.key < $1.key }.map { place, pixels in
            RemoteVideoPicture.Strip(
                pixels: pixels, firstRow: place * shape.rows,
                rowCount: place == shape.count - 1 ? shape.size.height - place * shape.rows : shape.rows
            )
        }
        guard let picture = RemoteVideoPicture(
            pixelWidth: shape.size.width, pixelHeight: shape.size.height, strips: strips, matrix: shape.matrix,
            timeStamp: whole.timeStamp, arrivalTime: TimeInterval(whole.arrival) / 1_000_000_000,
            hostTime: whole.hostTime
        ) else { return trouble(.unfitting, of: whole.timeStamp) }
        troubleSince = nil
        isBeginning = false
        unavailable = 0
        shown = (shape, whole.pixels)
        say(.picture(picture))
    }

    /// The table of section 25.4.
    private func failed(_ status: OSStatus, of timeStamp: UInt32, session failed: Int) {
        switch Remedy(status) {
        case .keyPicture:
            break
        case .newSession(let isUnavailable):
            // Every strip inside fails with a session: one new one is enough.
            guard failed == session else { break }
            if isUnavailable {
                unavailable += 1
                guard unavailable <= limits.unavailableDecoderTries else {
                    return finish(status == kVTVideoDecoderNotAvailableNowErr ? .unavailable : .cannotDecode(status))
                }
            }
            session += 1
        case .none:
            return finish(.cannotDecode(status))
        }
        trouble(.decoder(status), of: timeStamp)
    }

    /// What helps against an error of the decoder's.
    enum Remedy: Equatable {
        case keyPicture
        case newSession(isUnavailable: Bool)
        case none

        init(_ status: OSStatus) {
            switch status {
            case kVTInvalidSessionErr, kVTVideoDecoderMalfunctionErr, kVTSessionMalfunctionErr:
                self = .newSession(isUnavailable: false)
            // The second is also what may come when the hardware is busy.
            case kVTVideoDecoderNotAvailableNowErr, kVTCouldNotFindVideoDecoderErr:
                self = .newSession(isUnavailable: true)
            case kVTVideoDecoderUnsupportedDataFormatErr, kVTFormatDescriptionChangeNotSupportedErr:
                self = .none
            default:
                self = .keyPicture
            }
        }
    }

    // MARK: Telling

    private func trouble(_ trouble: Trouble, of timeStamp: UInt32) {
        guard !isOver, !isTooMuch(trouble) else { return }
        say(.needsKeyPicture(trouble, of: timeStamp))
    }

    /// Row 68: whether strips that did come have been in trouble for too long
    /// without a whole picture, and video is over. The first one of a size has
    /// longer. Without a timer: when no strips come at all, or some are lost,
    /// the receiver's own waits are what ends video (29.4).
    private func isTooMuch(_ trouble: Trouble) -> Bool {
        let since = troubleSince ?? troubleClock.time
        troubleSince = since
        let wait = isBeginning || nextSize != nil ? limits.undecodedFirstWait : limits.undecodedWait
        guard troubleClock.time - since >= wait else { return false }
        finish(.unreadable(trouble))
        return true
    }

    private func finish(_ failure: Failure) {
        guard !isOver else { return }
        close()
        say(.failed(failure))
    }

    private func close() {
        guard !isOver else { return }
        isOver = true
        waiting = []
        pictures = []
        shown = nil
        lane.end()
    }

    private func say(_ event: Event) {
        guard !isSilent.load(ordering: .sequentiallyConsistent) else { return }
        tell(event)
    }

    /// Bits 1 to 6 of a unit's first byte (25.1), or 64, which no unit has,
    /// for one without a byte.
    static func type(of unit: [UInt8]) -> Int {
        unit.first.map { Int($0 >> 1 & 63) } ?? 64
    }
}

/// The parameter sets that hold now, with the bounds of section 32, row 66.
struct ParameterSets {
    /// The three types a description needs, in the order it takes them
    /// (docs/protocol/ard.md 25.1).
    static let types = 32...34

    private var byType: [Int: [[UInt8]]] = [:]

    /// Takes the sets that came with one strip. A type that is among them
    /// replaces what there was of it; a type that is not, stays. A set that
    /// is too long is left out, and when there would be too many in all,
    /// none is taken. False when nothing changed.
    mutating func take(_ found: [[UInt8]], limits: ARDLimits) -> Bool {
        let usable = found.filter { $0.count <= limits.parameterSetBytes }
        let new = byType.merging(Dictionary(grouping: usable, by: StripDecoder.type(of:))) { $1 }
        guard new != byType, new.values.reduce(0, { $0 + $1.count }) <= limits.parameterSetsKept else { return false }
        byType = new
        return true
    }

    /// All of them, or nil when there is not one of each type.
    var whole: [[UInt8]]? {
        guard Self.types.allSatisfy({ byType[$0] != nil }) else { return nil }
        return Self.types.flatMap { byType[$0] ?? [] }
    }
}
