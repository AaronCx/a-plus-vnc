import Foundation
import RemoteCore

/// What a connection does once its opening is over: how the session
/// starts, and what it does about the items that are not pixels. The link
/// frames, decodes, writes and keeps its limits; the driver decides what to
/// send and when.
///
/// PlusRFB's own is `PlainSession`: RFB's start, and a request for
/// everything after a change of size. A protocol whose host sends updates
/// by itself brings one of its own that tells the flow controller so.
///
/// Confined to the link's queue. Every call answers with effects, which the
/// link carries out in order.
package protocol SessionDriver: AnyObject {
    /// The session begins: ServerInit has arrived, and the framer and the
    /// decoder exist.
    func begin(_ context: SessionContext) -> [SessionEffect]
    /// An item that is not pixels, before it goes on to the decoder:
    /// `FramedItem`'s `.resize` and `.cutText`, and every `DialectItem`.
    func framed(_ item: SessionItem, _ context: SessionContext) -> [SessionEffect]
    /// The first pixel rectangle of an update has begun; once an update.
    func pictureBegan(_ context: SessionContext) -> [SessionEffect]
    /// A timer that an effect armed has fired.
    func timerFired(_ timer: Int, _ context: SessionContext) -> [SessionEffect]
    /// The owner asked for something only the session knows how to send.
    func ownerRequested(_ request: OwnerRequest, _ context: SessionContext) -> [SessionEffect]
    /// The decoder is done with an update that changed pixels, and the frame
    /// sink, if it was told of it, has come back from that call
    /// (docs/protocol/ard.md 29.5).
    func pictureShown(_ context: SessionContext) -> [SessionEffect]
    /// What was handed to `SessionContext.tell`, in the same order: how the
    /// media speaks to its session (docs/protocol/ard.md 29.5).
    func heard(_ news: any Sendable, _ context: SessionContext) -> [SessionEffect]
    /// The stream has ended by itself, for this reason, while the session ran.
    /// A session that knows better than the link what that means answers with
    /// `.fail` (docs/protocol/ard.md 29.5).
    func streamEnded(_ end: RemoteByteStreamEnd, _ context: SessionContext) -> [SessionEffect]
    /// The link is closing: whatever the session runs beside it, such as the
    /// media (docs/protocol/ard.md 29.5), ends now. The last call.
    func ended()
}

extension SessionDriver {
    /// A session that offers nothing to ask for sends nothing.
    package func ownerRequested(_ request: OwnerRequest, _ context: SessionContext) -> [SessionEffect] { [] }
    package func pictureShown(_ context: SessionContext) -> [SessionEffect] { [] }
    package func heard(_ news: any Sendable, _ context: SessionContext) -> [SessionEffect] { [] }
    package func streamEnded(_ end: RemoteByteStreamEnd, _ context: SessionContext) -> [SessionEffect] { [] }
    package func ended() {}
}

/// What an owner can ask of a session through the backend.
package enum OwnerRequest: Sendable, Equatable {
    /// Show the display with this number, or all displays with nil
    /// (`RemoteDesktopBackend.chooseDisplay`; docs/protocol/ard.md 17.2).
    case display(UInt32?)
    /// Make a display of so many pixels (docs/protocol/ard.md 18.5).
    case displaySize(RemotePixelSize)
}

/// What a session driver asks the link to do.
package enum SessionEffect {
    /// Write this message, after everything written before.
    case send([UInt8])
    /// The same for a message that holds secrets, in a record and never in
    /// the clear. Its bytes are wiped once it is sealed, or when the link
    /// closes before that (docs/protocol/ard.md 29.5).
    case sendSecret(SecretBytes)
    /// Send another list of encodings. From here on the framer takes what it
    /// lists and nothing else, and the context has it (docs/protocol/ard.md
    /// 29.5). Not in answer to an item: a list can change between two pieces of
    /// the stream only.
    case listEncodings([Int32])
    /// Call `timerFired` with this number after so long; arming a number
    /// again calls off the earlier one.
    case timer(Int, afterNanoseconds: UInt64)
    case cancelTimer(Int)
    case flow(FlowCommand)
    /// An event for the owner.
    case post(BackendEvent)
    /// A diagnostic for the owner's statistics sink.
    case note(RemoteDiagnostic)
    /// Figures of its video for the same sink.
    case videoStats(RemoteVideoStats)
    /// Hand this unit to the decoding queue, in its place among the
    /// pictures, for the dialect's `DecoderExtension`.
    case decode(ExtensionUnit)
    case fail(RFBFailure)
    /// The session is up: `.connected` is reported now.
    case connected
}

/// What a session driver tells the flow controller.
package enum FlowCommand {
    /// The start's request for everything, alone.
    case started
    /// The host sends updates by itself from here on (docs/protocol/ard.md
    /// 11.2, 11.4): no request goes out, the picture awaited is forgotten,
    /// and the reading limits are all that hold the host back.
    case hostDrivesUpdates(canStop: Bool)
    /// The next request asks for everything, as after a change of size.
    case fullRequestNext
}

/// An item a session driver is shown.
package enum SessionItem {
    /// `.resize` or `.cutText`.
    case framed(FramedItem)
    case dialect(DialectItem)
}

/// What a session driver may know of the connection. It holds no strong
/// reference to the link.
package struct SessionContext {
    package let serverInit: ServerInit
    /// The framebuffer's size as requests name it now.
    package let framebufferSize: RemotePixelSize
    /// The pixel format the client uses.
    package let format: RFBPixelFormat
    /// What SetEncodings lists, or listed already.
    package let encodings: [Int32]
    /// The link's clock, in nanoseconds.
    package let now: UInt64
    /// Where the stream's network connection ended up
    /// (`RemoteByteStream.path`; docs/protocol/ard.md 21.5).
    package var path: RemoteStreamPath? = nil
    /// Nil without a frame sink.
    package var video: VideoScreen? = nil
    /// Hands the driver a value from any thread: `heard` gets it on the
    /// link's queue, unless the link has closed.
    package var tell: @Sendable (any Sendable) -> Void = { _ in }
}

/// RFB's session (docs/protocol/rfb.md 3.11, 8.2): SetPixelFormat and
/// SetEncodings in one write with the first request for everything, both
/// clipboard capabilities, and a request for everything after a
/// DesktopSize that changed the size.
final class PlainSession: SessionDriver {
    func begin(_ context: SessionContext) -> [SessionEffect] {
        guard let list = ClientMessage.setEncodings(context.encodings) else { return [.fail(.internalError)] }
        // One write with nothing between: the format is set before the
        // first request, so no update ever comes in the host's own.
        return [
            .send(ClientMessage.setPixelFormat(context.format)), .send(list), .flow(.started),
            .post(.framebufferSize(context.framebufferSize)),
            .post(.established([.clipboardSend, .clipboardReceive, .updateStatistics],
                               isAppleHost: context.serverInit.isAppleHost)),
            .connected,
        ]
    }

    func framed(_ item: SessionItem, _ context: SessionContext) -> [SessionEffect] {
        guard case .framed(.resize(_, .desktopSize)) = item else { return [] }
        return [.flow(.fullRequestNext)]
    }

    func pictureBegan(_ context: SessionContext) -> [SessionEffect] { [] }

    func timerFired(_ timer: Int, _ context: SessionContext) -> [SessionEffect] { [] }
}
