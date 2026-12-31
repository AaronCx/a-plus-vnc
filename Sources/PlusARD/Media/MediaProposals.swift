/// What a media offer proposes for its two streams (docs/protocol/ard.md
/// 20.6). `own()` makes the package's; others can be handed in from outside,
/// and are opaque bytes here.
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
    /// The call identifiers of the package's own. Nil for those from outside,
    /// which cannot be made anew.
    private(set) var calls: Calls?

    struct Calls: Sendable, Equatable {
        var sound: String
        var picture: String
    }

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

    init(sound: [UInt8], picture: [UInt8], names: Names, calls: Calls) {
        self.init(sound: sound, picture: picture, names: names)
        self.calls = calls
    }
}

extension MediaProposals: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    package var description: String {
        "proposals of \(sound.count) and \(picture.count) bytes, \(names == nil ? "without" : "with") identifiers"
    }
    package var debugDescription: String { description }
    package var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
