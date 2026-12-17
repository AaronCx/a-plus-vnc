import Foundation

/// What a Standard session sends besides RFB's own messages, each as one
/// message for one record (docs/protocol/ard.md 34.6 has their vectors).
enum StandardMessages {
    /// The display choice (17.2, vector S3): one display by its number.
    static func displayChoice(_ id: UInt32) -> [UInt8] {
        var message: [UInt8] = [ARDNumbers.Message.displayChoice, 0, 0, 0]
        ARDNumbers.append(id, to: &message)
        return message
    }

    /// The display choice of all displays together, as Apple's viewer sent
    /// it (vector S3's second form).
    static let allDisplays: [UInt8] = [ARDNumbers.Message.displayChoice, 1, 0, 0, 0, 0, 0, 0]

    /// The host scale (17.3, vector S4): a 64-bit floating-point number,
    /// high byte first, above 0.
    static func hostScale(_ scale: Double) -> [UInt8] {
        let bits = scale.bitPattern
        return [ARDNumbers.Message.hostScale, 0] + (0..<8).map { UInt8(truncatingIfNeeded: bits >> (56 - 8 * $0)) }
    }

    /// Automatic updates (11.2, vector S2): version 1, display 0, the area
    /// from 0, 0 in the framebuffer's size.
    static func automaticUpdates(width: Int, height: Int) -> [UInt8] {
        var message: [UInt8] = [ARDNumbers.Message.automaticUpdates, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0]
        ARDNumbers.append(UInt16(clamping: width), to: &message)
        ARDNumbers.append(UInt16(clamping: height), to: &message)
        return message
    }

    /// The clipboard watch on (16.3, vector S5).
    static let clipboardWatch: [UInt8] = [ARDNumbers.Message.clipboardWatch, 0, 0, 1, 0, 0, 0, 0]
}
