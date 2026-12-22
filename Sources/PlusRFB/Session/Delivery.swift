import RemoteCore
import Synchronization

/// What the connection's two lanes tell the main actor. Each is a few words;
/// what can be large, or can come faster than the main actor runs, waits in
/// a `LatestSlot`.
package enum BackendEvent: Sendable, Equatable {
    case state(RemoteConnectionState)
    /// The host wants a credential. `ticket` names the request, so that an
    /// answer to one that is no longer open changes nothing.
    case credentialNeeded(RemoteCredentialRequest, ticket: Int)
    /// The framebuffer's size at the handshake.
    case framebufferSize(RemotePixelSize)
    /// A newer size of the framebuffer, after a resize, is in its slot.
    case sizeWaiting
    /// The handshake is done: what the connection can do, and whether the
    /// host greeted as a Mac does (docs/protocol/rfb.md, section 15.5, row
    /// 11). Comes just before `.state(.connected)`.
    case established(RemoteBackendCapabilities, isAppleHost: Bool)
    /// A pointer shape is in its slot.
    case cursorWaiting
    /// A clipboard text is in its slot.
    case clipboardWaiting
    /// The host's pointer position is in its slot.
    case pointerWaiting
    /// Pointer positions are to be counted in this size (docs/protocol/
    /// ard.md 15.2).
    case pointerSpace(RemotePixelSize)
    /// The session is of this kind from here on.
    case mode(RemoteSessionMode)
    /// The host's displays, and the one shown, or nil for all of them.
    case displays([RemoteDisplay], current: UInt32?)
    /// The link is over, with the failure that ended it or none. The last
    /// event of an attempt: the backend decides whether it is the last of
    /// the connection.
    case ended(RFBFailure?)
    /// The host proved that it knows the account (a key agreement whose
    /// host sends a proof of its own), with the SHA-256 digest of the
    /// public key it used: from here it is a proved host, whatever the
    /// attempt then comes to.
    case hostProved(publicKeyDigest: [UInt8])
}

/// Where the host says its pointer is, in framebuffer pixels.
struct PointerPosition: Sendable, Equatable {
    var x: Int
    var y: Int
}

/// A pointer shape on its way to the main actor.
package enum CursorShape: Sendable, Equatable {
    /// The host shows no pointer (rfb.md 8.1).
    case empty
    case pixels(CursorPixels)
}

/// What the frame sink knows a connection by: an identity and nothing else.
/// The backend and the decoder hold the same one.
final class FrameSource: Sendable {
    init() {}
}

/// Says to every lane that the owner has closed the connection. It is set
/// once, on the main actor, and read before anything that would be wasted or
/// unwanted after that. Nobody waits for it.
final class StopFlag: Sendable {
    private let value = Atomic<Bool>(false)

    init() {}

    func set() { value.store(true, ordering: .releasing) }
    var isSet: Bool { value.load(ordering: .acquiring) }
}

/// Where the two lanes of one connection hand their results: the owner's two
/// sinks, as they were when the connection began, and the way to the main
/// actor.
struct Delivery: Sendable {
    let frameSink: (any RemoteFrameSink)?
    let statsSink: (any RemoteStatsSink)?
    /// The frame sink keeps what an earlier attempt has shown, until this one
    /// has a picture.
    let keepsPicture: Bool
    /// Passed to the frame sink with every call.
    let source = FrameSource()
    let stop = StopFlag()
    let size = LatestSlot<RemotePixelSize>()
    let cursor = LatestSlot<CursorShape>()
    let clipboard = LatestSlot<String>()
    let pointer = LatestSlot<PointerPosition>()
    /// Posts an event to the main actor, behind every event posted before
    /// it. Holds the backend weakly.
    let post: @Sendable (BackendEvent) -> Void

    init(frameSink: (any RemoteFrameSink)?, statsSink: (any RemoteStatsSink)?, keepsPicture: Bool = false,
         post: @escaping @Sendable (BackendEvent) -> Void) {
        self.frameSink = frameSink
        self.statsSink = statsSink
        self.keepsPicture = keepsPicture
        self.post = post
    }
}
