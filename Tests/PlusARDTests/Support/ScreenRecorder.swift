import Foundation
import RemoteCore

/// A frame sink that shows surfaces and video, on paper: it writes down every
/// call, and whatever breaks the contract of `RemoteFrameSink`.
///
/// `@unchecked Sendable`: guards everything with a lock.
final class ScreenRecorder: RemoteFrameSink, @unchecked Sendable {
    enum Call: Equatable, Sendable {
        case attach
        case change(Int, Int)
        case update(Int, Int, Int, Int)
        case end
        case video(Int, Int)
        case videoEnd
        case detach
    }

    /// What somebody in front of the screen would see.
    enum Shown: Equatable, Sendable {
        case nothing
        /// The first byte of the surface.
        case surface(width: Int, height: Int, shade: UInt8)
        case video(width: Int, height: Int)
    }

    private let lock = NSLock()
    private var calls: [Call] = []
    private var wrong: [String] = []
    private weak var source: AnyObject?
    /// The sources that let go of the sink or were replaced, and the calls
    /// that came from each of them afterwards.
    private var gone: [(source: AnyObject, late: Int)] = []
    private weak var surface: (any RemoteFrameSurface)?
    private var isInVideo = false
    /// Behind the end of video: the whole surface has not been named yet.
    private var owesTheWhole = false
    /// The source took the place of one that had shown something, and has drawn
    /// nothing yet.
    private var owesAPicture = false
    private var seen = Shown.nothing
    private var videoPictures = 0
    private var last: RemoteVideoPicture?
    private var asked = 0
    private let takesVideo: Bool
    private let queueLabel: String?
    /// Runs inside the call for each video picture.
    private let duringVideo: (@Sendable () -> Void)?

    init(takesVideo: Bool = true, queueLabel: String? = "plusrfb.decode", duringVideo: (@Sendable () -> Void)? = nil) {
        self.takesVideo = takesVideo
        self.queueLabel = queueLabel
        self.duringVideo = duringVideo
    }

    private func locked<R>(_ body: () -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var recorded: [Call] { locked { calls } }
    /// What broke the contract.
    var problems: [String] { locked { wrong } }
    var shown: Shown { locked { seen } }
    var videoCount: Int { locked { videoPictures } }
    var lastPicture: RemoteVideoPicture? { locked { last } }
    /// How often it was asked whether it shows video.
    var questions: Int { locked { asked } }
    var isShowingVideo: Bool { if case .video = shown { true } else { false } }
    var isShowingSurface: Bool { if case .surface = shown { true } else { false } }

    /// Under the lock. False when the call counts for nothing.
    private func note(_ call: Call, _ source: AnyObject) -> Bool {
        // One call can be under way when the owner disconnects, or when the
        // next connection takes the sink: a sink passes over it.
        if source !== self.source, let at = gone.firstIndex(where: { $0.source === source }) {
            gone[at].late += 1
            if gone[at].late > 1 { wrong.append("\(call), the second one after the end") }
            return false
        }
        calls.append(call)
        if source !== self.source { wrong.append("\(call) of another source") }
        let label = String(cString: __dispatch_queue_get_label(nil))
        if let queueLabel, label != queueLabel { wrong.append("\(call) on \(label)") }
        return true
    }

    func attach(source: AnyObject) {
        locked {
            owesAPicture = self.source != nil && seen != .nothing
            if let replaced = self.source { gone.append((replaced, 0)) }
            self.source = source
            calls.append(.attach)
            surface = nil
            isInVideo = false
            owesTheWhole = false
        }
    }

    func framebufferDidChange(_ surface: any RemoteFrameSurface, source: AnyObject) {
        locked {
            guard note(.change(surface.pixelWidth, surface.pixelHeight), source) else { return }
            if isInVideo { wrong.append("a surface during video") }
            self.surface = surface
        }
    }

    func framebufferDidUpdate(_ surface: any RemoteFrameSurface, x: Int, y: Int, width: Int, height: Int,
                              source: AnyObject) {
        locked {
            guard note(.update(x, y, width, height), source) else { return }
            if isInVideo { wrong.append("a rectangle during video") }
            if surface !== self.surface { wrong.append("a rectangle of an unknown surface") }
            owesAPicture = false
            if x == 0, y == 0, width == surface.pixelWidth, height == surface.pixelHeight { owesTheWhole = false }
        }
    }

    func framebufferUpdateDidEnd(source: AnyObject) {
        locked {
            guard note(.end, source) else { return }
            if isInVideo { wrong.append("an update during video") }
            if owesTheWhole { wrong.append("the surface came back without its whole area") }
            if owesAPicture { wrong.append("a surface that nobody has drawn on") }
            guard let surface else { return wrong.append("an update without a surface") }
            let shade = surface.withReadAccess { $0.load(as: UInt8.self) }
            seen = .surface(width: surface.pixelWidth, height: surface.pixelHeight, shade: shade)
        }
    }

    func detach(source: AnyObject) {
        locked {
            if source !== self.source { wrong.append("detach of another source") }
            calls.append(.detach)
            gone.append((source, 0))
            self.source = nil
        }
    }

    var canShowVideo: Bool {
        locked {
            asked += 1
            return takesVideo
        }
    }

    func videoPictureDidArrive(_ picture: RemoteVideoPicture, source: AnyObject) {
        locked {
            guard note(.video(picture.pixelWidth, picture.pixelHeight), source) else { return }
            if !takesVideo { wrong.append("video that nobody can show") }
            isInVideo = true
            videoPictures += 1
            last = picture
            seen = .video(width: picture.pixelWidth, height: picture.pixelHeight)
        }
        duringVideo?()
    }

    func videoDidEnd(source: AnyObject) {
        locked {
            guard note(.videoEnd, source) else { return }
            if !isInVideo { wrong.append("the end of video that there was not") }
            isInVideo = false
            owesTheWhole = true
        }
    }
}
