import Foundation

/// What a backend measured for one update it received and decoded. An owner
/// adds these up however it likes; RemoteCore keeps no totals and sends
/// nothing anywhere.
public struct RemoteUpdateStats: Sendable, Equatable {
    /// How each rectangle of the update was encoded, one entry per
    /// rectangle, in the numbering of the backend's protocol (an RFB backend
    /// passes RFB encoding numbers). Empty when the protocol has no such
    /// notion. A rectangle that carries no pixels is not listed (RFB has
    /// such rectangles for a pointer shape or a change of size).
    public var rectangleEncodings: [Int32]

    /// Seconds the backend spent on the update, from taking up its first
    /// byte to its last decoded pixel. Time the update waited, received,
    /// behind the update before it is not counted. A backend that decodes
    /// parts of an update on other threads adds the time those threads spent
    /// on it, so that `duration` less `readWait` less `callbackTime` is
    /// always the decoding work the update cost. With such a backend the
    /// durations of one second's updates can add up to more than a second.
    public var duration: TimeInterval

    /// The part of `duration` spent waiting for bytes from the host.
    public var readWait: TimeInterval

    /// The part of `duration` spent inside the owner's own callbacks (the
    /// frame sink's and the delegate's), which is not decoding.
    public var callbackTime: TimeInterval

    /// Bytes the update took on the wire.
    public var byteCount: Int

    /// The framebuffer's size when the update ended, when the backend knows
    /// it.
    public var framebufferSize: RemotePixelSize?

    public init(
        rectangleEncodings: [Int32],
        duration: TimeInterval,
        readWait: TimeInterval,
        callbackTime: TimeInterval,
        byteCount: Int,
        framebufferSize: RemotePixelSize?
    ) {
        self.rectangleEncodings = rectangleEncodings
        self.duration = duration
        self.readWait = readWait
        self.callbackTime = callbackTime
        self.byteCount = byteCount
        self.framebufferSize = framebufferSize
    }
}

/// What a backend that gets video over a network that can lose packets says of
/// the network and of itself. The counts are for one connection's video, from
/// its beginning.
public struct RemoteVideoStats: Sendable, Equatable {
    /// Why the host was asked for a key picture: a picture that needs none of
    /// those before it, and is many times as large as an ordinary one. The
    /// first reason since the last key picture counts, also for a request that
    /// is repeated.
    public enum KeyPictureReason: String, CaseIterable, Sendable {
        /// Packets did not come, though later ones did.
        case packetsMissing
        /// The rest of a picture did not come in time.
        case pictureUnfinished
        /// The host says that it sent more than what came: the last packets
        /// before the screen stood still.
        case streamEndMissing
        /// A part of the pictures never came, and it is not known that packets
        /// are missing: the host has left it out for too long. A picture that it
        /// cuts now and then is in `picturesCut`, and nothing is asked for.
        case partLeftOut
        /// More waited for the decoder than it could get done.
        case decoderFellBehind
        /// The decoder returned an error.
        case decoderRefused
        /// What came is whole, and is not the video that the backend knows.
        case unreadable
        /// The video, or a new part of it, did not begin with a key picture.
        case noBeginning
    }

    /// Packets that did not come, of the picture and the sound together. One
    /// that comes late after all is taken off again.
    public var packetsLost: Int

    /// How many key pictures were asked for, by reason. A reason that never
    /// occurred is not in it.
    public var keyPicturesRequested: [KeyPictureReason: Int]

    /// Key pictures that came, asked for or not.
    public var keyPicturesReceived: Int

    /// Pictures of which the host left out a part, as it does when much
    /// changes at once. The rows of that part stay as they are until the host
    /// sends new ones, and nothing is asked for.
    public var picturesCut: Int

    /// Pictures that were shown with old rows because something was lost: what
    /// could still be decoded is new, and the rest stays as it is until the key
    /// picture that is asked for. While those rows are old all pictures count.
    public var picturesPatched: Int

    /// How unevenly the picture's packets arrive, as RFC 3550 counts it: the
    /// running mean of how much the distance of two packets on arrival differs
    /// from the distance of their time stamps. In milliseconds.
    public var jitterMilliseconds: Double

    /// The longest time in which nothing came at all, neither picture nor sound:
    /// of those that ended since the last figures, and the one that goes on.
    /// About as long as from one packet to the next on a good network. In
    /// milliseconds.
    public var longestSilenceMilliseconds: Double

    /// The host has been given a lower limit for the picture's bit rate, because
    /// the network lost too many packets at the usual one. The picture is
    /// coarser while it moves, and it stays so for the rest of the connection.
    public var isRateLowered: Bool

    public init(
        packetsLost: Int,
        keyPicturesRequested: [KeyPictureReason: Int],
        keyPicturesReceived: Int,
        picturesCut: Int = 0,
        picturesPatched: Int = 0,
        jitterMilliseconds: Double,
        longestSilenceMilliseconds: Double,
        isRateLowered: Bool = false
    ) {
        self.packetsLost = packetsLost
        self.keyPicturesRequested = keyPicturesRequested
        self.keyPicturesReceived = keyPicturesReceived
        self.picturesCut = picturesCut
        self.picturesPatched = picturesPatched
        self.jitterMilliseconds = jitterMilliseconds
        self.longestSilenceMilliseconds = longestSilenceMilliseconds
        self.isRateLowered = isRateLowered
    }
}

/// A fact about the protocol worth showing in a developer's overlay: numbers
/// and names, never what a person typed, saw or copied.
public struct RemoteDiagnostic: Sendable, Equatable {
    /// What kind of fact it is, in the backend's own short words, such as
    /// "record.skipped". An owner may group or count by it.
    public var code: String

    /// The fact itself, for a person to read.
    public var detail: String

    public init(code: String, detail: String) {
        self.code = code
        self.detail = detail
    }
}

/// Receives a backend's figures, one call per update.
public protocol RemoteStatsSink: AnyObject, Sendable {
    /// One update was received and decoded. Called on the backend's decoding
    /// thread, before the frame sink is told the same update has ended, so
    /// the sink's own copy is not counted in `duration`.
    func backendDidFinishUpdate(_ stats: RemoteUpdateStats)

    /// The backend noted a fact about the protocol. Called on one of the
    /// backend's own threads, never the main actor, and only by a backend
    /// with `.updateStatistics`.
    func backendDidNote(_ diagnostic: RemoteDiagnostic)

    /// The figures of a video that runs, once a second. Called on one of the
    /// backend's own threads, never the main actor, and only by a backend with
    /// `.updateStatistics`.
    func backendDidMeasureVideo(_ stats: RemoteVideoStats)
}

public extension RemoteStatsSink {
    /// Diagnostics are ignored unless the sink implements this.
    func backendDidNote(_ diagnostic: RemoteDiagnostic) {}
    /// So are the figures of a video.
    func backendDidMeasureVideo(_ stats: RemoteVideoStats) {}
}
