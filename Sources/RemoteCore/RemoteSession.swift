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

    public init(name: String, isEncrypted: Bool, notice: String?) {
        self.name = name
        self.isEncrypted = isEncrypted
        self.notice = notice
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
