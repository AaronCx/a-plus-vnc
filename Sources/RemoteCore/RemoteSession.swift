import Foundation

/// What kind of session a backend runs, and why not a better one. Reported
/// through `RemoteDesktopBackendDelegate.backend(_:didChangeMode:)` by a
/// backend that can run more than one kind; a backend with one kind reports
/// it only to give a notice.
public struct RemoteSessionMode: Sendable, Equatable {
    /// The session's kind in a few words a person reads, such as "VNC".
    public var name: String

    /// Whether everything the session sends and receives is encrypted.
    public var isEncrypted: Bool

    /// One line a person reads about what was given up to reach this mode,
    /// or about what the attempt under way waits for. Nil when there is
    /// nothing to say.
    public var notice: String?

    /// Why the session shows no video although it was asked for, for an app
    /// that says so in words of its own. Nil while video is still possible,
    /// while it runs, and when nobody asked for it. Behind video that stopped
    /// it stays until video is on the screen again, if it comes back.
    public var videoFailure: VideoFailure?

    public init(name: String, isEncrypted: Bool, notice: String?, videoFailure: VideoFailure? = nil) {
        self.name = name
        self.isEncrypted = isEncrypted
        self.notice = notice
        self.videoFailure = videoFailure
    }

    /// What can keep a host's screen from being shown as video.
    public enum VideoFailure: String, Sendable, Equatable, CaseIterable {
        /// The connection goes through a tunnel or a proxy, and video needs a
        /// direct one.
        case needsDirectConnection
        /// This device has no decoder for the host's video.
        case cannotDecode
        /// Something on this device that video needs is not to be had now.
        /// Another connection may have it.
        case unavailable
        /// The host was offered video, and refused it or did not answer.
        case notOffered
        /// The host agreed, and nothing of the video arrived: most likely the
        /// network does not let its ports through.
        case portsClosed
        /// Something arrived that this client cannot check.
        case protocolChanged
        /// The video arrived, and no picture could be made of it.
        case unreadable
        /// Video was on the screen, and no more came. Or it did not get that
        /// far, because the connection ended behind the offer or something of
        /// the first picture was missing all the time: the network's doing.
        case stopped
    }
}

/// One display of the host, as the host names it. Reported through
/// `RemoteDesktopBackendDelegate.backend(_:didUpdateDisplays:current:)` by a
/// backend with `.displayChoice`.
public struct RemoteDisplay: Sendable, Equatable, Identifiable {
    /// The host's own number for the display, the one
    /// `RemoteDesktopBackend.chooseDisplay(_:)` takes.
    public var id: UInt32

    /// Whether the host calls this display its main one.
    public var isMain: Bool

    /// The display's size in pixels.
    public var pixelSize: RemotePixelSize

    public init(id: UInt32, isMain: Bool, pixelSize: RemotePixelSize) {
        self.id = id
        self.isMain = isMain
        self.pixelSize = pixelSize
    }
}
