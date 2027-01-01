import Foundation
import RemoteCore
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// High Performance against a real Mac, by hand, by its owner or with the
/// owner's leave (README, "Trying it against a real Mac").
///
/// Skipped, and reported as skipped, unless the Mac and the login file are
/// both named (`MediaLiveSettings`). It signs in once, shows Standard mode,
/// offers video with the client's own proposals or with those of a file,
/// watches it, asks for the displays it was told to ask for, and closes. It
/// sends no key, no pointer event, no clipboard text and no display choice
/// of its own, and prints what `MediaProbe` says in lines that begin
/// `live-media:`.
///
/// The rest of this file runs everywhere: the reader of the settings, and the
/// same probe against a Mac that the tests play.
@MainActor
final class MediaLiveTests: XCTestCase {
    func testARealMacShowsVideo() throws {
        guard let settings = try MediaLiveSettings.read(ProcessInfo.processInfo.environment) else {
            throw XCTSkip("\(MediaLiveSettings.mac) and \(MediaLiveSettings.login) are not both set: no Mac to try.")
        }
        let probe = MediaProbe(settings) { line in
            print("live-media: \(line)")
            // Seen while it runs, also through a pipe.
            fflush(stdout)
        }
        probe.run()
        XCTAssertTrue(probe.isConnected, "not connected")
        XCTAssertGreaterThan(probe.pictures, 0,
                             "no video: \(probe.modes.last?.videoFailure?.rawValue ?? "no reason was told")")
        XCTAssertNil(probe.modes.last?.videoFailure, "video did not last")
    }

    // MARK: The same probe, here

    func testTheProbeTellsAWholeSessionWithoutAnAddressOrASecret() throws {
        let play = MediaPlay(MediaPlay.own)
        play.fake.change { $0.plays = SoundMaker.loop }
        let fake = FakeMac(password: "pass-w8")
        fake.points = (64, 64)
        fake.media = play
        let mac = try XCTUnwrap(LoopbackMac(mac: fake))
        defer {
            play.stop()
            mac.stop()
        }
        let decoder = ScriptedDecoder()
        decoder.answer { ScriptedDecoder.pixels($0) }
        let tools = MediaTools(loopbackCounts: true, wantedPorts: PerChannel { _ in 0 }, macPorts: { play.ports },
                               probe: { $0(.yes) }, makeDecoder: decoder.maker, opened: { play.opened($0) })
        let settings = MediaLiveSettings(host: "127.0.0.1", port: mac.port,
                                         credential: .usernamePassword(username: "user-q7", password: "pass-w8"),
                                         displays: [RemotePixelSize(width: 128, height: 192),
                                                    RemotePixelSize(width: 128, height: 128)], seconds: 5)
        var lines: [String] = []
        let probe = MediaProbe(settings, tools: tools, options: .patient, limits: .patient) { lines.append($0) }
        probe.run()
        let text = lines.joined(separator: "\n")
        XCTAssertTrue(probe.isConnected && probe.hasEnded, text)
        XCTAssertGreaterThan(probe.pictures, 0, text)
        for part in ["mode High Performance, notice: none", "note media.offer: ", "asking for a display of 128x128",
                     "; whole ", "picture socket in ", "video "] {
            XCTAssertTrue(text.contains(part), "\(part) is missing in\n\(text)")
        }
        XCTAssertGreaterThanOrEqual(lines.filter { $0.contains("; rectangles ") }.count, 3, text)
        // The tone of 0.3. Where its decoder begins, and behind a gap, as a slow
        // machine has them in every second, it makes up to 0.55 of it.
        let loudest = lines.filter { !$0.contains("sound decoded 0,") }.compactMap { line in
            line.firstMatch(of: /the loudest sample ([0-9.]+)/).flatMap { Double($0.1) }
        }
        XCTAssertTrue((0.3...0.6).contains(loudest.max() ?? 0), text)
        let offer = try XCTUnwrap(fake.seen.first { $0.first == 28 })
        let proposed = try XCTUnwrap(play.proposals.first)
        for secret in ["127.0.0.1", "user-q7", "pass-w8", "\(proposed.picture.source)", "\(proposed.sound.source)",
                       proposed.picture.call, proposed.sound.call,
                       offer[36..<40].map { String(format: "%02x", $0) }.joined()] {
            XCTAssertFalse(text.contains(secret), "\(secret) in\n\(text)")
        }
    }

    // MARK: What it is told

    /// A file for one test, which nobody else may read unless `mode` says so.
    private func file(_ text: String, mode: Int = 0o600) throws -> String {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plusard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "file")
        FileManager.default.createFile(atPath: file.path, contents: Data(text.utf8),
                                       attributes: [.posixPermissions: mode])
        return file.path
    }

    private static let written = #"{"sound": "AQID", "picture": "BAUGBw==", "soundName": 17, "pictureName": 4294967295}"#

    private func read(_ changes: [String: String?]) throws -> MediaLiveSettings? {
        var all: [String: String?] = [MediaLiveSettings.mac: "192.0.2.7:5900",
                                      MediaLiveSettings.login: try file("ann\nxyz\n"),
                                      MediaLiveSettings.proposals: try file(Self.written)]
        all.merge(changes) { $1 }
        return try MediaLiveSettings.read(all.compactMapValues { $0 })
    }

    func testTheSettingsAreReadAndWithoutTheMacOrTheLoginThereAreNone() throws {
        let settings = try XCTUnwrap(try read([MediaLiveSettings.displays: "2000x1408,1408x2000",
                                               MediaLiveSettings.seconds: "90"]))
        XCTAssertEqual(settings.host, "192.0.2.7")
        XCTAssertEqual(settings.port, 5_900)
        XCTAssertEqual(settings.proposals, MediaProposals(sound: [1, 2, 3], picture: [4, 5, 6, 7],
                                                          names: .init(sound: 17, picture: .max)))
        XCTAssertEqual(settings.displays, [RemotePixelSize(width: 2_000, height: 1_408),
                                           RemotePixelSize(width: 1_408, height: 2_000)])
        XCTAssertEqual(settings.seconds, 90)
        XCTAssertEqual(try read([MediaLiveSettings.mac: "[2001:db8::7]:5901"])?.host, "2001:db8::7")
        let nameless = try file(#"{"sound": "AQID", "picture": "BA=="}"#)
        let others = try XCTUnwrap(try read([MediaLiveSettings.proposals: nameless])?.proposals)
        XCTAssertNil(others.names)
        // Without the file the client proposes its own.
        for nothing in [nil, ""] as [String?] {
            XCTAssertNil(try XCTUnwrap(try read([MediaLiveSettings.proposals: nothing])).proposals)
            for name in [MediaLiveSettings.mac, MediaLiveSettings.login] { XCTAssertNil(try read([name: nothing])) }
        }
    }

    func testWhatCannotBeMeantIsRefusedBeforeAnythingIsConnected() throws {
        let here = URL(filePath: #filePath).deletingLastPathComponent()
        let inside = here.appending(path: "never-commit-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: inside.path, contents: Data(Self.written.utf8),
                                       attributes: [.posixPermissions: 0o600])
        defer { try? FileManager.default.removeItem(at: inside) }
        let refused: [(String, String?)] = [
            (MediaLiveSettings.mac, "a-mac.example.invalid:5900"), (MediaLiveSettings.mac, "127.0.0.1:5900"),
            (MediaLiveSettings.mac, "[::1]:5900"), (MediaLiveSettings.mac, "0.0.0.0:5900"),
            (MediaLiveSettings.mac, "192.0.2.7"), (MediaLiveSettings.mac, "192.0.2.7:70000"),
            (MediaLiveSettings.login, try file("ann\nxyz\n", mode: 0o644)), (MediaLiveSettings.login, try file("ann")),
            (MediaLiveSettings.login, "/nowhere"),
            (MediaLiveSettings.proposals, inside.path), (MediaLiveSettings.proposals, try file("{}")),
            (MediaLiveSettings.proposals, try file(#"{"sound": "", "picture": "BA=="}"#)),
            (MediaLiveSettings.proposals, try file(#"{"sound": "AQID", "picture": "BA==", "soundName": 1}"#)),
            (MediaLiveSettings.proposals, try file(Self.written, mode: 0o640)),
            (MediaLiveSettings.displays, "2000"), (MediaLiveSettings.displays, "2001x1408"),
            (MediaLiveSettings.displays, "9000x9000"), (MediaLiveSettings.displays, "2000x1408,"),
            (MediaLiveSettings.seconds, "0"), (MediaLiveSettings.seconds, "soon"),
        ]
        for (name, value) in refused {
            XCTAssertThrowsError(try read([name: value]), "\(name) \(value ?? "")") { error in
                XCTAssertTrue(error is MediaLiveSettings.Refusal, "\(error)")
                XCTAssertFalse("\(error)".contains("AQID"), "a proposal is shown")
            }
        }
    }
}
