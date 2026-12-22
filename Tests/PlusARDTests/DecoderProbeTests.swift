import CoreMedia
import CoreVideo
import Synchronization
import VideoToolbox
import XCTest
@testable import PlusARD

/// "Can this device do it?" (docs/protocol/ard.md 25.2).
final class DecoderProbeTests: XCTestCase {
    /// Longer than a test may take: a busy machine is no decoder that never
    /// answers.
    private static let patient: UInt64 = 600_000_000_000

    /// What happens on the decoder's queue is waited for: the answer can be
    /// there before it.
    private func expect<Value: Equatable>(_ value: @autoclosure () -> Value, _ wanted: Value, _ text: String = "",
                                          line: UInt = #line) {
        for _ in 0..<10_000 where value() != wanted { usleep(1_000) }
        XCTAssertEqual(value(), wanted, text, line: line)
    }

    /// The probe's answer, waited for.
    private func ask(_ probe: DecoderProbe) -> DecoderProbe.Answer? {
        let answer = Mutex<DecoderProbe.Answer?>(nil)
        let answered = DispatchSemaphore(value: 0)
        probe.ask { given in
            XCTAssertFalse(Thread.isMainThread)
            answer.withLock { $0 = given }
            answered.signal()
        }
        XCTAssertEqual(answered.wait(timeout: .now() + 10), .success)
        return answer.withLock { $0 }
    }

    /// This Mac's hardware does it, asked in the same way as the app does.
    func testThisMacCan() throws {
        try VideoMachine.needHardware()
        let start = DispatchTime.now().uptimeNanoseconds
        XCTAssertEqual(ask(DecoderProbe(wait: Self.patient)), .yes)
        print(String(format: "decoder-probe: %.1f ms", Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6))
    }

    /// The software decoder shows the same picture, so the comparison itself
    /// is checked on every machine.
    func testTheRightPixelsAreAYes() throws {
        try VideoMachine.needAnyDecoder()
        XCTAssertEqual(ask(DecoderProbe(make: StripDecoderVideoTests.software, wait: Self.patient)), .yes)
    }

    /// However many ask at the same time and later, one picture is decoded.
    func testThePictureIsDecodedOnce() {
        let script = ScriptedDecoder()
        let probe = DecoderProbe(make: script.maker, wait: Self.patient)
        let answers = Mutex<[DecoderProbe.Answer]>([])
        let all = expectation(description: "every one is answered")
        all.expectedFulfillmentCount = 50
        DispatchQueue.concurrentPerform(iterations: 50) { _ in
            probe.ask { answer in
                answers.withLock { $0.append(answer) }
                all.fulfill()
            }
        }
        expect(script.inside, 1)
        XCTAssertEqual(answers.withLock { $0 }, [], "nobody is told before it is known")
        script.finish(0) { _ in .failed(-12910) }
        wait(for: [all], timeout: 10)
        XCTAssertEqual(answers.withLock { $0 }, Array(repeating: .no(-12910), count: 50))
        XCTAssertEqual(ask(probe), .no(-12910), "known from now on")
        XCTAssertEqual(script.opened, [448])
        XCTAssertEqual(script.tags.count, 1)
        expect(script.ended, [0], "the decoder is let go")
    }

    /// Pixels that are not the picture's: a decoder that drops the colour of
    /// every other pixel, or gives out black, is none.
    func testOtherPixelsAreANo() throws {
        let black = ScriptedDecoder()
        black.answer { _ in ScriptedDecoder.pixels(width: 1_572, height: 448) }
        XCTAssertEqual(ask(DecoderProbe(make: black.maker, wait: Self.patient)), .no(0))
        let small = ScriptedDecoder()
        small.answer { _ in ScriptedDecoder.pixels(width: 64, height: 64) }
        XCTAssertEqual(ask(DecoderProbe(make: small.maker, wait: Self.patient)), .no(0))

        // The right picture with one value of one sample changed.
        for (x, y, value) in ProbePicture.samples {
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, 1_572, 448, StripEncoder.fullRange, nil, &made)
            let buffer = try XCTUnwrap(made)
            func draw(_ changed: Int?) {
                CVPixelBufferLockBaseAddress(buffer, [])
                for sample in ProbePicture.samples { Self.set(sample.value, sample.x, sample.y, buffer) }
                if let changed {
                    var other = value
                    other[changed] ^= 1
                    Self.set(other, x, y, buffer)
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])
            }
            draw(nil)
            XCTAssertTrue(ProbePicture.isShown(by: buffer))
            for changed in 0..<3 {
                draw(changed)
                XCTAssertFalse(ProbePicture.isShown(by: buffer), "\(x), \(y), \(changed)")
            }
        }
    }

    private static func set(_ value: [UInt8], _ x: Int, _ y: Int, _ buffer: CVPixelBuffer) {
        guard let brightness = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let color = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return }
        brightness.storeBytes(of: value[0], toByteOffset: y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) + x, as: UInt8.self)
        let place = y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) + 2 * x
        color.storeBytes(of: value[1], toByteOffset: place, as: UInt8.self)
        color.storeBytes(of: value[2], toByteOffset: place + 1, as: UInt8.self)
    }

    /// An error that does not say that the machine cannot is no answer for
    /// the life of the app: the next question decodes the picture again.
    func testADecoderThatFailsIsAskedAgain() throws {
        try VideoMachine.needAnyDecoder()
        for status: OSStatus in [-12913, -12903, -12911, -17691, -12904, -12909, -17694, 305, 0] {
            let refusals = Mutex(1)
            let probe = DecoderProbe(make: { format in
                let refused = refusals.withLock { left in
                    defer { left -= 1 }
                    return left > 0
                }
                return refused ? .failure(DecoderError(status: status)) : StripDecoderVideoTests.software(format)
            }, wait: Self.patient)
            XCTAssertEqual(ask(probe), .notNow(status))
            XCTAssertEqual(ask(probe), .yes)
            XCTAssertEqual(ask(probe), .yes)
            XCTAssertEqual(refusals.withLock { $0 }, -1, "two pictures and no more")
        }
    }

    /// The same for a picture that the system dropped, or decoded and did not
    /// hand out.
    func testAPictureThatWasNotHandedOutIsAskedForAgain() {
        for result in [DecodedStrip.failed(0), .withheld] {
            let script = ScriptedDecoder()
            script.answer { _ in result }
            let probe = DecoderProbe(make: script.maker, wait: Self.patient)
            for count in 1...3 {
                XCTAssertEqual(ask(probe), .notNow(0))
                XCTAssertEqual(script.tags.count, count)
            }
            expect(script.ended, [0, 1, 2], "each decoder is let go")
        }
    }

    /// The format itself is not supported: that does not change.
    func testAFormatTheSystemDoesNotSupportIsANoForGood() {
        let script = ScriptedDecoder()
        script.answer { _ in .failed(-12910) }
        let probe = DecoderProbe(make: script.maker, wait: Self.patient)
        for _ in 0..<3 { XCTAssertEqual(ask(probe), .no(-12910)) }
        XCTAssertEqual(script.tags.count, 1)
    }

    /// "No decoder found" is what a machine without the hardware says, and
    /// may be what one says whose hardware is busy. It is told as a no, and
    /// asked again the next time.
    func testNoDecoderFoundIsANoForNow() {
        let script = ScriptedDecoder()
        script.refuse(-12906)
        script.answer { _ in .failed(-12906) }
        let probe = DecoderProbe(make: script.maker, wait: Self.patient)
        XCTAssertEqual(ask(probe), .no(-12906))
        XCTAssertEqual(script.tags.count, 0)
        XCTAssertEqual(ask(probe), .no(-12906))
        XCTAssertEqual(script.tags.count, 1, "asked again")
    }

    /// A decoder that takes the picture and never answers: everybody is told
    /// when the time is up, and the next question is a new try with a new
    /// session. What the old one says after that does not count any more.
    func testADecoderThatNeverAnswers() {
        let script = ScriptedDecoder()
        let probe = DecoderProbe(make: script.maker, wait: 500_000_000)
        for count in 1...3 {
            XCTAssertEqual(ask(probe), .notNow(0))
            expect(script.tags.count, count)
        }
        expect(script.ended, [0, 1], "the one before is let go for the next")

        script.answer { _ in .failed(-12910) }
        XCTAssertEqual(ask(probe), .no(-12910))
        script.finishAll { _ in .failed(-12904) }
        XCTAssertEqual(ask(probe), .no(-12910))
        XCTAssertEqual(script.tags.count, 4)
    }

    /// The time it has when nobody says another: two seconds.
    func testTheTimeADecoderHas() {
        let start = DispatchTime.now().uptimeNanoseconds
        XCTAssertEqual(ask(DecoderProbe(make: ScriptedDecoder().maker)), .notNow(0))
        XCTAssertGreaterThanOrEqual(DispatchTime.now().uptimeNanoseconds - start, 2_000_000_000)
    }

    /// The answer that comes after the time is up, and before anybody asks
    /// again, is still the answer.
    func testAnAnswerThatComesLate() {
        let script = ScriptedDecoder()
        let probe = DecoderProbe(make: script.maker, wait: 100_000_000)
        XCTAssertEqual(ask(probe), .notNow(0))
        expect(script.inside, 1)
        script.finish(0) { _ in .failed(-12910) }
        XCTAssertEqual(ask(probe), .no(-12910))
        XCTAssertEqual(script.tags.count, 1)
        expect(script.ended, [0])
    }

    /// Once somebody has asked again, only the new try counts: what comes of
    /// the old one then is not the answer to the new question.
    func testAnOldTryAnswersNobody() {
        let script = ScriptedDecoder()
        let probe = DecoderProbe(make: script.maker, wait: 1_000_000_000)
        XCTAssertEqual(ask(probe), .notNow(0))
        let answers = Mutex<[DecoderProbe.Answer]>([])
        probe.ask { answer in answers.withLock { $0.append(answer) } }
        expect(script.inside, 2)
        script.finish(0) { _ in .failed(-12904) }
        script.finish(0) { _ in .failed(-12910) }
        expect(answers.withLock { $0 }, [.no(-12910)])
        XCTAssertEqual(ask(probe), .no(-12910))
    }

    /// The system can also get stuck while it makes the decoder. The thread
    /// it holds is the only one, however often the question comes.
    func testADecoderThatIsStuckInTheMaking() {
        let stuck = DispatchSemaphore(value: 0)
        let made = Mutex(0)
        let script = ScriptedDecoder()
        script.answer { _ in .failed(-12910) }
        let make = script.maker
        let probe = DecoderProbe(make: { format in
            made.withLock { $0 += 1 }
            stuck.wait()
            return make(format)
        }, wait: 50_000_000)
        for _ in 0..<5 { XCTAssertEqual(ask(probe), .notNow(0)) }
        expect(made.withLock { $0 }, 1, "the others wait behind it")
        for _ in 0..<5 { stuck.signal() }
        expect(script.ended, [0, 1, 2, 3, 4])
        XCTAssertEqual(ask(probe), .no(-12910), "the last one's answer")
        XCTAssertEqual(made.withLock { $0 }, 5)
    }
}
