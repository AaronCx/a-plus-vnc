import CoreMedia
import Foundation
import Synchronization
import XCTest
@testable import PlusARD

/// Whether the machine that runs the tests has what 4:4:4 video needs: an
/// encoder that makes it and a hardware decoder that reads it.
///
/// A Mac has both, and so had a virtual one of GitHub's. A machine without
/// them has nothing instead: the system's software encoder makes no 4:4:4 at
/// all (docs/protocol/ard.md 33.4). There the tests of `StripDecoderTests`,
/// which script the decoder, and those that decode the strips carried in
/// `CarriedStrips` in software still run. The rest cannot, and must not look
/// as if it had:
///
/// - on a machine without the hardware such a test **fails** and says why;
/// - when `PLUSARD_VIDEO_HARDWARE=none` says that this is known, it is
///   skipped, with a warning line that GitHub shows on the run's page. A skip
///   is not a pass: somebody has to run these tests on a Mac;
/// - when the variable says none and the hardware is there after all,
///   `VideoMachineTests` fails, so that the exception does not outlive its
///   reason;
/// - in the iOS simulator it is skipped in the same way without the
///   variable, because the simulator is no measure of a phone's decoder.
enum VideoMachine {
    static let isDeclaredWithout = ProcessInfo.processInfo.environment["PLUSARD_VIDEO_HARDWARE"] == "none"

    static let isSimulator: Bool = {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }()

    /// What is missing, or nil. Found out once, with one strip.
    static let missing: String? = {
        let strips: EncodedStrips
        do {
            strips = try StripEncoder.encode(width: 128, height: 32, count: 1, draw: Pixels.pattern)
        } catch {
            return "no 4:4:4 video can be made here: \(error)"
        }
        do {
            _ = try SystemDecoding.decode(strips, hardware: true)
        } catch {
            return "no hardware here decodes 4:4:4 video: \(error)"
        }
        return nil
    }()

    /// The first line of a test that decodes carried strips, in hardware or
    /// not. A Mac without a decoder for them fails it, declared or not:
    /// nothing we know explains such a Mac. A simulator may have none.
    static func needAnyDecoder(_ test: String = #function) throws {
        guard isSimulator else { return }
        do {
            _ = try SystemDecoding.decode(CarriedStrips.small, hardware: false)
        } catch {
            try skip("\(test) did not run: this simulator does not decode 4:4:4 video: \(error).")
        }
    }

    /// The first line of every test that needs both.
    static func needHardware(_ test: String = #function) throws {
        guard let missing else { return }
        let text = "\(test) did not run: \(missing). What it checks is unchecked."
        guard isDeclaredWithout || isSimulator else {
            XCTFail(text + " If this machine cannot have the hardware, say so with PLUSARD_VIDEO_HARDWARE=none, "
                + "and run the test on a Mac.")
            throw XCTSkip(text)
        }
        try skip(text)
    }

    /// Skips, and does not do it silently.
    private static func skip(_ text: String) throws -> Never {
        // GitHub reads this form from the output and shows it on the page.
        print("::warning title=Video hardware missing::\(text)")
        throw XCTSkip(text)
    }
}

final class VideoMachineTests: XCTestCase {
    /// Prints what this machine is, in every run, so that a log answers the
    /// question by itself.
    func testTheMachineIsWhatItIsSaidToBe() {
        let hardware = VideoMachine.missing ?? "4:4:4 encoder and hardware decoder are here"
        let software: String
        do {
            _ = try SystemDecoding.decode(CarriedStrips.small, hardware: false)
            software = "the software decoder reads 4:4:4"
        } catch {
            software = "the software decoder does not read 4:4:4: \(error)"
        }
        print("video-machine: \(hardware); \(software)")
        if VideoMachine.isDeclaredWithout {
            XCTAssertNotNil(VideoMachine.missing, "PLUSARD_VIDEO_HARDWARE=none, but the hardware is here: take it out")
        }
    }
}
