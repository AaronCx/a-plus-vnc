import Foundation

/// Why a pasteboard's list was dropped (rows 46 to 50): numbers and words,
/// never its content.
struct PasteboardDropped: Error, Equatable {
    var detail: String
}

/// Reads the decompressed list of message 31 (docs/protocol/ard.md 16.4):
/// the first `public.utf8-plain-text`, else the first
/// `public.utf16-plain-text` (high byte first), else none. Every other item
/// is skipped; pictures, files and styled text are never kept.
enum PasteboardReader {
    static let utf8Type = Array("public.utf8-plain-text".utf8)
    static let utf16Type = Array("public.utf16-plain-text".utf8)

    /// Nil: no text in it, an empty clipboard included.
    static func text(_ list: [UInt8], limits: ARDLimits) -> Result<String?, PasteboardDropped> {
        // An empty clipboard: not even the number of items (16.4).
        guard !list.isEmpty else { return .success(nil) }
        var at = 0
        func number() -> Int? {
            guard list.count - at >= 4 else { return nil }
            defer { at += 4 }
            return list[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
        }
        /// A length and that many bytes, within what is left (row 50).
        func piece(most: Int) -> ArraySlice<UInt8>? {
            guard let length = number(), length <= most, length <= list.count - at else { return nil }
            defer { at += length }
            return list[at..<at + length]
        }
        guard let count = number() else { return .failure(PasteboardDropped(detail: "no count")) }
        var utf8: ArraySlice<UInt8>?
        var utf16: ArraySlice<UInt8>?
        // Row 46: the rest is not read.
        for item in 0..<min(count, limits.pasteboardItems) {
            // Row 47.
            guard let name = piece(most: limits.pasteboardNameBytes), number() != nil, let others = number() else {
                return .failure(PasteboardDropped(detail: "item \(item): its name"))
            }
            // Row 48.
            guard others <= limits.pasteboardOtherNames else {
                return .failure(PasteboardDropped(detail: "item \(item): \(others) other names"))
            }
            for _ in 0..<others {
                guard piece(most: limits.pasteboardNameBytes) != nil, piece(most: .max) != nil else {
                    return .failure(PasteboardDropped(detail: "item \(item): another name"))
                }
            }
            guard let data = piece(most: .max) else { return .failure(PasteboardDropped(detail: "item \(item): data")) }
            if utf8 == nil, name.elementsEqual(utf8Type) { utf8 = data }
            if utf16 == nil, name.elementsEqual(utf16Type) { utf16 = data }
        }
        guard let chosen = utf8 ?? utf16 else { return .success(nil) }
        // Row 49: dropped, not cut.
        guard chosen.count <= limits.clipboardTextBytes else {
            return .failure(PasteboardDropped(detail: "a text of \(chosen.count) bytes"))
        }
        if utf8 != nil { return .success(String(decoding: chosen, as: UTF8.self)) }
        let units = stride(from: chosen.startIndex, to: chosen.endIndex - 1, by: 2).map {
            UInt16(chosen[$0]) << 8 | UInt16(chosen[$0 + 1])
        }
        return .success(String(decoding: units, as: UTF16.self))
    }
}
