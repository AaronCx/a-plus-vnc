import Foundation
import PlusRFB
import RemoteCore

/// What the framer reads in the records of a Standard session
/// (docs/protocol/ard.md 10.3; design 2.5, the table "The Standard dialect,
/// number by number"). Offsets count from a rectangle's first byte of data,
/// which is its length field.
///
/// A number with a shape here is read whether it was listed or not: a Mac
/// sends 1103, 1010 and 1011 unasked (12.1). 1101 is listed and has no
/// shape: its layout is unknown (10.3, 33.9), so it meets the framer's rule
/// for an unknown encoding, and the session driver counts it.
enum StandardDialect {
    static func make(limits: ARDLimits, rfbLimits: RFBLimits, clipboard: PlusARDConfiguration.Clipboard,
                     scale: CursorScale = CursorScale()) -> FramerDialect {
        // The basic session's: the status notice, the zlib picture, the
        // key change, and the bounds on unknown messages.
        var dialect = BasicSession.dialect(limits)
        typealias Number = ARDNumbers.Encoding
        // Message 31 (16.4, rows 43 to 50): the head and, with `.fromMac`,
        // the start of its compressed data; with `.off` nothing is kept.
        let kept = clipboard == .fromMac ? limits.pasteboardUnitBytes : 0
        dialect.messages[ARDNumbers.Message.pasteboard] = .lengthInHead(head: 16, at: 12, width: 4,
                                                                        maximum: Int(Int32.max), kept: kept)
        dialect.messages[ARDNumbers.Message.mediaAnswer] = .wholeRecord
        let extras = RectangleShape.Delivery.unit(maximum: limits.extrasUnitMaximum, setsFramebufferSize: false)
        let layout = RectangleShape.Delivery.unit(maximum: limits.extrasUnitMaximum, setsFramebufferSize: true)
        let tiles = RectangleShape.DataBound.perPixel(factor: limits.adaptiveTilesBytesPerPixel,
                                                      slack: limits.adaptiveTilesSlack,
                                                      sideMaximum: limits.adaptiveTilesSide)
        let shape = RectangleShape.DataBound.perPixel(factor: limits.cursorBytesPerPixel, slack: limits.cursorSlack,
                                                      sideMaximum: limits.cursorSide)
        let cursor = RectangleShape.Delivery.unit(maximum: limits.cursorUnitMaximum, setsFramebufferSize: false)
        dialect.rectangles[Number.adaptiveTiles] = .lengthPrefixed(width: 4, head: 4, at: 0, bound: tiles,
                                                                   delivery: .skip(fullRequestAfter: true))
        dialect.rectangles[Number.mediaAnnouncement] = .lengthPrefixed(width: 2, head: 2, at: 0, bound: .field,
                                                                       delivery: .skip(fullRequestAfter: false))
        dialect.rectangles[Number.layout] = .lengthPrefixed(width: 2, head: 2, at: 0, bound: .field, delivery: layout)
        for number in [Number.extraKeysyms, Number.inputSource, Number.hostModel] {
            dialect.rectangles[number] = .lengthPrefixed(width: 2, head: 2, at: 0, bound: .field, delivery: extras)
        }
        dialect.rectangles[Number.pointerPlace] = .empty(delivery: .unit(maximum: 0, setsFramebufferSize: false))
        dialect.rectangles[Number.cursorShape] = .lengthPrefixed(width: 4, head: 8, at: 4, bound: shape,
                                                                 delivery: cursor)
        // The layout sets the framebuffer's size (17.1). A size beyond row
        // 22 is not announced: the session driver decides (design 4.2).
        dialect.framebufferSize = { raw in
            guard let size = LayoutReader.pixelSize(raw) else { return nil }
            guard (try? rfbLimits.checkFramebuffer(width: size.width, height: size.height)) != nil else { return nil }
            return size
        }
        // The cursor's shapes and the pointer's place are decoded in the
        // order of the wire with the pictures (design 4.6).
        dialect.makeDecoderExtension = { StandardDecoder(limits: limits, scale: scale) }
        dialect.reportsEveryDesktopSize = true
        // The surface waits for the first layout or the first picture
        // (17.1; design 4.1).
        dialect.defersInitialSize = true
        return dialect
    }
}
