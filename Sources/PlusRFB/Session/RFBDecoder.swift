import Foundation
import RemoteCore

/// The decoding lane of one connection: an actor on a serial queue of its
/// own.
///
/// It takes the framed items one at a time, in the order of the wire, and is
/// the only code that writes the framebuffer. Everything the connection
/// promises about frames follows from that and from nothing else
/// (docs/protocol/rfb.md, sections 6.1 and 7.3; `RemoteFrameSink`):
///
/// - a rectangle that overlaps an earlier one, and a CopyRect that reads what
///   an earlier one wrote, come out as the host meant them;
/// - the frame sink is told that an update has ended by the code that wrote
///   it, so at that moment the framebuffer holds that update whole and
///   nothing of the next;
/// - that call may block for as long as the sink likes, and nothing writes
///   until it returns, because the one writer is inside it. The reader goes
///   on reading meanwhile, up to its marks.
///
/// This queue may block, and it is the only one of the connection that does:
/// it is ours and serial, so a blocked sink holds up decoding and nothing
/// else.
///
/// The framebuffer, the zlib stream and the decoders' scratch memory are
/// made, used and let go here, so no memory is ever freed under a decoder
/// that is using it, whatever the moment the connection ends.
actor RFBDecoder {
    nonisolated let queue = DispatchSerialQueue(label: "plusrfb.decode", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let format: RFBPixelFormat
    private let limits: RFBLimits
    private let inbox: Inbox
    private let ledger: ChunkLedger
    private let delivery: Delivery
    /// Weak: the link owns the decoder.
    private weak var link: RFBLink?
    /// Makes `decoderExtension`, the dialect's, here on this queue.
    private let makeExtension: (@Sendable () -> any DecoderExtension)?
    private var decoderExtension: (any DecoderExtension)?

    private var framebuffer: RFBFramebuffer?
    private var decoders: RectangleDecoder?
    /// The encoding of the rectangle that is open.
    private var openEncoding: Int32 = 0
    /// The open update has changed a pixel.
    private var hasPixels = false
    /// The frame sink still shows what the connection before this one has shown
    /// it, and is told of no update's end: no update has changed a pixel yet,
    /// and a surface is black before that (docs/protocol/ard.md 29.5).
    private var showsEarlierPicture: Bool
    /// Nil without a statistics sink: then no clock is read here.
    private var meter: UpdateMeter?

    /// Whose pictures the frame sink is given (docs/protocol/ard.md 29.5).
    private enum Showing {
        case surface
        case video
        /// Video is over, and its last picture stays until an update has
        /// changed a pixel.
        case lastPicture(isDrawnOver: Bool)
    }
    private var showing = Showing.surface
    /// The sink has not been told of the framebuffer there is now.
    private var isSurfaceUntold = false
    /// What waits beside the inbox.
    private nonisolated let video = VideoSlot()
    /// The size a change of size has asked for, and not yet made: a run of
    /// changes with no pixel rectangle between them makes one surface, of
    /// the last size (rfb.md 8.2). `kept` is the top-left part that the
    /// framebuffer and every size of the run share: only that is still a
    /// picture, whatever the order of the run.
    private var pendingSize: (size: RemotePixelSize, kept: RemotePixelSize)?

    init(format: RFBPixelFormat, limits: RFBLimits, clock: @escaping @Sendable () -> UInt64, inbox: Inbox,
         ledger: ChunkLedger, delivery: Delivery, link: RFBLink,
         makeExtension: (@Sendable () -> any DecoderExtension)? = nil) {
        self.makeExtension = makeExtension
        self.format = format
        self.limits = limits
        self.inbox = inbox
        self.ledger = ledger
        self.delivery = delivery
        self.link = link
        showsEarlierPicture = delivery.keepsPicture
        meter = delivery.statsSink == nil ? nil : UpdateMeter(clock: clock)
    }

    /// Called when `Inbox.push` asks for it. Drains run one after another,
    /// in the order they were asked for.
    nonisolated func scheduleDrain() {
        queue.async { self.assumeIsolated { $0.drain() } }
    }

    /// The next picture of video, from any thread.
    nonisolated func show(_ picture: RemoteVideoPicture) {
        if video.put(picture) { scheduleVideo() }
    }

    /// No more of them. An item that is framed after this returns is decoded
    /// after the lane has heard of it.
    nonisolated func endVideo() {
        if video.end() { scheduleVideo() }
    }

    /// For when no drain is under way to look into the slot.
    private nonisolated func scheduleVideo() {
        queue.async { self.assumeIsolated { $0.takeVideo() } }
    }

    /// One drain: every item that waits, in order, and then one report to
    /// the link, by which time nothing taken here holds received bytes any
    /// more.
    private func drain() {
        meter?.goesOn()
        takeEverything()
        meter?.ranDry()
        link?.post { $0.bytesWereReleased() }
    }

    private func takeEverything() {
        while let lane = inbox.popLane() {
            guard !delivery.stop.isSet else { return release() }
            takeVideo()
            do {
                switch lane {
                case .framed(let item): try handle(item)
                case .dialect(let item): try handle(item)
                }
            } catch {
                link?.post { $0.fail(error) }
                return release()
            }
            // A reader that stopped need not wait until everything is
            // decoded: it goes on below its low marks, so that the next
            // bytes are here before the last have been used up.
            if ledger.retained < limits.inboxLowWater, inbox.readerCanGoOn(below: limits.inboxItemLowWater) {
                link?.post { $0.bytesWereReleased() }
            }
        }
    }

    // MARK: Video

    /// Shows the picture that waits, if any, and hears that no more come.
    private func takeVideo() {
        guard let news = video.take(), let sink = delivery.frameSink, !delivery.stop.isSet else { return }
        if let picture = news.picture {
            showing = .video
            let source = delivery.source
            autoreleasepool { inCallback { sink.videoPictureDidArrive(picture, source: source) } }
        }
        if news.hasEnded, case .video = showing { showing = .lastPicture(isDrawnOver: false) }
    }

    /// The surface has the screen again (docs/protocol/ard.md 29.5): what the
    /// sink has to hear before the end of this update (`RemoteFrameSink`,
    /// call 7). A disconnect is looked for before each call, as everywhere.
    private func returnToTheSurface(_ sink: any RemoteFrameSink) {
        guard let framebuffer else { return }
        showing = .surface
        let source = delivery.source
        sink.videoDidEnd(source: source)
        if isSurfaceUntold, !delivery.stop.isSet { sink.framebufferDidChange(framebuffer, source: source) }
        isSurfaceUntold = false
        guard !delivery.stop.isSet else { return }
        sink.framebufferDidUpdate(framebuffer, x: 0, y: 0, width: framebuffer.pixelWidth,
                                  height: framebuffer.pixelHeight, source: source)
    }

    // MARK: One item

    /// A dialect's item: a unit for the extension, made here on first use.
    private func handle(_ item: DialectItem) throws(RFBFailure) {
        guard case .extensionUnit(let unit) = item else { return }
        if decoderExtension == nil { decoderExtension = makeExtension?() }
        guard let decoderExtension else { throw .internalError }
        for output in try decoderExtension.decode(unit).get() {
            switch output {
            case .cursor(let shape):
                if delivery.cursor.put(shape) { delivery.post(.cursorWaiting) }
            case .pointer(let x, let y):
                if delivery.pointer.put(PointerPosition(x: x, y: y)) { delivery.post(.pointerWaiting) }
            case .clipboard(let text):
                if delivery.clipboard.put(text) { delivery.post(.clipboardWaiting) }
            case .note(let diagnostic):
                delivery.statsSink?.backendDidNote(diagnostic)
            }
        }
    }

    private func handle(_ item: FramedItem) throws(RFBFailure) {
        switch item {
        case .updateBegin:
            meter?.begin()

        case .rectBegin(let header, let plan):
            try makePendingSurface()
            guard let framebuffer, decoders != nil else { throw .internalError }
            openEncoding = header.encoding
            try decoders?.begin(header, plan, on: framebuffer)

        case .cursor(let hotspotX, let hotspotY, let width, let height):
            guard decoders != nil else { throw .internalError }
            try decoders?.beginCursor(hotspotX: hotspotX, hotspotY: hotspotY, width: width, height: height)

        case .payload(let slice):
            guard decoders != nil else { throw .internalError }
            try decoders?.feed(slice)

        case .rectEnd:
            guard let completed = try decoders?.finish() else { throw .internalError }
            switch completed {
            case .pixels(let rect): rectangleDone(rect)
            case .cursor(let shape): deliver(shape)
            }

        case .resize(let size, let cause):
            if cause == .initial || framebuffer == nil {
                try replaceFramebuffer(size, cause, keeping: nil)
            } else {
                let before = pendingSize?.kept ?? framebuffer?.size ?? size
                pendingSize = (size, RemotePixelSize(width: min(before.width, size.width),
                                                     height: min(before.height, size.height)))
            }

        case .updateEnd(let byteCount):
            try makePendingSurface()
            finishUpdate(byteCount)

        case .cutText(let slice, _):
            // The part the link kept. A text cut at the limit is delivered
            // cut (rfb.md 14.2).
            let text = slice.withBytes { CutText.text($0) }
            if delivery.clipboard.put(text) { delivery.post(.clipboardWaiting) }

        case .shutdown:
            release()
        }
    }

    /// Every byte of a pixel rectangle has been stored.
    private func rectangleDone(_ rect: PixelRect) {
        meter?.rectangle(encoding: openEncoding)
        // A rectangle of no width or no height changed nothing.
        guard rect.width > 0, rect.height > 0 else { return }
        hasPixels = true
        guard let framebuffer, let sink = delivery.frameSink, !delivery.stop.isSet else { return }
        switch showing {
        case .surface: break
        case .video: return
        case .lastPicture: return showing = .lastPicture(isDrawnOver: true)
        }
        let source = delivery.source
        inCallback {
            sink.framebufferDidUpdate(framebuffer, x: rect.x, y: rect.y, width: rect.width, height: rect.height,
                                      source: source)
        }
    }

    private func deliver(_ shape: CursorPixels?) {
        if delivery.cursor.put(shape.map { .pixels($0) } ?? .empty) { delivery.post(.cursorWaiting) }
    }

    /// Makes the surface that changes of size have asked for, before
    /// anything is drawn or shown. Nothing, when the run of changes ended
    /// where it began and every size of it held the whole picture.
    private func makePendingSurface() throws(RFBFailure) {
        guard let pending = pendingSize else { return }
        pendingSize = nil
        if let current = framebuffer?.size, current == pending.size, pending.kept == pending.size { return }
        try replaceFramebuffer(pending.size, .desktopSize, keeping: pending.kept)
    }

    /// A new surface (rfb.md 8.2): the top-left part that both sizes share,
    /// and no more than `kept`, is kept; the rest is black. The sink hears
    /// of it before the old one is let go, because it holds that one
    /// weakly.
    private func replaceFramebuffer(_ size: RemotePixelSize, _ cause: ResizeCause,
                                    keeping kept: RemotePixelSize?) throws(RFBFailure) {
        if decoders == nil { decoders = try RectangleDecoder(format: format, limits: limits) }
        let old = framebuffer
        old?.endWriting()
        let new = try RFBFramebuffer.make(size: size, limits: limits)
        if let old { try new.copySharedTopLeft(from: old, within: kept) }
        framebuffer = new
        switch showing {
        case .surface:
            if let sink = delivery.frameSink, !delivery.stop.isSet {
                let source = delivery.source
                inCallback { sink.framebufferDidChange(new, source: source) }
            }
        case .video, .lastPicture:
            isSurfaceUntold = true
        }
        withExtendedLifetime(old) {}
        // The first size was reported by the link, with the handshake's end.
        // The owner hears the newest size: a host that changes it faster
        // than the main actor runs piles up nothing there.
        if cause != .initial, delivery.size.put(size) { delivery.post(.sizeWaiting) }
    }

    /// The framebuffer holds one whole update. The statistics go out before
    /// the sink is told, so that the sink's own work is not counted, and
    /// nothing is written until its call has returned.
    private func finishUpdate(_ byteCount: Int) {
        framebuffer?.endWriting()
        let hadPixels = hasPixels
        hasPixels = false
        if hadPixels { showsEarlierPicture = false }
        let figures = meter?.finish(byteCount: byteCount, framebufferSize: framebuffer?.size)
        guard !delivery.stop.isSet else { return }
        // What a sink leaves to be released later is released with the
        // update: one drain can last for many.
        autoreleasepool {
            if let figures { delivery.statsSink?.backendDidFinishUpdate(figures) }
            guard let sink = delivery.frameSink, !showsEarlierPicture else { return }
            switch showing {
            case .surface: break
            case .video, .lastPicture(isDrawnOver: false): return
            case .lastPicture(isDrawnOver: true):
                returnToTheSurface(sink)
                guard !delivery.stop.isSet else { return }
            }
            sink.framebufferUpdateDidEnd(source: delivery.source)
        }
        link?.post { $0.updateWasShown(hasPixels: hadPixels) }
    }

    private func inCallback(_ body: () -> Void) {
        if meter == nil {
            body()
        } else {
            meter?.callback(body)
        }
    }

    /// Lets go of everything this lane owns. An update that was not
    /// complete is never shown: only `finishUpdate` tells the sink that one
    /// has ended. Nothing is decoded after this, and what still arrives is
    /// dropped.
    private func release() {
        framebuffer?.endWriting()
        framebuffer = nil
        decoders = nil
        decoderExtension = nil
        inbox.close()
        // Nor is a picture of video shown any more, and the one that waits
        // is let go.
        _ = video.end()
        _ = video.take()
    }
}
