/// Decides when the client asks the server for more: events in, actions out,
/// with no clock and no socket of its own (docs/protocol/rfb.md, sections
/// 12.4, 13.3 and 13.4).
///
/// In ordinary running the next incremental request goes out as soon as an
/// update's header arrives, before any rectangle is read. A server sends an
/// update only in answer to a request, and this way it always holds one that
/// was made after its latest update began: the link is never idle.
///
/// A Mac is asked later (`hostLosesEarlyRequests`): when the update has been
/// read to its last byte, and never while one is being read. By all that was
/// seen a Mac loses a request that reaches it while it still writes the
/// update before, and behind a link slower than its pictures the early
/// request always does (rfb.md 13.3, 18.9). The late one does not wait for
/// the decoder.
///
/// The whole picture comes first (rfb.md 13.3). A Mac answers only the
/// latest request it holds, so a request for everything that another
/// request follows before the Mac has begun to answer it is lost. So, from a
/// request for everything on, nothing but such a request goes out until its
/// picture is there as far as the client can tell: until the area of the
/// pixel rectangles that arrive (CopyRect included, pointer shapes and the
/// other pseudo-encodings not) adds up to the area asked for. The request a
/// header held back for it goes out at the header of the rectangle that
/// completes the sum, and to a Mac at that update's end. An update that
/// began after the request for everything left, and so could answer it, and
/// that ends without the picture (the pointer alone, or a part) brings the
/// request for everything again, at most `fullRequestRepeats` times for one
/// picture; the area counted stays counted. After that the client goes on
/// with incremental requests, so that a host that never covers the area can
/// neither stall the client nor be asked for everything without end. At the
/// start the request for everything goes out alone.
///
/// Two brakes are added (rfb.md 13.3; 19, row 32). A request is held back
/// while two updates are received and not yet on screen, and goes out when
/// the earlier one has been shown: asking for more while the decoder is
/// behind only fills memory. And requests go out at most 120 times a second,
/// which matters only for a server that answers every request at once. By
/// our own count never more than two are outstanding.
///
/// In request mode every update leads to a request: at its header, at its
/// end, owed, or held back for the picture. An owed request means either
/// that two updates are in the pipeline, and then the earlier one's
/// `updateFinished` asks again, or that a wake-up was asked for, and then
/// `timerFired` does. A request held back for the picture goes out at the
/// rectangle that completes it or when the update ends; when instead a
/// request for everything left during the update, the server was sent that
/// one after the update began. The tests play this in random order.
///
/// That is enough for a host that answers what it was asked. It is not for
/// one that lost the request: then the client waits for the host and the
/// host for the client, and the picture is frozen for good. So there is a
/// net (rfb.md 13.4). When no byte has come for a while, the request goes
/// out again, after a longer silence each time (row 39): the incremental
/// one, or the one for everything when that one is due or its picture has
/// not come. A still screen is silent too, so silence proves nothing, and
/// the net has to cost next to nothing there. The first wait for the
/// picture of a request for everything is longer, since a host can take a
/// while to begin it. A byte from the host, a request of the ordinary kind
/// and the person's own input (`inputSent`) make the wait short again. The
/// net never asks while an update is being read, while a brake holds a
/// request back, or when the host drives the updates.
///
/// A change of size makes the next request one for everything (rfb.md 8.2),
/// and starts the count again for a new picture of the new size, also when
/// the old one was still on its way. That request leaves when the update that
/// holds the change ends, and not before, whatever else would send a request
/// meanwhile; then under the same three limits as every other. A host that
/// changes the size a thousand times in one update gets one request for
/// everything, not a thousand. A session driver can ask for the same between
/// two updates: then it is the next request, whenever that leaves.
///
/// The second half is continuous updates (rfb.md 12.4): once a server has
/// shown both a fence and its announcement, the client turns them on and
/// stops asking; it turns them off again, for good, when the server is seen
/// to run ahead of the screen (row 26). That half is reached only through
/// `serverFenceSeen` and `endOfContinuousUpdates`, and nothing calls those
/// until the client lists Fence and ContinuousUpdates and reads their two
/// messages. Until then a connection never leaves request mode.
///
/// Every number comes from `RFBLimits` (rows 26, 32 and 39), so a test can
/// lower one.
struct FlowController {
    enum Mode: Sendable, Equatable {
        case requests
        case continuous
    }

    enum Action: Sendable, Equatable {
        /// A FramebufferUpdateRequest for the whole framebuffer as it is
        /// now.
        case request(incremental: Bool)
        /// EnableContinuousUpdates with flag 1, for the whole framebuffer.
        case enableContinuous
        /// EnableContinuousUpdates with flag 0.
        case disableContinuous
        /// Call `timerFired` after this long, or sooner.
        case wake(afterNanoseconds: UInt64)
    }

    /// The picture a request for everything asks for, while it has not come
    /// as far as the client can tell (rfb.md 13.3).
    struct Picture: Sendable, Equatable {
        /// The pixels asked for.
        let area: Int
        /// The pixels of the rectangles that arrived since the count began,
        /// never more than `area`.
        var counted = 0
        /// How often the request for everything was sent again for it.
        var repeats = 0
        /// An update began after the latest request for everything left, so
        /// the one that ends next could be its answer.
        var answerBegan = false
    }

    private(set) var mode = Mode.requests
    /// Requests sent and not yet matched by an update header. Our count, an
    /// upper estimate: one update may answer several requests (rfb.md 13.2).
    private(set) var outstanding = 0
    /// Updates whose header has arrived and whose end call has not
    /// returned.
    private(set) var inPipeline = 0
    /// A request is wanted and was held back by a brake.
    private(set) var owed = false
    /// The next request asks for everything: the size changed (rfb.md 8.2,
    /// step 5), or the picture did not come.
    private(set) var fullRequestOwed = false
    /// The picture the client waits for, if any. While there is one, nothing
    /// but a request for everything goes out.
    private(set) var picture: Picture?
    /// An update header's request was held back for the picture.
    private(set) var heldForPicture = false
    /// The size changed in the update that is being read: its request for
    /// everything waits for the update's end, whatever else would send it.
    /// Never set between two updates, where no end would come.
    private(set) var sizeChangedInUpdate = false
    /// An update's header has arrived and its last byte has not.
    private(set) var isUpdateOpen = false
    /// The host loses a request made while it writes an update
    /// (`hostLosesEarlyRequests`).
    private(set) var asksWhenRead = false

    /// When the host's last bytes arrived.
    private var lastByteAt: UInt64 = 0
    /// How long the host has to be silent now before the net asks again.
    private var silence: UInt64
    /// When the net looks next: a wake-up is asked for until then, or it
    /// waits for the next byte or request (`.max`). Nil until the link has
    /// reported the session's first bytes.
    private var nextLook: UInt64?

    private var lastRequestAt: UInt64 = 0
    private var fenceSeen = false
    private var continuousAnnounced = false
    /// The server ran ahead once: requests for the rest of the connection.
    private var continuousAbandoned = false
    /// The host sends updates by itself and nothing stops it
    /// (`hostDrivesUpdates(canStop: false)`).
    private(set) var hostCannotStop = false
    /// The host sends updates by itself (`hostDrivesUpdates`): a change of
    /// size asks for nothing here.
    private(set) var hostDriven = false

    private let maxOutstanding: Int
    private let maxInPipeline: Int
    private let maxInPipelineContinuous: Int
    private let maxInPipelineWhenPaused: Int
    private let maxRepeats: Int
    /// The least time between two requests, in nanoseconds.
    let minInterval: UInt64
    /// The net's first wait, the first one for the picture of a request for
    /// everything, and the longest, in nanoseconds. 0: no net.
    private let shortestSilence: UInt64
    private let pictureSilence: UInt64
    private let longestSilence: UInt64

    init(limits: RFBLimits = .standard) {
        maxOutstanding = max(1, limits.requestsOutstanding)
        maxInPipeline = max(1, limits.updatesInPipeline)
        maxInPipelineContinuous = max(1, limits.continuousUpdatesAhead)
        maxInPipelineWhenPaused = max(1, limits.continuousUpdatesAheadWhenPaused)
        maxRepeats = max(0, limits.fullRequestRepeats)
        // 120 a second is 8,333,333 nanoseconds apart. No ceiling when the
        // limit is not a positive number.
        minInterval = limits.requestsPerSecond > 0 ? 1_000_000_000 / UInt64(limits.requestsPerSecond) : 0
        // No net when the limit is not a positive number.
        shortestSilence = limits.silenceMilliseconds > 0
            ? max(minInterval, UInt64(limits.silenceMilliseconds) * 1_000_000) : 0
        longestSilence = max(shortestSilence, UInt64(max(0, limits.silenceMillisecondsMaximum)) * 1_000_000)
        pictureSilence = min(longestSilence,
                             max(shortestSilence, UInt64(max(0, limits.pictureSilenceMilliseconds)) * 1_000_000))
        silence = shortestSilence
    }

    // MARK: Requests

    /// The host is one that loses a request which reaches it while it
    /// writes an update, as a Mac does (rfb.md 13.3). Said before the first
    /// request; it holds for the whole connection.
    mutating func hostLosesEarlyRequests() {
        asksWhenRead = true
    }

    /// After SetEncodings: the request for everything, alone (rfb.md 3.11).
    /// `area`: the pixels it asks for.
    mutating func started(area: Int, now: UInt64) -> [Action] {
        lastRequestAt = now
        outstanding = 1
        picture = area > 0 ? Picture(area: area) : nil
        return [.request(incremental: false)]
    }

    /// The four bytes of an update's header have arrived.
    mutating func updateHeaderArrived(now: UInt64) -> [Action] {
        // An update answers at least one request.
        outstanding = max(0, outstanding - 1)
        inPipeline += 1
        isUpdateOpen = true
        if mode == .continuous, !hostCannotStop, inPipeline >= maxInPipelineContinuous { return abandonContinuous(now) }
        // Unless a request for everything still waits to leave, the latest
        // one has left before this update was seen to begin.
        if !fullRequestOwed { picture?.answerBegan = true }
        return want(now)
    }

    /// The header of a pixel rectangle has been read: Raw, CopyRect,
    /// Hextile or ZRLE, never a pointer shape or another pseudo-encoding.
    /// `area`: its width times its height.
    mutating func rectangleArrived(area: Int, now: UInt64) -> [Action] {
        guard mode == .requests, var waited = picture else { return [] }
        waited.counted += min(max(0, area), waited.area - waited.counted)
        guard waited.counted == waited.area else {
            picture = waited
            return []
        }
        // The picture is there: the request a header held back goes out
        // now, before this rectangle's pixels are read, or at the update's
        // end when the host would lose it now.
        picture = nil
        return heldForPicture ? want(now) : []
    }

    /// An update has been read to its end. Its end call has not been made.
    mutating func updateEnded(now: UInt64) -> [Action] {
        let sizeChanged = sizeChangedInUpdate
        sizeChangedInUpdate = false
        isUpdateOpen = false
        guard mode == .requests else { return [] }
        // A change of size in this update: the run of sizes is over, and its
        // request for everything leaves now, or when a brake lets it.
        if sizeChanged { return want(now) }
        // A request for everything waits already: a brake lets it go, or the
        // next header when the count is full.
        if fullRequestOwed { return owed ? [] : want(now) }
        guard var waited = picture, waited.answerBegan else {
            // The request that the host would have lost at the header.
            return asksWhenRead && picture == nil ? want(now) : []
        }
        // The update that could answer the request for everything has ended
        // without the picture: the pointer alone, or a part.
        if waited.repeats < maxRepeats {
            waited.repeats += 1
            // No update can answer the new request before it has left.
            waited.answerBegan = false
            picture = waited
            fullRequestOwed = true
        } else {
            // A host that never covers the area: on with incremental
            // requests.
            picture = nil
        }
        return want(now)
    }

    /// The decoder's end call for one update has returned.
    mutating func updateFinished(now: UInt64) -> [Action] {
        inPipeline = max(0, inPipeline - 1)
        return owed ? want(now) : []
    }

    /// The wake-up that `.wake` asked for, or an earlier one.
    mutating func timerFired(now: UInt64) -> [Action] {
        let asked = owed ? want(now) : []
        return asked + lookForSilence(now)
    }

    private mutating func want(_ now: UInt64) -> [Action] {
        guard mode == .requests, outstanding < maxOutstanding else {
            owed = false
            return []
        }
        if sizeChangedInUpdate {
            // Not before the update that changed the size has ended, so that
            // a run of changes asks once, for the last size. `updateEnded`
            // asks.
            owed = false
            return []
        }
        if asksWhenRead, isUpdateOpen {
            // The host would lose it. `updateEnded` asks.
            owed = false
            return []
        }
        if picture != nil, !fullRequestOwed {
            // Another request could take the place of the one for
            // everything. The picture or the end of the update sends it.
            owed = false
            heldForPicture = true
            return []
        }
        heldForPicture = false
        if inPipeline >= maxInPipeline {
            // `updateFinished` asks again.
            owed = true
            return []
        }
        let earliest = lastRequestAt &+ minInterval
        if now < earliest {
            owed = true
            return [.wake(afterNanoseconds: earliest - now)]
        }
        owed = false
        outstanding += 1
        return [ask(now)] + look(by: now &+ silence, now)
    }

    /// A request leaves: the one for everything when it is due, or when it
    /// has left before and its picture is awaited. The net's waits begin
    /// again with it.
    private mutating func ask(_ now: UInt64) -> Action {
        let incremental = picture == nil && !fullRequestOwed
        fullRequestOwed = false
        picture?.answerBegan = false
        lastRequestAt = now
        silence = firstSilence
        return .request(incremental: incremental)
    }

    // MARK: The net

    /// Bytes have arrived from the host, and what they held has been told.
    mutating func bytesArrived(now: UInt64) -> [Action] {
        guard mode == .requests, shortestSilence > 0 else { return [] }
        lastByteAt = now
        silence = firstSilence
        // The first bytes of a session: the net begins to look.
        if nextLook == nil { nextLook = .max }
        return look(by: now &+ silence, now)
    }

    /// The person did something: a picture is expected. After a silence the
    /// request leaves again at once, and the net's waits begin short.
    mutating func inputSent(now: UInt64) -> [Action] {
        guard mode == .requests, nextLook != nil else { return [] }
        silence = firstSilence
        let due = silenceEnds
        guard now >= due else { return look(by: due, now) }
        let asked = askAgain(now)
        return asked + look(by: now &+ silence, now)
    }

    /// The first wait as things stand. A host can take a while to begin the
    /// picture of a request for everything, and one that is only slow must
    /// not send it twice.
    private var firstSilence: UInt64 { picture == nil || fullRequestOwed ? shortestSilence : pictureSilence }

    /// The end of the silence that makes the net ask again. A request that
    /// left after the last byte has not had its time yet.
    private var silenceEnds: UInt64 { max(lastByteAt, lastRequestAt) &+ silence }

    /// Asks to be woken no later than `due`, unless that has been asked for.
    private mutating func look(by due: UInt64, _ now: UInt64) -> [Action] {
        guard let next = nextLook, next > due else { return [] }
        nextLook = due
        return [.wake(afterNanoseconds: due - now)]
    }

    private mutating func lookForSilence(_ now: UInt64) -> [Action] {
        guard mode == .requests, let next = nextLook, next < .max else { return [] }
        // Woken for another reason.
        guard now >= next else { return [.wake(afterNanoseconds: next - now)] }
        nextLook = .max
        let due = silenceEnds
        guard now >= due else { return look(by: due, now) }
        let longer = min(2 * silence, longestSilence)
        let asked = askAgain(now)
        silence = max(silence, longer)
        return asked + look(by: now &+ silence, now)
    }

    /// The request once more: the host may have lost the one before. It
    /// takes the place of that one, so it is not counted as one more. From
    /// a request for everything until its picture has come it is that one,
    /// since a Mac would answer an incremental one in its place (rfb.md
    /// 13.3). Nothing while an update is being read, whose bytes will come
    /// and whose end asks, and while a brake holds a request back. Whether
    /// one is outstanding is not looked at: our count is an estimate, and
    /// nobody else would ask.
    private mutating func askAgain(_ now: UInt64) -> [Action] {
        isUpdateOpen || owed ? [] : [ask(now)]
    }

    /// The framebuffer changed size. `extended`: learned from an
    /// ExtendedDesktopSize, which must never be answered with a full
    /// request (rfb.md 13.2, item 4). After a plain DesktopSize everything
    /// is asked for again (rfb.md 8.2): the count of the picture starts
    /// again at `area`, the pixels the request asks for at the new size, and
    /// the next request is not incremental. It leaves when the update ends
    /// (`updateEnded`) and not before, also when a brake held a request
    /// already or the new picture comes in the same update, so that a run
    /// of changes in one update asks once, for the last size; and then when
    /// the limits of row 32 let it. Until it has left, a further change asks
    /// for nothing more. Between two updates, when a session driver wants
    /// everything again (ard.md 10.3), no end is waited for: a request that
    /// a brake holds back becomes the one for everything, and otherwise the
    /// next update or the net sends it.
    ///
    /// For the pull request that lists ExtendedDesktopSize: the server
    /// answers every request for everything with an update that holds such
    /// a rectangle and no pixel (rfb.md 11.1). The rule of `updateEnded`
    /// must not answer that update with another request for everything,
    /// which would bring the same update back, up to `fullRequestRepeats`
    /// times for nothing: after an update that held an ExtendedDesktopSize
    /// rectangle the next request is incremental (the test container sent
    /// the picture for that one, rfb.md 11.1). The count of the picture goes
    /// on only when the size is the one the framebuffer has; another size
    /// starts it again at the new area, without a request for everything
    /// (rfb.md 13.3).
    mutating func resized(extended: Bool, area: Int, now: UInt64) -> [Action] {
        switch mode {
        case .continuous where hostDriven:
            // Whoever told the controller that the host drives the updates
            // answers a change of size itself.
            return []
        case .continuous:
            // The area of continuous updates is the new size. Unreachable
            // until the client lists ContinuousUpdates (see above); the
            // pull request that lists it puts this under a limit too.
            return extended ? [.enableContinuous] : [.enableContinuous, .request(incremental: false)]
        case .requests:
            guard !extended else { return [] }
            fullRequestOwed = true
            sizeChangedInUpdate = isUpdateOpen
            picture = area > 0 ? Picture(area: area) : nil
            return []
        }
    }

    // MARK: Continuous updates

    /// A ServerFence arrived: the server understands fences (rfb.md 12.3).
    mutating func serverFenceSeen() -> [Action] {
        fenceSeen = true
        return enableIfConfirmed()
    }

    /// Message 150. The first one of a connection is the announcement that
    /// the server supports continuous updates; a later one means they have
    /// stopped.
    mutating func endOfContinuousUpdates(now: UInt64) -> [Action] {
        if !continuousAnnounced {
            continuousAnnounced = true
            return enableIfConfirmed()
        }
        guard mode == .continuous else { return [] }
        // The server has stopped: ask at once or the picture stops.
        mode = .requests
        outstanding = 0
        return want(now)
    }

    /// The link stopped reading: what waits has reached its mark (rfb.md
    /// 19, rows 24 and 25). By itself that is ordinary backpressure, and one
    /// large update can cause it.
    mutating func readerPaused(now: UInt64) -> [Action] {
        mode == .continuous && !hostCannotStop && inPipeline >= maxInPipelineWhenPaused ? abandonContinuous(now) : []
    }

    /// The host sends updates by itself from here on, without a fence and
    /// without being asked (docs/protocol/ard.md 11.2, 11.4): continuous
    /// mode, entered without an action. Nothing is counted, so the picture
    /// a request for everything awaited is forgotten (the rule of rfb.md
    /// 13.3 is a rule of request mode), and with `canStop` false the mode
    /// is never left, since no message stops such a host: the reading
    /// limits of rfb.md 19, rows 24 and 25, hold it back. A change of size
    /// then asks for nothing here.
    mutating func hostDrivesUpdates(canStop: Bool) {
        mode = .continuous
        hostDriven = true
        hostCannotStop = !canStop
        owed = false
        picture = nil
        heldForPicture = false
        sizeChangedInUpdate = false
        fullRequestOwed = false
        nextLook = nil
    }

    private mutating func enableIfConfirmed() -> [Action] {
        guard mode == .requests, fenceSeen, continuousAnnounced, !continuousAbandoned else { return [] }
        mode = .continuous
        owed = false
        // Nothing is counted while continuous updates are on. For the pull
        // request that lists Fence and ContinuousUpdates: that is not enough
        // yet. The switch can come before the first update (rfb.md 12.3),
        // and an answer with the pointer's shape alone uses the request for
        // everything up (5.3), after which nothing here would ask again. The
        // count and its repeats have to go on across the switch; a request
        // for everything is honoured while continuous updates are on (12.4).
        picture = nil
        heldForPicture = false
        sizeChangedInUpdate = false
        // The wake-up that is armed comes to nothing now; the next request
        // after them asks for another.
        if nextLook != nil { nextLook = .max }
        return [.enableContinuous]
    }

    /// The server is running ahead of the screen. Turn continuous updates
    /// off and go on by requests at once: the requests travel behind the
    /// message that turns them off, so the server reads them in request
    /// mode. Nothing here waits for the server's EndOfContinuousUpdates.
    private mutating func abandonContinuous(_ now: UInt64) -> [Action] {
        continuousAbandoned = true
        mode = .requests
        outstanding = 0
        // Owed while two updates are in the pipeline.
        return [.disableContinuous] + want(now)
    }
}
