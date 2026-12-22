import Foundation

/// The Mac's answer to a media offer (docs/protocol/ard.md 20.7). It brings
/// no keys: those of the offer hold.
struct MediaAnswer: Equatable {
    /// What the Mac says about one stream, both parts opaque.
    struct Stream: Equatable {
        /// The packed part.
        let mediaBlob: [UInt8]
        /// What the Mac says about itself. Nil when it sent the packed part
        /// alone, as it does when the offer said nothing about our device.
        let endpointInfo: [UInt8]?
    }

    /// The word where the offer has its option bits; 1 was seen.
    let options: UInt32
    /// Nil when the answer has no block for the stream.
    let sound: Stream?
    let picture: Stream?
}

/// What a Mac says with encoding 1010, in the data of a rectangle: the ports
/// it will use, before any offer (20.1), and what it says to an offer (20.7).
enum MediaAnnouncement: Equatable {
    /// UDP ports of the Mac; nil for one below row 55's bound.
    case ports(sound: UInt16?, picture: UInt16?)
    case answer(MediaAnswer)
    /// The Mac will not. Known by its first two numbers alone (20.7).
    case refusal
    /// Another version, or lengths that do not add up: nothing is taken
    /// from it (rows 51 to 53).
    case unreadable(version: UInt32?)

    /// Reads the rectangle's data from its length field on, as the framer
    /// put it together.
    static func read(_ raw: UnsafeRawBufferPointer, limits: ARDLimits) -> MediaAnnouncement {
        typealias Place = ARDNumbers.MediaExchange
        guard raw.count >= Place.versionAt + 4 else { return .unreadable(version: nil) }
        let version = LayoutReader.u32(raw, Place.versionAt)
        guard LayoutReader.u16(raw, 0) == raw.count - 2 else { return .unreadable(version: version) }
        switch version {
        case Place.portsVersion where raw.count >= Place.picturePortAt + 2:
            func port(_ at: Int) -> UInt16? {
                let port = LayoutReader.u16(raw, at)
                return port >= limits.mediaPortMinimum ? UInt16(port) : nil
            }
            return .ports(sound: port(Place.soundPortAt), picture: port(Place.picturePortAt))
        case Place.answerVersion:
            return answer(raw, limits).map { .answer($0) } ?? .unreadable(version: version)
        case Place.refusalVersion:
            return .refusal
        default:
            return .unreadable(version: version)
        }
    }

    private static func answer(_ raw: UnsafeRawBufferPointer, _ limits: ARDLimits) -> MediaAnswer? {
        typealias Place = ARDNumbers.MediaExchange
        guard raw.count >= Place.blocksAt else { return nil }
        // Sound, picture and, never asked for, a second picture: each at most
        // 65,535, and together exactly what is there (row 52).
        let lengths = (0..<3).map { LayoutReader.u16(raw, Place.blockLengthsAt + 2 * $0) }
        guard lengths.reduce(Place.blocksAt, +) == raw.count else { return nil }
        /// Nil when the block cannot be read; `.some(nil)` for no block.
        func stream(at start: Int, _ length: Int) -> MediaAnswer.Stream?? {
            guard length > 0 else { return .some(nil) }
            let block = UnsafeRawBufferPointer(rebasing: raw[start..<start + length])
            // Two forms, told apart by how they begin.
            guard block.starts(with: Place.listWord) else {
                guard length <= limits.mediaAnswerListBytes, StandardDecoder.beginsAStream(block) else { return nil }
                return MediaAnswer.Stream(mediaBlob: Array(block), endpointInfo: nil)
            }
            let names = [Place.mediaBlobName, Place.endpointInfoName]
            guard let items = FlatPropertyList.data(named: names, in: block, limits: limits),
                  let blob = items[Place.mediaBlobName], let info = items[Place.endpointInfoName] else { return nil }
            return MediaAnswer.Stream(mediaBlob: blob, endpointInfo: info)
        }
        guard let sound = stream(at: Place.blocksAt, lengths[0]),
              let picture = stream(at: Place.blocksAt + lengths[0], lengths[1]) else { return nil }
        return MediaAnswer(options: LayoutReader.u32(raw, Place.optionsAt), sound: sound, picture: picture)
    }
}

// The Mac's lists can hold names and addresses: sizes are all that is ever
// printed, and `dump` finds no parts to list.
extension MediaAnswer.Stream: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String {
        "\(mediaBlob.count)" + (endpointInfo.map { " and \($0.count)" } ?? "") + " bytes"
    }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

extension MediaAnswer: CustomStringConvertible, CustomDebugStringConvertible {
    var description: String {
        let sound = sound.map { "sound \($0)" } ?? "no sound"
        let picture = picture.map { "picture \($0)" } ?? "no picture"
        return "answer, options \(options), \(sound), \(picture)"
    }
    var debugDescription: String { description }
}

extension MediaAnnouncement: CustomStringConvertible, CustomDebugStringConvertible {
    var description: String {
        switch self {
        case .ports(let sound, let picture):
            return "ports \(sound.map { "\($0)" } ?? "none") and \(picture.map { "\($0)" } ?? "none")"
        case .answer(let answer):
            return "\(answer)"
        case .refusal:
            return "refused"
        case .unreadable(let version):
            return "unreadable, " + (version.map { "version \($0 >> 16).\($0 & 0xffff)" } ?? "no version")
        }
    }
    var debugDescription: String { description }
}
