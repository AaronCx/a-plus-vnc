import CoreGraphics
import Foundation
import RemoteCore
import Synchronization
@testable import PlusARD
@testable import PlusRFB

/// What a run against a real Mac is told by its environment
/// (`MediaLiveTests`).
struct MediaLiveSettings {
    /// The Mac's own address and its screen sharing port. Video needs a direct
    /// path, so this is the one live test that leaves this machine: it takes
    /// an address in numbers, never a name, and none of this machine's own.
    static let mac = "PLUSARD_LIVE_MEDIA_MAC"
    /// The login file of the other live tests: two lines, name and password.
    static let login = "PLUSRFB_LIVE_MAC_LOGIN"
    /// Optional: what to propose in place of the client's own proposals, for
    /// trying others. A file of JSON, `{"sound": "<base64>", "picture":
    /// "<base64>", "soundName": <number>, "pictureName": <number>}`. The two
    /// names are the identifiers inside the proposals, and can be left out.
    static let proposals = "PLUSARD_LIVE_PROPOSALS"
    /// Optional: sizes of displays to ask for in pixels, such as
    /// `2000x1408,1600x1152`. The first leads the session, and the others
    /// follow while it runs, at equal distances.
    static let displays = "PLUSARD_LIVE_DISPLAY"
    /// Optional: how long to watch, 20 seconds if nothing is said.
    static let seconds = "PLUSARD_LIVE_SECONDS"

    var host: String
    var port: Int
    var credential: RemoteCredential
    /// Nil for the client's own.
    var proposals: MediaProposals?
    var displays: [RemotePixelSize] = []
    var seconds = 20

    struct Refusal: Error, CustomStringConvertible, Equatable { let description: String }

    /// Nil when one of the two it needs is not set.
    static func read(_ environment: [String: String]) throws -> MediaLiveSettings? {
        func value(_ name: String) -> String? { environment[name].flatMap { $0.isEmpty ? nil : $0 } }
        guard let mac = value(mac), let login = value(login) else { return nil }
        guard let (host, port) = address(mac) else {
            throw Refusal(description: "\(Self.mac) has to be another computer's address in numbers and a port, such "
                + "as <address>:5900 or [<address>]:5900. Nothing was connected to.")
        }
        var settings = MediaLiveSettings(host: host, port: port,
                                         credential: try credential(in: OwnerFile.read(login, named: Self.login)))
        if let file = value(proposals) {
            settings.proposals = try proposals(in: OwnerFile.read(file, named: proposals))
        }
        if let list = value(displays) {
            settings.displays = try list.split(separator: ",", omittingEmptySubsequences: false).map { text in
                let sides = text.split(separator: "x", omittingEmptySubsequences: false).map { Int($0) }
                let size = sides.count == 2 ? RemotePixelSize(width: sides[0] ?? 0, height: sides[1] ?? 0) : nil
                guard let size, DisplayRequest(modes: [DisplayRequest.Mode(pixels: size)])
                    .message(limits: .standard) != nil else {
                    throw Refusal(description: "\(Self.displays) has to be a list of sizes such as 2000x1408, both "
                        + "sides even and no more than 3840 by 2160 pixels in all.")
                }
                return size
            }
        }
        if let text = value(seconds) {
            guard let number = Int(text), (5...3_600).contains(number) else {
                throw Refusal(description: "\(Self.seconds) has to be a number from 5 to 3600.")
            }
            settings.seconds = number
        }
        return settings
    }

    /// An address in numbers and a port. This machine's own loopback is no
    /// Mac to try: its ports 5900 and 5901 cannot be both ends.
    private static func address(_ text: String) -> (String, Int)? {
        guard let colon = text.lastIndex(of: ":"), let port = Int(text[text.index(after: colon)...]),
              (1...65_535).contains(port) else { return nil }
        var host = String(text[..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        var (four, six) = (in_addr(), in6_addr())
        if inet_pton(AF_INET, host, &four) == 1 {
            let number = UInt32(bigEndian: four.s_addr)
            return number >> 24 == 127 || number == 0 ? nil : (host, port)
        }
        guard inet_pton(AF_INET6, String(host.prefix { $0 != "%" }), &six) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: &six) { Array($0) }
        return bytes.dropLast().allSatisfy { $0 == 0 } ? nil : (host, port)
    }

    private static func credential(in data: Data) throws -> RemoteCredential {
        var lines = String(decoding: data, as: UTF8.self)
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        if lines.last == "" { lines.removeLast() }
        guard lines.count == 2, !lines[0].isEmpty else {
            throw Refusal(description: "The login file has to hold two lines: the account's name, then its password.")
        }
        return .usernamePassword(username: lines[0], password: lines[1])
    }

    private struct Written: Decodable {
        var sound: Data
        var picture: Data
        var soundName: UInt32?
        var pictureName: UInt32?
    }

    private static func proposals(in data: Data) throws -> MediaProposals {
        // The decoder's own error would show what is in the file.
        guard let written = try? JSONDecoder().decode(Written.self, from: data) else {
            throw Refusal(description: "The file of proposals has to hold \"sound\" and \"picture\" in base64, and "
                + "\"soundName\" and \"pictureName\" as numbers, if they are known.")
        }
        guard (written.soundName == nil) == (written.pictureName == nil) else {
            throw Refusal(description: "The file of proposals has to hold both names or none.")
        }
        let names = written.soundName.flatMap { sound in
            written.pictureName.map { MediaProposals.Names(sound: sound, picture: $0) }
        }
        let proposals = MediaProposals(sound: [UInt8](written.sound), picture: [UInt8](written.picture), names: names)
        guard MediaOffer(soundProposal: proposals.sound, pictureProposal: proposals.picture, limits: .standard) != nil
        else { throw Refusal(description: "One of the proposals is empty, or too long for an offer.") }
        return proposals
    }
}

/// A file that nobody but the user who runs the test may read, outside this
/// package: what a test is handed must not end up in the repository.
enum OwnerFile {
    static func read(_ path: String, named variable: String) throws -> Data {
        func refuse(_ text: String) -> MediaLiveSettings.Refusal {
            MediaLiveSettings.Refusal(description: "\(variable) \(text)")
        }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw refuse("has to name a regular file, not a link or a folder.")
        }
        guard info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw refuse("names a file that others may read or write, or that belongs to another user; make it 600.")
        }
        // Tests/PlusARDTests/Support/<this file>
        var package = URL(filePath: #filePath).resolvingSymlinksInPath()
        for _ in 0..<4 { package.deleteLastPathComponent() }
        let file = URL(filePath: path).resolvingSymlinksInPath()
        guard !file.pathComponents.starts(with: package.pathComponents) else {
            throw refuse("names a file inside this repository, which is public; keep it somewhere else.")
        }
        guard info.st_size <= 65_536, let data = FileManager.default.contents(atPath: path) else {
            throw refuse("names a file that is too long or cannot be read.")
        }
        return data
    }
}

/// Runs a session with video against a Mac, and says in lines what happens:
/// states, modes, sizes and, every second, what has been counted. Never an
/// address, a name, a key, an identifier or a byte of a proposal.
///
/// It takes the Mac's sound too, and reads it at the pace of a loudspeaker, in
/// memory: nothing is played, and of what it hears it says how loud the
/// loudest sample was and nothing else.
@MainActor
final class MediaProbe: RemoteDesktopBackendDelegate {
    private final class Screen: RemoteFrameSink {
        struct Seen {
            var video = 0
            var updates = 0
            var size = RemotePixelSize(width: 0, height: 0)
            /// From the first byte of a picture to the call that brings it.
            var longest = 0.0
        }
        let state = Mutex(Seen())
        var canShowVideo: Bool { true }

        func attach(source: AnyObject) {}
        func framebufferDidChange(_ surface: any RemoteFrameSurface, source: AnyObject) {}
        func framebufferDidUpdate(_ surface: any RemoteFrameSurface, x: Int, y: Int, width: Int, height: Int,
                                  source: AnyObject) {}
        func framebufferUpdateDidEnd(source: AnyObject) { state.withLock { $0.updates += 1 } }
        func detach(source: AnyObject) {}
        func videoPictureDidArrive(_ picture: RemoteVideoPicture, source: AnyObject) {
            let now = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
            state.withLock { state in
                state.video += 1
                state.size = RemotePixelSize(width: picture.pixelWidth, height: picture.pixelHeight)
                state.longest = max(state.longest, now - picture.arrivalTime)
            }
        }
    }

    private final class Notes: RemoteStatsSink {
        let waiting = Mutex<[RemoteDiagnostic]>([])
        func backendDidFinishUpdate(_ stats: RemoteUpdateStats) {}
        func backendDidNote(_ diagnostic: RemoteDiagnostic) { waiting.withLock { $0.append(diagnostic) } }
        func take() -> [RemoteDiagnostic] {
            waiting.withLock { waiting in
                defer { waiting = [] }
                return waiting
            }
        }
    }

    private final class Receivers: Sendable { let last = Mutex<MediaReceiver?>(nil) }

    private let settings: MediaLiveSettings
    private let screen = Screen()
    private let notes = Notes()
    private let receivers = Receivers()
    private let sound = RemoteSoundBuffer()
    /// When the sound was read last, and the loudest sample since the last
    /// line.
    private var heardUntil: Date?
    private var loudest: Float = 0
    private let backend: PlusARDBackend
    private let say: (String) -> Void
    private var began = Date()
    private(set) var hasEnded = false
    private(set) var isConnected = false
    private(set) var modes: [RemoteSessionMode] = []
    var pictures: Int { screen.state.withLock { $0.video } }

    /// `tools`, `options` and `limits` are for a run against a Mac that is
    /// played by the tests.
    init(_ settings: MediaLiveSettings, tools: MediaTools = MediaTools(), options: RFBOptions = .standard,
         limits: ARDLimits = .standard, say: @escaping (String) -> Void) {
        self.settings = settings
        self.say = say
        var configuration = PlusARDConfiguration(host: settings.host, port: settings.port, mode: .standard,
                                                 highPerformance: true)
        configuration.mediaProposals = settings.proposals
        configuration.displaySize = settings.displays.first
        var tools = tools
        let (receivers, opened) = (self.receivers, tools.opened)
        tools.opened = { receiver in
            receivers.last.withLock { $0 = receiver }
            opened(receiver)
        }
        let (host, port) = (settings.host, settings.port)
        backend = PlusARDBackend(configuration: configuration, options: options, limits: limits, mediaTools: tools) {
            NetworkByteStream(host: host, port: port)!
        }
        backend.delegate = self
        backend.frameSink = screen
        backend.statsSink = notes
        backend.sound = sound
    }

    /// Runs for the time that is set, counted from the first picture of any
    /// kind, and at most half a minute until then.
    func run() {
        began = Date()
        backend.connect()
        var shownSince: Date?
        var nextLine = began.addingTimeInterval(1)
        var waiting = settings.displays.dropFirst()
        let distance = Double(settings.seconds) / Double(settings.displays.count + (settings.displays.isEmpty ? 1 : 0))
        while !hasEnded {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            let now = Date()
            listen(until: now)
            tellNotes()
            if shownSince == nil, screen.state.withLock({ $0.updates + $0.video }) > 0 { shownSince = now }
            if now >= nextLine {
                tellCounts()
                nextLine = nextLine.addingTimeInterval(1)
            }
            guard let shownSince else {
                if now.timeIntervalSince(began) > 30 { break }
                continue
            }
            let watched = now.timeIntervalSince(shownSince)
            if let size = waiting.first, isConnected,
               watched > distance * Double(settings.displays.count - waiting.count) {
                waiting.removeFirst()
                tell("asking for a display of \(size.width)x\(size.height)")
                backend.askForDisplay(size)
            }
            if watched > Double(settings.seconds) { break }
        }
        tellCounts()
        backend.disconnect()
        let closing = Date().addingTimeInterval(10)
        while !hasEnded, Date() < closing { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        tellNotes()
    }

    /// Reads as many frames as a loudspeaker would have played meanwhile. After
    /// a long wait it leaves out what it would have to catch up with.
    private func listen(until now: Date) {
        let since = max(heardUntil ?? now, now.addingTimeInterval(-0.1))
        let frames = Int(now.timeIntervalSince(since) * RemoteSoundBuffer.sampleRate)
        heardUntil = since.addingTimeInterval(Double(frames) / RemoteSoundBuffer.sampleRate)
        var heard = Heard()
        if heard.read(sound, frames) { loudest = max(loudest, Heard.loudest(heard.left[...]), Heard.loudest(heard.right[...])) }
    }

    private func tell(_ text: String) {
        say(String(format: "%6.2f s  ", Date().timeIntervalSince(began)) + text)
    }

    /// Those about media and displays with their words, and of the others
    /// the code alone: a name can be in them.
    private func tellNotes() {
        for note in notes.take() {
            let isOurs = ["media.", "display.", "hostscale.", "layout"].contains { note.code.hasPrefix($0) }
            tell("note \(note.code)" + (isOurs ? ": \(note.detail)" : ""))
        }
    }

    private func tellCounts() {
        let seen = screen.state.withLock { $0 }
        var line = "video \(seen.video)"
        if seen.video > 0 {
            line += " at \(seen.size.width)x\(seen.size.height), the slowest \(Int(seen.longest * 1_000)) ms"
        }
        line += "; rectangles \(seen.updates)"
        if let receiver = receivers.last.withLock({ $0 }) {
            let counts = receiver.counts
            line += "; whole \(counts.pictures), packets \(counts.packets), \(counts.bytes) bytes, refused "
                + "\(counts.refused), twice or late \(counts.repeated), lost \(counts.lost), "
                + "sound \(counts.soundPackets), reports \(counts.reports), "
                + "key pictures asked \(counts.keyPicturesAsked)"
                + counts.requests.map { " \($0.key.rawValue) \($0.value)" }.sorted().joined()
                + " came \(counts.keyPicturesCame)"
            let of = counts.sound
            line += "; sound decoded \(of.decoded), filled \(of.filled), refused \(of.refused), left out \(of.leftOut), "
                + "waiting \(sound.waiting) of \(sound.target) frames, ran dry \(sound.dryCount), "
                + "the loudest sample \(String(format: "%.3f", loudest))"
            loudest = 0
            for channel in MediaChannel.allCases {
                let flow = receiver.flowCounts(channel)
                line += "; \(channel) socket in \(flow.packets) out \(flow.sent), foreign \(flow.foreign), "
                    + "errors \(flow.passingErrors + flow.unsent)"
            }
        }
        tell(line)
    }

    // MARK: RemoteDesktopBackendDelegate

    func backend(_ backend: any RemoteDesktopBackend, didChangeState state: RemoteConnectionState) {
        switch state {
        case .connecting: tell("connecting")
        case .connected:
            isConnected = true
            tell("connected")
        case .disconnecting: tell("disconnecting")
        case .disconnected(let error):
            hasEnded = true
            tell("disconnected" + (error == nil ? "" : ", with an error of the "
                + (error?.category == .authentication ? "login" : "connection")))
        }
    }

    func backend(_ backend: any RemoteDesktopBackend, didRequest request: RemoteCredentialRequest,
                 completion: @escaping @MainActor (RemoteCredential?) -> Void) {
        completion(settings.credential)
    }

    func backend(_ backend: any RemoteDesktopBackend, didChangeFramebufferSize size: CGSize) {
        tell("framebuffer \(Int(size.width))x\(Int(size.height))")
    }

    func backend(_ backend: any RemoteDesktopBackend, didChangeMode mode: RemoteSessionMode) {
        modes.append(mode)
        tell("mode \(mode.name), notice: \(mode.notice ?? "none"), reason: \(mode.videoFailure?.rawValue ?? "none")")
    }

    func backend(_ backend: any RemoteDesktopBackend, didUpdateDisplays displays: [RemoteDisplay], current: UInt32?) {
        let sizes = displays.map { "\($0.pixelSize.width)x\($0.pixelSize.height)" }.joined(separator: ", ")
        tell("displays \(displays.count): \(sizes), one shown: \(current != nil)")
    }

    func backend(_ backend: any RemoteDesktopBackend, didUpdateCursorShape shape: CGImage?, hotspot: CGPoint) {}
    func backend(_ backend: any RemoteDesktopBackend, didMovePointerTo position: CGPoint) {}
}
