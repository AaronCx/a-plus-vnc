import RemoteCore

/// Turns the owner's input calls into the bytes of whole messages
/// (docs/protocol/rfb.md, sections 5.4 and 5.5).
///
/// It lives on the main actor beside the backend, sends nothing itself and
/// knows three things: the framebuffer's size, to keep a position inside it;
/// the buttons that were last said to be down, because every PointerEvent
/// carries the whole state and a wheel step must not let go of a drag; and
/// whether the host greeted as a Mac does.
struct InputEncoder {
    /// The framebuffer as the owner was last told of it. Nil: not known,
    /// and then there is no pointer to move.
    var framebufferSize: RemotePixelSize?
    /// The host announced the version a Mac's Screen Sharing does (rfb.md
    /// 15.5, row 11).
    var isAppleHost = false
    /// The size the host counts pointer positions in, when it is not the
    /// framebuffer's (docs/protocol/ard.md 15.2). Nil: framebuffer pixels,
    /// the RFC's reading. PlusRFB never sets it.
    var pointerSpace: RemotePixelSize?
    /// The buttons the last `pointer` call named, as a PointerEvent carries
    /// them.
    private(set) var heldButtons: UInt8 = 0

    private let limits: RFBLimits

    init(limits: RFBLimits = .standard) {
        self.limits = limits
    }

    /// One KeyEvent for one call: nothing is paired, delayed or repeated.
    func key(_ keysym: RemoteKeysym, down: Bool) -> [UInt8] {
        let value = isAppleHost ? AppleKeyMap.translate(keysym.rawValue) : keysym.rawValue
        return ClientMessage.keyEvent(keysym: value, down: down)
    }

    /// One PointerEvent, whatever changed: the message carries every button
    /// there is. The three buttons of the interface are the protocol's three
    /// low bits in the same order. Empty while the framebuffer's size is not
    /// known.
    mutating func pointer(x: Int, y: Int, buttons: RemotePointerButtons) -> [UInt8] {
        guard let place = place(x: x, y: y) else { return [] }
        var mask: UInt8 = 0
        if buttons.contains(.left) { mask |= RFBNumbers.PointerMask.left }
        if buttons.contains(.middle) { mask |= RFBNumbers.PointerMask.middle }
        if buttons.contains(.right) { mask |= RFBNumbers.PointerMask.right }
        heldButtons = mask
        return ClientMessage.pointerEvent(mask: mask, x: place.x, y: place.y)
    }

    /// No button is down any more: a new connection's host never saw the
    /// press of one held for the last, so its wheel steps carry none until
    /// the next `pointer` call.
    mutating func forgetHeldButtons() {
        heldButtons = 0
    }

    /// Two PointerEvents for every whole step: the held buttons with the
    /// wheel's bit, then the held buttons alone. So when the call is done no
    /// wheel button is left down, and a drag goes on. Vertical steps first.
    /// At most so many steps on each axis for one call (rfb.md 19, row 31).
    /// The messages of `scrollMessages`, joined.
    func scroll(x: Int, y: Int, dx: Int, dy: Int) -> [UInt8] {
        scrollMessages(x: x, y: y, dx: dx, dy: dy).flatMap { $0 }
    }

    /// The PointerEvents of `scroll`, one message each, so that a link that
    /// wraps every message on its own can do so.
    func scrollMessages(x: Int, y: Int, dx: Int, dy: Int) -> [[UInt8]] {
        guard let place = place(x: x, y: y) else { return [] }
        var messages: [[UInt8]] = []
        func turn(_ steps: Int, _ above: UInt8, _ below: UInt8) {
            // The magnitude has a value for every Int.
            let count = Int(min(steps.magnitude, UInt(max(0, limits.wheelStepsPerCall))))
            let wheel = steps > 0 ? above : below
            for _ in 0..<count {
                messages.append(ClientMessage.pointerEvent(mask: heldButtons | wheel, x: place.x, y: place.y))
                messages.append(ClientMessage.pointerEvent(mask: heldButtons, x: place.x, y: place.y))
            }
        }
        turn(dy, RFBNumbers.PointerMask.wheelDown, RFBNumbers.PointerMask.wheelUp)
        turn(dx, RFBNumbers.PointerMask.wheelRight, RFBNumbers.PointerMask.wheelLeft)
        return messages
    }

    /// The position inside the framebuffer: 0 to one less than each side
    /// (rfb.md 5.5), and never more than 16 bits can say. With a pointer
    /// space, the same place in it: each axis multiplied by the space and
    /// divided by the framebuffer, then kept below the space's side
    /// (ard.md 15.2).
    private func place(x: Int, y: Int) -> (x: UInt16, y: UInt16)? {
        guard let size = framebufferSize, size.width > 0, size.height > 0 else { return nil }
        let inside = (x: min(max(0, x), size.width - 1), y: min(max(0, y), size.height - 1))
        guard let space = pointerSpace, space.width > 0, space.height > 0 else {
            return (UInt16(clamping: inside.x), UInt16(clamping: inside.y))
        }
        return (UInt16(clamping: Self.scale(inside.x, from: size.width, to: space.width)),
                UInt16(clamping: Self.scale(inside.y, from: size.height, to: space.height)))
    }

    /// `value * to / from`, for `0 <= value < from`, in arithmetic that
    /// cannot overflow: the quotient is below `to`.
    private static func scale(_ value: Int, from: Int, to: Int) -> Int {
        let product = value.multipliedFullWidth(by: to)
        return from.dividingFullWidth(product).quotient
    }
}

/// The modifier keysyms a Mac's screen sharing is sent in place of the ones
/// the interface uses (rfb.md 15.5, row 11).
///
/// The interface names Option `Alt` and Command `Super`, and leaves it to a
/// backend to send what its host expects. For a host that greets as a Mac
/// does, Alt goes out as Meta and Super as Hyper. The only evidence for that
/// is what an earlier client does; whether a Mac takes them for Option and
/// Command is still to be seen on one (rfb.md 15.6, row 9). Both clients use
/// it (docs/protocol/ard.md 14.2).
enum AppleKeyMap {
    static func translate(_ keysym: UInt32) -> UInt32 {
        switch keysym {
        case RFBNumbers.AppleModifier.altLeft: return RFBNumbers.AppleModifier.metaLeft
        case RFBNumbers.AppleModifier.altRight: return RFBNumbers.AppleModifier.metaRight
        case RFBNumbers.AppleModifier.superLeft: return RFBNumbers.AppleModifier.hyperLeft
        case RFBNumbers.AppleModifier.superRight: return RFBNumbers.AppleModifier.hyperRight
        default: return keysym
        }
    }
}
