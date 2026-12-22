/// What a media offer proposes for its two streams (docs/protocol/ard.md
/// 20.6): opaque bytes, handed in from outside, because what is packed in them
/// is not known. This package has none of its own yet.
///
/// Printing them, or taking them apart with `dump`, shows sizes and nothing
/// else.
package struct MediaProposals: Sendable, Equatable {
    package var sound: [UInt8]
    package var picture: [UInt8]
    /// The source identifiers of ours that the two name, sound and picture:
    /// the Mac listens to those alone (21.2). Nil when they are not known:
    /// then they are learned from the Mac's first reports.
    package var names: Names?

    package struct Names: Sendable, Equatable {
        package var sound: UInt32
        package var picture: UInt32

        package init(sound: UInt32, picture: UInt32) {
            self.sound = sound
            self.picture = picture
        }
    }

    package init(sound: [UInt8], picture: [UInt8], names: Names?) {
        self.sound = sound
        self.picture = picture
        self.names = names
    }
}

extension MediaProposals: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    package var description: String {
        "proposals of \(sound.count) and \(picture.count) bytes, \(names == nil ? "without" : "with") identifiers"
    }
    package var debugDescription: String { description }
    package var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
