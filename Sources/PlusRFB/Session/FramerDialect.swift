import Foundation
import RemoteCore

/// What a protocol built on RFB adds to the framer: message types and
/// encodings beyond PlusRFB's own, each with the shape that says where it
/// ends, and whether the host's bytes come in records that the framer is to
/// see one at a time.
///
/// `.plain` adds nothing and changes nothing: the framer is PlusRFB's.
/// Every number here is filled in by whoever makes the dialect; PlusRFB
/// names none of another protocol's.
package struct FramerDialect: Sendable {
    /// True: the framer is fed one record at a time, by `consumeRecord`
    /// only, and keeps the rules of docs/protocol/ard.md 9.5, 10.2 and 10.3
    /// at record edges.
    package var recordBoundaries = false
    /// Message types beyond RFB's four.
    package var messages: [UInt8: MessageShape] = [:]
    /// Encodings beyond PlusRFB's own. A number with a shape here is read
    /// whether the client listed it or not, unless `onlyWhenListed` has it.
    package var rectangles: [Int32: RectangleShape] = [:]
    /// Until the client lists one of these it is an unknown encoding
    /// (docs/protocol/ard.md 10.3).
    package var onlyWhenListed: Set<Int32> = []
    /// For a rectangle delivered with `setsFramebufferSize`: the size in
    /// pixels its unit names, or nil (docs/protocol/ard.md 17.1).
    package var framebufferSize: @Sendable (_ unit: UnsafeRawBufferPointer) -> RemotePixelSize? = { _ in nil }
    /// True: every DesktopSize rectangle is reported as `.desktopSize`, also
    /// one that names the size the framebuffer has already; `.resize` still
    /// comes only for a new size (docs/protocol/ard.md 11.3).
    package var reportsEveryDesktopSize = false
    /// True: the framer announces ServerInit's size itself, as
    /// `.resize(size, .initial)` before the first pixel rectangle, unless a
    /// rectangle that sets the size has announced one first
    /// (docs/protocol/ard.md 17.1). False: whoever made the framer
    /// announced it.
    package var defersInitialSize = false
    /// An unknown message type that begins a record of at most this many
    /// bytes is skipped with its record; 0 skips none.
    package var unknownMessageRecordMaximum = 0
    /// The most unknown messages skipped in one session.
    package var skippedMessageMaximum = 0
    /// Makes, on the decoding queue, what decodes the units the session
    /// driver sends there. Nil: none is sent.
    package var makeDecoderExtension: (@Sendable () -> any DecoderExtension)?

    package static let plain = FramerDialect()

    package init() {}
}

/// Where a message of a dialect ends. Counted from its type byte.
package enum MessageShape: Sendable, Equatable {
    /// A head of `head` bytes, the type byte included, holding a big-endian
    /// length of `width` bytes at `at` that counts the bytes after the
    /// head, at most `maximum`. The head and the first `kept` bytes after it
    /// are one unit; the rest is read and dropped.
    case lengthInHead(head: Int, at: Int, width: Int, maximum: Int, kept: Int)
    /// Ends with the record it begins, whatever its size: the whole record is
    /// one unit. In records only (docs/protocol/ard.md 10.3).
    case wholeRecord
}

/// Where a rectangle of a dialect's encoding ends, and what becomes of its
/// data. Counted from the first byte after the rectangle's header.
package enum RectangleShape: Sendable, Equatable {
    /// The zlib picture of rfb.md 7.9, which PlusRFB decodes and never
    /// lists itself: a pixel rectangle with a 4-byte length, decompressed
    /// in a zlib stream of its own into the Raw path.
    case zlibPicture
    /// A head of `head` bytes holding a big-endian length of `width` bytes
    /// at `at`, which counts the bytes after the head.
    case lengthPrefixed(width: Int, head: Int, at: Int, bound: DataBound, delivery: Delivery)
    /// This many bytes of data.
    case fixed(Int, delivery: Delivery)
    /// No data.
    case empty(delivery: Delivery)

    package enum DataBound: Sendable, Equatable {
        /// What the length field can say.
        case field
        /// At most `factor` bytes a pixel of the rectangle and `slack`
        /// more, with neither side above `sideMaximum`. A length of 0 is
        /// always within it (docs/protocol/ard.md 32, row 27).
        case perPixel(factor: Int, slack: Int, sideMaximum: Int)
    }

    package enum Delivery: Sendable, Equatable {
        /// Put together whole, the head and the data, and handed on as an
        /// `ExtensionUnit`; one longer than `maximum` is read and dropped
        /// with a note. With `setsFramebufferSize` the dialect's
        /// `framebufferSize` reads the unit, and a new size is announced as
        /// `.resize(size, .layout)` before the unit.
        case unit(maximum: Int, setsFramebufferSize: Bool)
        /// Read and dropped, with a note; with `fullRequestAfter`, one
        /// request for everything is owed (docs/protocol/ard.md 10.3).
        case skip(fullRequestAfter: Bool)
    }
}

/// What a dialect adds to the framer's output, beside `FramedItem` and in
/// the same order of the wire.
package enum DialectItem: Sendable {
    case extensionUnit(ExtensionUnit)
    /// A message or a rectangle read and dropped: its kind, and its bytes
    /// after a rectangle's header or from a message's type byte.
    case extensionSkipped(kind: ExtensionKind, bytes: Int)
    /// A DesktopSize rectangle named this size (`reportsEveryDesktopSize`).
    case desktopSize(RemotePixelSize)
    /// Something was dropped that leaves the picture behind: the next
    /// request is to ask for everything.
    case fullRequestOwed
    case recordNote(RecordNote)
}

/// What the framer noted at a record's edge (docs/protocol/ard.md 10.2,
/// 10.3).
package enum RecordNote: Sendable, Equatable {
    /// An unknown message began a record of `size` bytes, and the record was
    /// dropped. Counted as a skip.
    case skipped(type: UInt8, size: Int)
    /// A message that began a record ended `left` bytes before a record
    /// did, and those bytes were dropped. Not an error and not a skip.
    case misaligned(type: UInt8, left: Int)
    /// An update named an encoding the framer cannot read; the rest of its
    /// record was dropped and the update ended there.
    case unknownEncoding(RectHeader)
}

/// What a unit or a skipped piece was.
package enum ExtensionKind: Sendable, Equatable {
    case message(UInt8)
    case rectangle(RectHeader)
}

/// A dialect's message or rectangle put together whole: for a message, from
/// its type byte; for a rectangle, after its header, which `kind` carries.
package struct ExtensionUnit: Sendable {
    package var kind: ExtensionKind
    package var bytes: ChunkSlice
}
