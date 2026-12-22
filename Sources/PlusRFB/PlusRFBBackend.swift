import CoreGraphics
import Foundation
import RemoteCore

/// Our own RFB (VNC) client. One object is one connection: connect once,
/// then discard.
///
/// The contract is `RemoteDesktopBackend`'s. What is this client's own:
///
/// - Every event is delivered on the main actor in the order it happened,
///   never inside the call that caused it, and nothing is delivered after
///   `.disconnected`. A size, a pointer shape and a clipboard text that come
///   faster than the main actor runs are told as the newest of each.
/// - After `disconnect()` only the states that close the connection still
///   arrive, also when `connect()` was called in the same turn. The frame
///   sink is detached before that call returns; a frame call that was
///   already under way on the decoding thread may reach it afterwards, with
///   a source it no longer knows.
/// - When the host ends the connection, the whole updates that had arrived
///   before the end are still drawn, and they can reach the frame sink after
///   the owner has heard `.disconnected` (rule 5 of `RemoteFrameSink`
///   allows it). Nothing else reaches it, and `disconnect()` stops them.
/// - A credential is asked for when the host wants one. The answer's bytes
///   are copied into a buffer of the client's own, used once and wiped. The
///   strings of the answer stay the owner's.
///
/// - A host that closes, or resets, the connection before it answers, with
///   nothing sent but its greeting at most, is tried again for a few
///   seconds, with a mode notice that says so (docs/protocol/rfb.md 19, row
///   37): a Mac can do this for a while after a session has ended. At most
///   our version was sent to it by then. It is the only case in which this
///   client reports a mode.
/// - A connection to a Mac that had a session with this process less than a
///   second ago begins when that second is over (row 38). The owner hears
///   `.connecting` at once.
///
/// Its machinery is a `BackendCore` with RFB's parts, no other attempt and
/// every capability allowed.
@MainActor
public final class PlusRFBBackend: RemoteDesktopBackend {
    private let core: BackendCore

    /// Held weakly.
    public var delegate: (any RemoteDesktopBackendDelegate)? {
        get { core.delegate }
        set { core.delegate = newValue }
    }

    /// `.updateStatistics` from the start (silent without a `statsSink`);
    /// `.clipboardSend` and `.clipboardReceive` as well while the connection
    /// is up.
    public var capabilities: RemoteBackendCapabilities { core.capabilities }

    public var frameSink: (any RemoteFrameSink)? {
        get { core.frameSink }
        set { core.frameSink = newValue }
    }

    public var statsSink: (any RemoteStatsSink)? {
        get { core.statsSink }
        set { core.statsSink = newValue }
    }

    /// Nil before `connect()` and once the connection is over.
    var link: RFBLink? { core.link }

    public convenience init(configuration: PlusRFBConfiguration) {
        let options = RFBOptions.standard
        self.init(configuration: configuration, options: options) { () throws(RFBFailure) in
            guard let stream = NetworkByteStream(host: configuration.host, port: configuration.port,
                                                 limits: options.limits) else {
                throw .badPort(configuration.port)
            }
            return stream
        }
    }

    init(configuration: PlusRFBConfiguration, options: RFBOptions, factory: @escaping RFBLink.StreamFactory,
         opening: @escaping RFBLink.OpeningFactory = RFBLink.plainOpening, dialect: FramerDialect = .plain,
         session: @escaping RFBLink.SessionFactory = RFBLink.plainSession) {
        let parts = LinkParts(makeOpening: opening, dialect: dialect, makeSession: session)
        core = BackendCore(configuration: configuration, options: options, makeStream: factory, parts: parts,
                           allowed: RemoteBackendCapabilities(rawValue: .max))
        core.owner = self
    }

    // MARK: The connection

    public func connect() {
        core.connect()
    }

    public func disconnect() {
        core.disconnect()
    }

    // MARK: Input

    public func key(_ keysym: RemoteKeysym, down: Bool) {
        core.key(keysym, down: down)
    }

    public func pointer(x: Int, y: Int, buttons: RemotePointerButtons) {
        core.pointer(x: x, y: y, buttons: buttons)
    }

    public func scroll(x: Int, y: Int, dx: Int, dy: Int) {
        core.scroll(x: x, y: y, dx: dx, dy: dy)
    }

    /// False as well for a text of more than 1 MiB in the protocol's
    /// Latin-1. A character Latin-1 does not have arrives as a question
    /// mark.
    @discardableResult
    public func sendClipboard(_ text: String) -> Bool {
        core.sendClipboard(text)
    }

    /// Always false: this client does not ask a host for a size yet, and
    /// never lists `.displaySizeRequest`.
    @discardableResult
    public func requestDisplay(size: RemotePixelSize) -> Bool { false }
}

extension PlusRFBBackend {
    /// For tests, and later for a tunnel: any byte stream in place of the
    /// socket. The configuration's host and port are then only what messages
    /// name.
    package convenience init(configuration: PlusRFBConfiguration, options: RFBOptions,
                             makeStream: @escaping @Sendable () -> any RemoteByteStream) {
        self.init(configuration: configuration, options: options) { () throws(RFBFailure) in makeStream() }
    }
}
