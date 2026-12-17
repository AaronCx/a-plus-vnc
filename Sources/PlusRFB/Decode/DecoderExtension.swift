import RemoteCore

/// What waits for the decoder, in the order of the wire: the framer's
/// items, and a dialect's items that the session driver sent there.
enum LaneItem: Sendable {
    case framed(FramedItem)
    case dialect(DialectItem)
}

/// Decodes a dialect's units on the decoding queue, in the order of the
/// wire with the pictures: a pointer shape, the pointer's place, clipboard
/// text. Units that only steer the session never come here: the session
/// driver handles them on the link.
///
/// Made on the decoding queue by the dialect's factory, and used there
/// only.
package protocol DecoderExtension: AnyObject {
    /// What one unit delivers; a failure ends the connection.
    func decode(_ unit: ExtensionUnit) -> Result<[ExtensionOutput], RFBFailure>
}

/// What a `DecoderExtension` hands on, each through the way PlusRFB's own
/// items of the kind take.
package enum ExtensionOutput: Sendable {
    case cursor(CursorShape)
    /// Where the host's pointer is, in framebuffer pixels.
    case pointer(x: Int, y: Int)
    case clipboard(String)
    case note(RemoteDiagnostic)
}
