import Foundation

/// The host input source (docs/protocol/ard.md 14.4): kept for the
/// overlay only. Our client sends characters, not positions.
struct InputSource: Equatable {
    /// The Mac protects what is typed.
    var isProtected: Bool
    var name: String
}

/// The host model (10.6): its name, for the overlay.
struct HostModel: Equatable {
    var name: String
}

/// Reads the units of 1107, 1109 and 1110, each from its length field on
/// (rows 34 to 36). Every reader goes by the length the framer checked,
/// and answers nil for what does not fit inside it.
enum ExtrasReader {
    /// 1107 (14.3): the keysyms, at most `kept`; the smaller of the count
    /// and what the length allows.
    static func keysyms(_ raw: UnsafeRawBufferPointer, kept: Int) -> [UInt32]? {
        guard raw.count >= 6 else { return nil }
        let count = min(LayoutReader.u16(raw, 4), (raw.count - 6) / 4)
        return (0..<min(count, kept)).map { LayoutReader.u32(raw, 6 + 4 * $0) }
    }

    /// 1109 (14.4): the protection flag and the name, at most `nameKept`
    /// bytes of it. A name longer than what is left drops the unit.
    static func inputSource(_ raw: UnsafeRawBufferPointer, nameKept: Int) -> InputSource? {
        guard raw.count >= 10 else { return nil }
        let length = LayoutReader.u16(raw, 8)
        guard length <= raw.count - 10 else { return nil }
        let name = text(raw, from: 10, count: min(length, nameKept))
        return InputSource(isProtected: LayoutReader.u32(raw, 4) == 1, name: name)
    }

    /// 1110 (10.6): the model's name without its closing zero, at most
    /// `nameKept` bytes. Nil when 22 and the three text lengths are not 2
    /// more than the length: the unit was skipped by its length and its
    /// content is dropped.
    static func model(_ raw: UnsafeRawBufferPointer, nameKept: Int) -> HostModel? {
        guard raw.count >= 18 else { return nil }
        let lengths = [LayoutReader.u16(raw, 12), LayoutReader.u16(raw, 14), LayoutReader.u16(raw, 16)]
        let length = LayoutReader.u16(raw, 0)
        guard 22 + lengths[0] + lengths[1] + lengths[2] == length + 2, raw.count == length + 2 else { return nil }
        var first = lengths[0]
        if first > 0, raw[18 + first - 1] == 0 { first -= 1 }
        return HostModel(name: text(raw, from: 18, count: min(first, nameKept)))
    }

    private static func text(_ raw: UnsafeRawBufferPointer, from start: Int, count: Int) -> String {
        String(decoding: UnsafeRawBufferPointer(rebasing: raw[start..<start + count]), as: UTF8.self)
    }
}
