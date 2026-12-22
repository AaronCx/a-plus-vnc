import Foundation
import RemoteCore

/// The display request, message 29 (docs/protocol/ard.md 18.2): one display
/// of the session's own, with the sizes it may have.
struct DisplayRequest {
    /// One size the display may have.
    struct Mode: Equatable {
        var pixels: RemotePixelSize
        /// The size its windows are laid out in.
        var logical: RemotePixelSize
        /// Pictures a second.
        var rate: Double

        /// Without a logical size, a Retina display: half the pixels each
        /// way.
        init(pixels: RemotePixelSize, logical: RemotePixelSize? = nil, rate: Double = 60) {
            self.pixels = pixels
            self.logical = logical ?? RemotePixelSize(width: pixels.width / 2, height: pixels.height / 2)
            self.rate = rate
        }
    }

    /// The three fields the forms of 18.3 differ in.
    struct Form: Equatable {
        let canChange: UInt32
        let kind: UInt32
        let rotation: UInt32

        /// As Apple's viewer and a program of ours sent it, and a Mac made
        /// the display.
        static let seen = Form(canChange: 0, kind: 0, rotation: 7)
        /// The two forms of the write-up, not tried by us.
        static let fixed = Form(canChange: 0, kind: 0, rotation: 0)
        static let changeable = Form(canChange: 1, kind: 4, rotation: 7)
    }

    /// For the free room in front; cut to what fits. Never empty in what we
    /// send: a request with nothing there has not been tried (18.2).
    var name = "PlusRemote"
    /// The first is the one in use.
    var modes: [Mode]
    var form = Form.seen

    /// The whole message, or nil when there is no mode, there are too many,
    /// or one lies outside the bounds of 18.4.
    func message(limits: ARDLimits) -> [UInt8]? {
        typealias Number = ARDNumbers.DisplayRequest
        guard let first = modes.first, modes.count <= limits.displayModes,
              modes.allSatisfy({ Self.isWithinBounds($0, limits) }) else { return nil }
        let displayBytes = Number.descriptionBytes + modes.count * Number.modeBytes
        var body: [UInt8] = []
        ARDNumbers.append(Number.version, to: &body)
        // One display; no flags.
        ARDNumbers.append(UInt16(1), to: &body)
        ARDNumbers.append(UInt32(0), to: &body)
        ARDNumbers.append(UInt16(displayBytes), to: &body)
        body += Self.nameArea(name)
        ARDNumbers.append(form.canChange, to: &body)
        ARDNumbers.append(form.kind, to: &body)
        for points in [first.logical.width, first.logical.height] {
            let millimetres = Double(points) * Number.millimetresPerInch / Number.pointsPerInch
            ARDNumbers.append(Float(millimetres).bitPattern, to: &body)
        }
        Self.append(modes.map(\.pixels.width).max() ?? 0, modes.map(\.pixels.height).max() ?? 0, to: &body)
        // The mode in use and the one preferred: the first.
        ARDNumbers.append(UInt32(0), to: &body)
        ARDNumbers.append(form.rotation, to: &body)
        ARDNumbers.append(UInt16(modes.count), to: &body)
        for mode in modes {
            Self.append(mode.pixels.width, mode.pixels.height, to: &body)
            Self.append(mode.logical.width, mode.logical.height, to: &body)
            let rate = mode.rate.bitPattern
            ARDNumbers.append(UInt32(truncatingIfNeeded: rate >> 32), to: &body)
            ARDNumbers.append(UInt32(truncatingIfNeeded: rate), to: &body)
            // No high dynamic range.
            ARDNumbers.append(UInt32(0), to: &body)
        }
        var message: [UInt8] = [ARDNumbers.Message.displayRequest, 0]
        ARDNumbers.append(UInt16(body.count), to: &message)
        return message + body
    }

    private static func append(_ width: Int, _ height: Int, to body: inout [UInt8]) {
        ARDNumbers.append(UInt32(clamping: width), to: &body)
        ARDNumbers.append(UInt32(clamping: height), to: &body)
    }

    /// The name up to a zero byte, cut between two characters, with at least
    /// one zero behind it.
    private static func nameArea(_ name: String) -> [UInt8] {
        let size = ARDNumbers.DisplayRequest.nameBytes
        var area: [UInt8] = []
        for character in name.prefix(size) {
            let bytes = Array(character.utf8)
            guard !bytes.contains(0), area.count + bytes.count < size else { break }
            area += bytes
        }
        return area + [UInt8](repeating: 0, count: size - area.count)
    }

    // MARK: Sizes (18.4)

    private static func isWithinBounds(_ mode: Mode, _ limits: ARDLimits) -> Bool {
        let (pixels, logical) = (mode.pixels, mode.logical)
        let sides = 2...limits.displaySide
        guard sides.contains(pixels.width), sides.contains(pixels.height),
              pixels.width % 2 == 0, pixels.height % 2 == 0,
              pixels.width * pixels.height <= limits.displayPixels else { return false }
        return (1...pixels.width).contains(logical.width) && (1...pixels.height).contains(logical.height)
            && mode.rate.isFinite && mode.rate > 0
    }

    /// The size in pixels to ask for, for a pane of the phone's screen in
    /// points and its scale; nil when the pane has no area.
    ///
    /// Both sides are even and within the bounds of 18.4; a pane above them
    /// is made smaller in its own shape first. A height of 64 rows or more is
    /// a multiple of 64: video cuts the picture into four strips and codes
    /// each in rows of 16, so none of them needs rows added (24.3).
    static func size(forPane pane: CGSize, scale: Double, limits: ARDLimits) -> RemotePixelSize? {
        func pixels(_ points: Double) -> Int? {
            // A pane of a third of a point more or less is one of whole
            // pixels; a sum that ends just below one still is.
            let pixels = (points * scale + 0.01).rounded(.down)
            return pixels >= 2 && pixels <= 1_000_000 ? Int(pixels) : nil
        }
        guard scale > 0, var width = pixels(pane.width), var height = pixels(pane.height) else { return nil }
        if max(width, height) > limits.displaySide || width * height > limits.displayPixels {
            let (across, down, side) = (Double(width), Double(height), Double(limits.displaySide))
            let factor = min(side / across, side / down, (Double(limits.displayPixels) / (across * down)).squareRoot())
            width = Int(across * factor)
            height = Int(down * factor)
        }
        width -= width % 2
        height -= height >= 64 ? height % 64 : height % 2
        return width >= 2 && height >= 2 ? RemotePixelSize(width: width, height: height) : nil
    }
}
