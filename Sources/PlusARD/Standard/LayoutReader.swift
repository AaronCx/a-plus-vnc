import Foundation
import RemoteCore

/// One display as a layout names it (docs/protocol/ard.md 17.1).
struct LayoutDisplay: Equatable {
    /// The display's own scale: 2 on a Retina display.
    var scale: Double
    /// The host scale this viewer asked for, else 1.
    var hostScale: Double
    /// macOS's number for it, the one the display choice names (17.2).
    var id: UInt32
    /// Its place in the desktop's units and in the Mac's pixels, in the
    /// order read (31 row 50): y, x, height, width.
    var place: [Int]
    var pixelPlace: [Int]
    var flags: UInt32

    var isMain: Bool { flags & 1 != 0 }
    var pixelSize: RemotePixelSize { RemotePixelSize(width: pixelPlace[3], height: pixelPlace[2]) }
}

/// A display layout, read (17.1; rows 32 and 33).
struct DisplayLayout: Equatable {
    var version: Int
    var logicalSize: RemotePixelSize
    var pixelSize: RemotePixelSize
    /// The display shown, or nil for `ffffffff`: none, or all of them.
    var current: UInt32?
    var flags: UInt32
    /// The first 16 whole displays; none for a version other than 5.
    var displays: [LayoutDisplay]
    /// Whole displays beyond those kept, read and dropped.
    var displaysDropped = 0
    /// Bytes after the last whole display (row 33: uneven).
    var unevenBytes = 0

    /// The display whose flags have bit 1, else the first.
    var main: LayoutDisplay? { displays.first(where: { $0.isMain }) ?? displays.first }

    /// The displays for the owner (design 6.2).
    var remoteDisplays: [RemoteDisplay] {
        displays.map { RemoteDisplay(id: $0.id, isMain: $0.isMain, pixelSize: $0.pixelSize) }
    }

    /// The display a picture shows: the current one, else the main one.
    var shown: LayoutDisplay? {
        if let current, let display = displays.first(where: { $0.id == current }) { return display }
        return main
    }
}

/// Reads a layout's unit: its bytes from the length field on, as the
/// framer put it together (design 2.5).
enum LayoutReader {
    static let headBytes = 22
    static let displayBytes = 56
    static let versionRead = 5

    /// The size in pixels, at offsets 8 and 10, or nil when the length
    /// says less than 10 bytes (row 33).
    static func pixelSize(_ raw: UnsafeRawBufferPointer, lengthMinimum: Int = 10) -> RemotePixelSize? {
        guard raw.count >= 12, u16(raw, 0) >= lengthMinimum else { return nil }
        return RemotePixelSize(width: u16(raw, 8), height: u16(raw, 10))
    }

    /// The whole layout, or nil when it is too short to read (row 33).
    static func read(_ raw: UnsafeRawBufferPointer, limits: ARDLimits) -> DisplayLayout? {
        guard let pixels = pixelSize(raw, lengthMinimum: limits.layoutLengthMinimum) else { return nil }
        let version = u16(raw, 2)
        var layout = DisplayLayout(version: version,
                                   logicalSize: RemotePixelSize(width: u16(raw, 4), height: u16(raw, 6)),
                                   pixelSize: pixels, current: nil, flags: 0, displays: [])
        // Another version: the first four fields only (17.1).
        guard version == versionRead, raw.count >= headBytes else { return layout }
        let current = u32(raw, 12)
        layout.current = current == 0xffff_ffff ? nil : current
        layout.flags = u32(raw, 16)
        let whole = (raw.count - headBytes) / displayBytes
        layout.unevenBytes = (raw.count - headBytes) % displayBytes
        for index in 0..<min(whole, limits.displaysKept) {
            layout.displays.append(display(raw, at: headBytes + index * displayBytes))
        }
        layout.displaysDropped = max(0, whole - limits.displaysKept)
        return layout
    }

    private static func display(_ raw: UnsafeRawBufferPointer, at start: Int) -> LayoutDisplay {
        let place = (0..<4).map { u16(raw, start + 20 + 2 * $0) }
        let pixelPlace = (0..<4).map { u16(raw, start + 28 + 2 * $0) }
        return LayoutDisplay(scale: double(raw, start), hostScale: double(raw, start + 8), id: u32(raw, start + 16),
                             place: place, pixelPlace: pixelPlace, flags: u32(raw, start + 36))
    }

    // MARK: Numbers, high byte first

    static func u16(_ raw: UnsafeRawBufferPointer, _ at: Int) -> Int {
        Int(raw[at]) << 8 | Int(raw[at + 1])
    }

    static func u32(_ raw: UnsafeRawBufferPointer, _ at: Int) -> UInt32 {
        var value: UInt32 = 0
        for offset in 0..<4 { value = value << 8 | UInt32(raw[at + offset]) }
        return value
    }

    static func double(_ raw: UnsafeRawBufferPointer, _ at: Int) -> Double {
        var bits: UInt64 = 0
        for offset in 0..<8 { bits = bits << 8 | UInt64(raw[at + offset]) }
        return Double(bitPattern: bits)
    }
}
