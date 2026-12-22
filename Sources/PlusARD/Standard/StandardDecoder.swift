import Foundation
import PlusRFB
import RemoteCore

/// Decodes on the decoding queue what a Standard session sends there, in
/// the order of the wire with the pictures: Apple's cursor shape (1104,
/// docs/protocol/ard.md 13.1 and 13.2), the pointer's place (1100, 13.3),
/// the Mac's clipboard (message 31, 16.4), which the session sends here
/// only with `clipboard: .fromMac`, and every layout the session took
/// (1105, 17.1), for its host scale.
final class StandardDecoder: DecoderExtension {
    /// A shape kept under its number (row 31).
    private struct Kept {
        var pixels: CursorPixels
        var used: Int
    }

    private let limits: ARDLimits
    /// The host scale of the display shown, for the cursor's size (13.4;
    /// design 4.6): taken from the layouts in the order of the wire, so a
    /// shape is drawn at the scale of the layout before it, whenever the
    /// owner's display choice or the Mac changes it.
    private var scale: Double
    /// The shapes' zlib stream, and the pasteboard's, when one is open
    /// (12.4).
    private var stream: Inflater?
    private var pasteboardStream: Inflater?
    /// The last text handed on: the same text is not handed on again.
    private var lastText: String?
    private var kept: [UInt32: Kept] = [:]
    private var keptBytes = 0
    private var uses = 0

    /// `scale`: the host scale before the first layout.
    init(limits: ARDLimits, scale: Double = 1) {
        self.limits = limits
        self.scale = scale
    }

    func decode(_ unit: ExtensionUnit) -> Result<[ExtensionOutput], RFBFailure> {
        guard case .rectangle(let header) = unit.kind else {
            guard case .message(ARDNumbers.Message.pasteboard) = unit.kind else { return .success([]) }
            return pasteboard(unit.bytes.withBytes { Array($0) })
        }
        switch header.encoding {
        case ARDNumbers.Encoding.pointerPlace:
            // The session driver sends only a place inside the framebuffer.
            return .success([.pointer(x: header.x, y: header.y)])
        case ARDNumbers.Encoding.cursorShape:
            let bytes = unit.bytes.withBytes { Array($0) }
            return shape(header, bytes)
        case ARDNumbers.Encoding.layout:
            let shown = unit.bytes.withBytes { LayoutReader.read($0, limits: limits)?.shown }
            if let factor = shown?.hostScale, factor.isFinite, factor > 0 { scale = min(1, factor) }
            return .success([])
        default:
            return .success([])
        }
    }

    // MARK: The shape

    private func shape(_ header: RectHeader, _ bytes: [UInt8]) -> Result<[ExtensionOutput], RFBFailure> {
        guard bytes.count >= 8 else { return .failure(.protocolError("cursor shape: \(bytes.count) bytes")) }
        let number = bytes[0..<4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let data = Array(bytes[8...])
        // n of 0: the kept shape with its kept hot spot; an unknown number
        // keeps the last shape (13.1).
        guard !data.isEmpty else {
            guard var known = kept[number] else {
                return .success([.note(RemoteDiagnostic(code: "cursor.unknown", detail: "number \(number)"))])
            }
            uses += 1
            known.used = uses
            kept[number] = known
            return .success([.cursor(.pixels(scaled(known.pixels)))])
        }
        let width = header.width
        let height = header.height
        // A new shape of no size is the hidden pointer (13.3). Its data
        // still goes through the stream, which the shapes after it continue
        // (12.4); what it makes is dropped.
        let hidden = width <= 0 || height <= 0
        let expected: Int? = hidden ? nil : 5 * width * height
        var outputs: [ExtensionOutput] = []
        let inflated: [UInt8]
        switch Self.inflate(data, expected: expected, stream: &stream, name: "cursor", outputs: &outputs) {
        case .failure(let failure): return .failure(failure)
        case .success(nil): return .success(hidden ? outputs + [.cursor(.empty)] : outputs)
        case .success(let image?): inflated = image
        }
        guard let pixels = Self.pixels(inflated, width: width, height: height, hotspotX: header.x,
                                       hotspotY: header.y) else {
            // No opacity anywhere: hidden (13.3).
            return .success(outputs + [.cursor(.empty)])
        }
        keep(pixels, number: number)
        return .success(outputs + [.cursor(.pixels(scaled(pixels)))])
    }

    /// The shape's data through the right stream (12.4): a new one when a
    /// new decompressor accepts its first two bytes, else the one before.
    /// Nil: the shape is dropped with a note, the session goes on (row 29).
    /// With no `expected` size, all of the data goes through the stream, so
    /// that it stays in step, and what it makes is dropped: nil but for a
    /// failure. The dialect bounds such data by row 27's slack, and so what
    /// it can make.
    private static func inflate(_ data: [UInt8], expected: Int?, stream: inout Inflater?, name: String,
                                outputs: inout [ExtensionOutput]) -> Result<[UInt8]?, RFBFailure> {
        guard data.count >= 2 else { return .failure(.protocolError("\(name): damaged data")) }
        var start = 0
        if let fresh = Inflater(named: name), Self.accepts(fresh, data) {
            stream = fresh
            start = 2
            outputs.append(.note(RemoteDiagnostic(code: "\(name).stream", detail: "began")))
        } else if stream == nil {
            return .failure(.protocolError("\(name): damaged data, no stream to continue"))
        } else {
            outputs.append(.note(RemoteDiagnostic(code: "\(name).stream", detail: "continued")))
        }
        guard let inflater = stream else { return .failure(.internalError) }
        // Kept: one byte more than expected, to see a shape that is too
        // long. Dropped: one room, written over again and again.
        let keeps = expected != nil
        var image = [UInt8](repeating: 0, count: (expected ?? 4_095) + 1)
        var produced = 0
        var failed = false
        data.withUnsafeBytes { raw in
            image.withUnsafeMutableBytes { room in
                var at = start
                while true {
                    // Dropped: on until nothing is left in the stream.
                    if keeps, at >= raw.count || produced >= room.count { break }
                    let into = keeps ? UnsafeMutableRawBufferPointer(rebasing: room[produced...]) : room
                    do throws(RFBFailure) {
                        let step = try inflater.inflate(UnsafeRawBufferPointer(rebasing: raw[at...]), into: into)
                        at += step.consumed
                        produced += step.written
                        if step.ended || (step.consumed == 0 && step.written == 0) { break }
                    } catch {
                        failed = true
                        break
                    }
                }
            }
        }
        if failed || inflater.finished { stream = nil }
        guard let expected else {
            if failed { outputs.append(.note(RemoteDiagnostic(code: "\(name).dropped", detail: "damaged data"))) }
            return .success(nil)
        }
        guard !failed, produced == expected else {
            let detail = failed ? "damaged data" : "\(produced) bytes for \(expected)"
            outputs.append(.note(RemoteDiagnostic(code: "\(name).dropped", detail: detail)))
            return .success(nil)
        }
        image.removeLast()
        return .success(image)
    }

    // MARK: The clipboard

    /// Message 31 (16.4; rows 43 to 50): never ends the session for what is
    /// inside its list; the text is handed on when it differs from the last.
    private func pasteboard(_ bytes: [UInt8]) -> Result<[ExtensionOutput], RFBFailure> {
        guard bytes.count >= 16 else { return .failure(.protocolError("pasteboard: \(bytes.count) bytes")) }
        let size = Self.u32(bytes, 8)
        let compressed = Self.u32(bytes, 12)
        var outputs: [ExtensionOutput] = []
        if bytes[2] != 0 { outputs.append(Self.note("clipboard.promise", "\(bytes[2])")) }
        // Cut by the dialect at 2 MiB, or too large once decompressed: read
        // and dropped (row 44, design 2.5).
        guard bytes.count - 16 == compressed else {
            return .success(outputs + [Self.note("clipboard.dropped", "\(compressed) compressed bytes")])
        }
        guard size <= limits.pasteboardUncompressedMaximum else {
            return .success(outputs + [Self.note("clipboard.dropped", "\(size) bytes once decompressed")])
        }
        guard compressed > 0 else { return .success(outputs) }
        let list: [UInt8]
        switch Self.inflate(Array(bytes[16...]), expected: size, stream: &pasteboardStream, name: "clipboard",
                            outputs: &outputs) {
        case .failure(let failure): return .failure(failure)
        case .success(nil): return .success(outputs)
        case .success(let inflated?): list = inflated
        }
        switch PasteboardReader.text(list, limits: limits) {
        case .failure(let reason):
            return .success(outputs + [Self.note("clipboard.dropped", reason.detail)])
        case .success(nil):
            return .success(outputs)
        case .success(let text?):
            guard text != lastText else { return .success(outputs) }
            lastText = text
            return .success(outputs + [.clipboard(text)])
        }
    }

    private static func note(_ code: String, _ detail: String) -> ExtensionOutput {
        .note(RemoteDiagnostic(code: code, detail: detail))
    }

    private static func u32(_ bytes: [UInt8], _ at: Int) -> Int {
        bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
    }

    /// Whether these bytes begin as a zlib stream of their own does (12.4).
    static func beginsAStream(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard bytes.count >= 2, let fresh = Inflater(named: "stream") else { return false }
        return accepts(fresh, Array(bytes[..<2]))
    }

    /// A new decompressor takes these two bytes as the start of a stream.
    private static func accepts(_ inflater: Inflater, _ data: [UInt8]) -> Bool {
        var room: [UInt8] = [0]
        return data.withUnsafeBytes { raw in
            room.withUnsafeMutableBytes { out in
                do throws(RFBFailure) {
                    let step = try inflater.inflate(UnsafeRawBufferPointer(rebasing: raw[0..<2]), into: out)
                    return step.consumed == 2
                } catch {
                    return false
                }
            }
        }
    }

    /// Colours (blue, green, red and a fourth byte that is ignored), taken
    /// as multiplied by the opacity already, then the opacity (13.2), into
    /// the surface's layout. Nil when no pixel has any opacity.
    static func pixels(_ image: [UInt8], width: Int, height: Int, hotspotX: Int,
                       hotspotY: Int) -> CursorPixels? {
        let count = width * height
        var bytes = [UInt8](repeating: 0, count: 4 * count)
        var seen = false
        for index in 0..<count {
            let alpha = image[4 * count + index]
            if alpha > 0 { seen = true }
            bytes[4 * index] = min(image[4 * index], alpha)
            bytes[4 * index + 1] = min(image[4 * index + 1], alpha)
            bytes[4 * index + 2] = min(image[4 * index + 2], alpha)
            bytes[4 * index + 3] = alpha
        }
        guard seen else { return nil }
        // Row 30: the hot spot moved to the nearest point inside.
        return CursorPixels(width: width, height: height, hotspotX: min(max(hotspotX, 0), width - 1),
                            hotspotY: min(max(hotspotY, 0), height - 1), bytes: bytes)
    }

    /// Row 31: 256 shapes and 32 MiB, the one used longest ago forgotten.
    private func keep(_ pixels: CursorPixels, number: UInt32) {
        if let old = kept.removeValue(forKey: number) { keptBytes -= old.pixels.bytes.count }
        uses += 1
        kept[number] = Kept(pixels: pixels, used: uses)
        keptBytes += pixels.bytes.count
        while kept.count > limits.cursorShapesKept || keptBytes > limits.cursorShapeBytesKept,
              let oldest = kept.min(by: { $0.value.used < $1.value.used }) {
            kept[oldest.key] = nil
            keptBytes -= oldest.value.pixels.bytes.count
        }
    }

    /// The shape made smaller with the host scale (13.4; design 4.6): each
    /// 2 by 2 block averaged at one half, nearest neighbour at any other
    /// scale below 1.
    func scaled(_ pixels: CursorPixels) -> CursorPixels {
        Self.scaled(pixels, by: scale)
    }

    static func scaled(_ pixels: CursorPixels, by factor: Double) -> CursorPixels {
        guard factor < 1, factor > 0 else { return pixels }
        if factor == 0.5 { return halved(pixels) }
        let width = max(1, Int((Double(pixels.width) * factor).rounded()))
        let height = max(1, Int((Double(pixels.height) * factor).rounded()))
        var bytes = [UInt8](repeating: 0, count: 4 * width * height)
        for y in 0..<height {
            let source = min(pixels.height - 1, Int(Double(y) / factor))
            for x in 0..<width {
                let from = 4 * (source * pixels.width + min(pixels.width - 1, Int(Double(x) / factor)))
                for channel in 0..<4 { bytes[4 * (y * width + x) + channel] = pixels.bytes[from + channel] }
            }
        }
        return CursorPixels(width: width, height: height,
                            hotspotX: min(width - 1, Int(Double(pixels.hotspotX) * factor)),
                            hotspotY: min(height - 1, Int(Double(pixels.hotspotY) * factor)), bytes: bytes)
    }

    private static func halved(_ pixels: CursorPixels) -> CursorPixels {
        let width = (pixels.width + 1) / 2
        let height = (pixels.height + 1) / 2
        var bytes = [UInt8](repeating: 0, count: 4 * width * height)
        for y in 0..<height {
            for x in 0..<width {
                var sums = [0, 0, 0, 0]
                var count = 0
                for dy in 0..<2 where 2 * y + dy < pixels.height {
                    for dx in 0..<2 where 2 * x + dx < pixels.width {
                        let from = 4 * ((2 * y + dy) * pixels.width + 2 * x + dx)
                        for channel in 0..<4 { sums[channel] += Int(pixels.bytes[from + channel]) }
                        count += 1
                    }
                }
                for channel in 0..<4 { bytes[4 * (y * width + x) + channel] = UInt8(sums[channel] / count) }
            }
        }
        return CursorPixels(width: width, height: height, hotspotX: pixels.hotspotX / 2,
                            hotspotY: pixels.hotspotY / 2, bytes: bytes)
    }
}
