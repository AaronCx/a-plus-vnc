import Foundation

/// Reads data out of a binary property list that a Mac sent: a dictionary
/// whose names are ASCII text (docs/protocol/ard.md 20.7).
///
/// Ours, because the system's reader is not safe enough for bytes from a
/// network. `PropertyListSerialization` stops at 512 levels and at a list
/// that holds itself, but a set of two equal towers of arrays, each floor
/// holding the next one twice, makes it compare them floor by floor: 490
/// bytes, the size of a real one, took it 16 seconds and more, so no limit
/// on the size helps. This one follows no reference further than from the
/// dictionary to a name and to its data, so its work is bounded by the
/// entries.
///
/// The layout, as the system writes it: `bplist00`; the objects; the place of
/// each object; 32 bytes at the end with the width of a place, the width of
/// a reference, the number of objects, the first object and where the places
/// begin. An object begins with its kind in the high half of a byte and its
/// count in the low half; 15 there means that the count follows as a number.
enum FlatPropertyList {
    private enum Kind {
        static let number: UInt8 = 0x1
        static let data: UInt8 = 0x4
        static let ascii: UInt8 = 0x5
        static let dictionary: UInt8 = 0xd
    }

    private static let front = Array("bplist00".utf8)
    private static let endBytes = 32

    /// The data under each of `names`, or nil when the list cannot be read or
    /// one of them is missing or not data. Other entries are passed over.
    static func data(named names: [String], in raw: UnsafeRawBufferPointer, limits: ARDLimits) -> [String: [UInt8]]? {
        guard raw.count <= limits.mediaAnswerListBytes, let list = List(raw),
              let top = list.object(list.top, Kind.dictionary), top.count <= limits.mediaAnswerListEntries,
              // Every name, then every value.
              2 * top.count * list.referenceWidth <= list.places - top.start else { return nil }
        var found: [String: [UInt8]] = [:]
        for entry in 0..<top.count {
            guard let nameAt = list.number(top.start + entry * list.referenceWidth, list.referenceWidth),
                  let valueAt = list.number(top.start + (top.count + entry) * list.referenceWidth, list.referenceWidth)
            else { return nil }
            guard let name = list.bytes(nameAt, Kind.ascii),
                  let wanted = names.first(where: { $0.utf8.elementsEqual(name) }) else { continue }
            guard let value = list.bytes(valueAt, Kind.data) else { return nil }
            found[wanted] = Array(value)
        }
        return found.count == names.count ? found : nil
    }

    /// The list's end, checked, and its objects by number. Nothing is read
    /// as an object from the table of places on.
    private struct List {
        private let raw: UnsafeRawBufferPointer
        private let placeWidth: Int
        private let objects: Int
        let referenceWidth: Int
        let top: Int
        /// Where the table of places begins, and the objects end.
        let places: Int

        init?(_ raw: UnsafeRawBufferPointer) {
            let end = raw.count - FlatPropertyList.endBytes
            guard end >= FlatPropertyList.front.count,
                  raw.prefix(FlatPropertyList.front.count).elementsEqual(FlatPropertyList.front) else { return nil }
            self.raw = raw
            placeWidth = Int(raw[end + 6])
            referenceWidth = Int(raw[end + 7])
            guard (1...8).contains(placeWidth), (1...8).contains(referenceWidth),
                  let objects = Self.number(raw, end + 8, 8), let top = Self.number(raw, end + 16, 8),
                  let places = Self.number(raw, end + 24, 8), places >= FlatPropertyList.front.count, places <= end,
                  objects <= (end - places) / placeWidth else { return nil }
            self.objects = objects
            self.top = top
            self.places = places
        }

        /// The number of `width` bytes at `at`, or nil when it is larger than
        /// any place in a list.
        private static func number(_ raw: UnsafeRawBufferPointer, _ at: Int, _ width: Int) -> Int? {
            var value: UInt64 = 0
            for offset in 0..<width { value = value << 8 | UInt64(raw[at + offset]) }
            return Int(exactly: value)
        }

        /// The same among the objects.
        func number(_ at: Int, _ width: Int) -> Int? {
            guard at <= places - width else { return nil }
            return Self.number(raw, at, width)
        }

        /// Object `index` when it is of this kind: its count, and where what
        /// it counts begins.
        func object(_ index: Int, _ kind: UInt8) -> (start: Int, count: Int)? {
            guard index < objects, let at = Self.number(raw, places + index * placeWidth, placeWidth),
                  at < places, raw[at] >> 4 == kind else { return nil }
            let count = Int(raw[at] & 0xf)
            guard count == 0xf else { return (at + 1, count) }
            // 1, 2, 4 or 8 bytes, as the low half of the number's own byte
            // says.
            guard at + 1 < places, raw[at + 1] >> 4 == Kind.number, raw[at + 1] & 0xf <= 3 else { return nil }
            let width = 1 << Int(raw[at + 1] & 0xf)
            return number(at + 2, width).map { (at + 2 + width, $0) }
        }

        /// The bytes of object `index` when it is of this kind.
        func bytes(_ index: Int, _ kind: UInt8) -> UnsafeRawBufferPointer? {
            guard let object = object(index, kind), object.count <= places - object.start else { return nil }
            return UnsafeRawBufferPointer(rebasing: raw[object.start..<object.start + object.count])
        }
    }
}
