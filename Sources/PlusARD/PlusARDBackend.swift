import CoreGraphics
import Foundation
import PlusRFB
import RemoteCore

/// Our own Apple Screen Sharing client (docs/protocol/ard.md). One object
/// is one connection: connect once, then discard.
///
/// The contract is `RemoteDesktopBackend`'s, as PlusRFB keeps it. What is
/// this client's own:
///
/// - It signs in with login type 33 (SRP behind the Mac's RSA key), so the
///   password never leaves the phone, and the Mac has to prove that it
///   knows the account before anything after its proof is trusted. The
///   session is encrypted in Apple's records, in Standard mode: pictures
///   the Mac sends by itself where its screen changes.
/// - A credential is asked for with `.usernameAndPassword`. Answer at once,
///   from storage, or with nil: nobody knows how long a Mac waits, and nil
///   ends the attempt before anything of the account is sent.
/// - It may make up to three logins in one `connect()`, each told to the
///   delegate first with `backend(_:didChangeMode:)`, and the owner hears no
///   `.disconnected` between them. Plain VNC, not encrypted, starts by
///   itself only on a Mac that has never proved itself and only before our
///   proof has gone out; otherwise the end's `RemoteBackendError` says,
///   with `offersUnencryptedRetry`, whether the owner may offer it, and the
///   owner then makes a new backend with `mode: .vnc`.
/// - With `highPerformance` it offers the Mac video once Standard mode has
///   shown a picture, and goes back to Standard mode when there is none or it
///   ends. Each change is told with `backend(_:didChangeMode:)`, whose mode
///   says in `videoFailure` why there is no video. Once it has made an offer
///   the way back is a new connection, which the backend makes by itself and
///   tells as `.connecting` and `.connected`; the credential is asked for
///   again, as for every login, and the frame sink keeps the last picture
///   meanwhile. A gap in the network does not end video: the last picture
///   stays, and it goes on by itself behind the gap, for as long as the main
///   connection lasts and for a minute at the most. Nor does time in which the
///   app did not run, unless the Mac or the system ended the connection
///   meanwhile, or a display of the Mac's that sleeps, for as long as it does.
///   While the Mac cannot be reached after video has ended the backend goes on
///   trying, for about 45 seconds in which the app runs, and tells the delegate
///   of the first try only. Two kinds of login do not count among the three:
///   one after video that had worked for a minute, and one for a display that
///   turns.
/// - It never sends the phone's clipboard, and passes the Mac's on only with
///   `clipboard: .fromMac`.
@MainActor
public final class PlusARDBackend: RemoteDesktopBackend {
    private let core: BackendCore
    private let attempts: ARDAttempts

    /// Held weakly.
    public var delegate: (any RemoteDesktopBackendDelegate)? {
        get { core.delegate }
        set { core.delegate = newValue }
    }

    /// `.updateStatistics`; `.displayChoice` once the Mac has sent its layout;
    /// `.clipboardReceive` while a Standard session is connected with
    /// `clipboard: .fromMac`; `.sound` while High Performance has the screen,
    /// from the `backend(_:didChangeMode:)` that says so to the one that says
    /// that it is over, or that the sound cannot be played. Never
    /// `.clipboardSend`.
    public var capabilities: RemoteBackendCapabilities { core.capabilities }

    public var frameSink: (any RemoteFrameSink)? {
        get { core.frameSink }
        set { core.frameSink = newValue }
    }

    public var statsSink: (any RemoteStatsSink)? {
        get { core.statsSink }
        set { core.statsSink = newValue }
    }

    /// Where the Mac's sound goes while the backend has `.sound`
    /// (docs/protocol/ard.md 28.5). Nil at first: the sound still comes and is
    /// counted, and nothing of it is decoded. Set it and clear it at any time;
    /// it counts at once, and once this returns nobody writes to the buffer
    /// that was there before.
    public var sound: RemoteSoundBuffer? {
        get { attempts.sound.buffer }
        set { attempts.sound.buffer = newValue }
    }

    /// The configuration's record, updated the moment the Mac's proof is
    /// right, with the digest of its key, whether or not the session then
    /// reaches `.connected`.
    public var hostRecord: PlusARDConfiguration.HostRecord { attempts.hostRecord }

    /// Called on the main actor each time `hostRecord` changes, before any
    /// event that ends the attempt it came from. Set it before `connect()`;
    /// the owner keeps the record with the host.
    public var onHostRecordChange: (@MainActor (PlusARDConfiguration.HostRecord) -> Void)? {
        get { attempts.onHostRecordChange }
        set { attempts.onHostRecordChange = newValue }
    }

    public convenience init(configuration: PlusARDConfiguration) {
        let options = RFBOptions.standard
        self.init(configuration: configuration, options: options, limits: .standard) { () throws(RFBFailure) in
            guard let stream = NetworkByteStream(host: configuration.host, port: configuration.port,
                                                 limits: options.limits) else {
                throw .badPort(configuration.port)
            }
            return stream
        }
    }

    init(configuration: PlusARDConfiguration, options: RFBOptions, limits: ARDLimits,
         mediaTools: MediaTools = MediaTools(), factory: @escaping RFBLink.StreamFactory) {
        attempts = ARDAttempts(configuration: configuration, limits: limits, options: options, mediaTools: mediaTools)
        var allowed: RemoteBackendCapabilities = [.updateStatistics, .displayChoice, .sound]
        if configuration.clipboard == .fromMac { allowed.insert(.clipboardReceive) }
        let (parts, mode) = attempts.first()
        core = BackendCore(configuration: PlusRFBConfiguration(host: configuration.host, port: configuration.port),
                           options: options, makeStream: factory, parts: parts, policy: attempts, allowed: allowed,
                           firstMode: mode)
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

    // MARK: Displays

    /// Shows one display of the Mac, or all of them together with nil
    /// (docs/protocol/ard.md 17.2). Granted with `.displayChoice` once the
    /// Mac has sent its layout; a Mac that does not switch within 3 seconds
    /// is told with a mode notice, and the session keeps what it shows.
    @discardableResult
    public func chooseDisplay(_ id: UInt32?) -> Bool {
        core.chooseDisplay(id)
    }

    /// Asks the Mac for a display of so many pixels, in place of its own or
    /// of the one made before (docs/protocol/ard.md 18.5). A turn from lying to
    /// upright or back is a new connection, told as `.connecting` and then
    /// `.connected` again. Not in the interface yet: `requestDisplay(size:)`
    /// comes with the size of a pane, its waits and its limits. False before
    /// `.connected`.
    @discardableResult
    package func askForDisplay(_ size: RemotePixelSize) -> Bool {
        core.askForDisplay(size)
    }
}

extension PlusARDBackend {
    /// For tests: any byte stream in place of the socket, and limits a test
    /// may lower.
    package convenience init(configuration: PlusARDConfiguration, options: RFBOptions = .standard,
                             limits: ARDLimits = .standard,
                             makeStream: @escaping @Sendable () -> any RemoteByteStream) {
        self.init(configuration: configuration, options: options, limits: limits) { () throws(RFBFailure) in
            makeStream()
        }
    }
}
