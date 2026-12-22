import Foundation
import RemoteCore
import XCTest
@testable import PlusRFB

/// The framer fed record by record with a dialect of the tests' own, on
/// inputs no host should send: valid records of updates, units, skips and
/// padding, then with bytes changed, records cut short, dropped or joined.
/// How the cases are numbered and run again is `FuzzTestCase`'s; the
/// target is `framer-records`.
///
/// What every case has to show: no crash; a clean result, the records
/// taken or refused with a failure that blames the host, never
/// `.internalError`; the same items and the same result when the same
/// records are framed again; after no record more bytes put together than
/// the largest thing the framer may put together; and every skip and
/// misaligned message counted.
final class RecordFuzzTests: FuzzTestCase {
    private static let layout: Int32 = 0x7001
    private static let skipped: Int32 = 0x7002
    private static let fixed: Int32 = 0x7003
    /// The most the framer may put together: the layout's unit below, its
    /// length field included. Message 0x50 may have 600 bytes of data, but
    /// only its head of 4 and the first 8 of them are kept; the rest is
    /// read and dropped.
    private static let mostPutTogether = 64

    /// A ServerCutText is put together in the same place as a unit, up to a
    /// limit of its own (rfb.md 19, row 21: 1 MiB, which no input here could
    /// reach). Here it is the units' number, so that one check holds both
    /// and short inputs get past it.
    private static var limits: RFBLimits {
        var limits = RFBLimits.standard
        limits.cutTextKeptBytes = mostPutTogether
        return limits
    }

    private static func dialect() -> FramerDialect {
        var dialect = FramerDialect()
        dialect.recordBoundaries = true
        dialect.messages = [0x50: .lengthInHead(head: 4, at: 2, width: 2, maximum: 600, kept: 8),
                            0x51: .wholeRecord]
        dialect.rectangles = [
            layout: .lengthPrefixed(width: 2, head: 2, at: 0, bound: .field,
                                    delivery: .unit(maximum: 64, setsFramebufferSize: true)),
            skipped: .lengthPrefixed(width: 4, head: 4, at: 0,
                                     bound: .perPixel(factor: 8, slack: 16, sideMaximum: 32),
                                     delivery: .skip(fullRequestAfter: true)),
            fixed: .fixed(3, delivery: .unit(maximum: 10, setsFramebufferSize: false)),
            6: .zlibPicture,
        ]
        dialect.framebufferSize = { raw in
            guard raw.count >= 6 else { return nil }
            return RemotePixelSize(width: Int(raw[2]) << 8 | Int(raw[3]), height: Int(raw[4]) << 8 | Int(raw[5]))
        }
        dialect.reportsEveryDesktopSize = true
        dialect.defersInitialSize = true
        dialect.unknownMessageRecordMaximum = 32
        dialect.skippedMessageMaximum = 4
        return dialect
    }

    /// One record's content, valid for the dialect.
    private static func record(using generator: inout SplitMix64, width: Int, height: Int) -> [UInt8] {
        func u16(_ value: Int) -> [UInt8] { [UInt8(value >> 8 & 0xff), UInt8(value & 0xff)] }
        switch generator.below(8) {
        case 0:
            // A bell, with padding now and then: misaligned.
            return [2] + FuzzStream.anyBytes(generator.below(3) == 0 ? generator.below(4) : 0, using: &generator)
        case 1:
            let length = generator.below(40)
            return [0x50, 0] + u16(length) + FuzzStream.anyBytes(length, using: &generator)
        case 2:
            return [0x51] + FuzzStream.anyBytes(generator.below(20), using: &generator)
        case 3:
            // An unknown message in a small record.
            return [0x90 + UInt8(generator.below(16))] + FuzzStream.anyBytes(generator.below(20), using: &generator)
        default:
            var rects: [UInt8] = []
            let count = 1 + generator.below(3)
            for _ in 0..<count {
                let w = 1 + generator.below(max(1, width))
                let h = 1 + generator.below(max(1, height))
                switch generator.below(5) {
                case 0:
                    rects += rectHeader(0, 0, w, h, RFBNumbers.Encoding.raw)
                        + FuzzStream.anyBytes(w * h * 4, using: &generator)
                case 1:
                    let size = u16(4 + generator.below(8)) + u16(4 + generator.below(8))
                    rects += rectHeader(0, 0, 0, 0, layout) + u16(4) + size
                case 2:
                    let length = generator.below(w * h * 8 + 16)
                    rects += rectHeader(0, 0, min(w, 32), min(h, 32), skipped) + [0, 0] + u16(length)
                        + FuzzStream.anyBytes(length, using: &generator)
                case 3:
                    rects += rectHeader(0, 0, 0, 0, fixed) + FuzzStream.anyBytes(3, using: &generator)
                default:
                    rects += rectHeader(0, 0, w, h, RFBNumbers.PseudoEncoding.desktopSize)
                }
            }
            return [0, 0] + u16(count) + rects
        }
    }

    /// The framer's run over `records`: what came out, as text, the failure
    /// if there was one, and the most bytes it had put together of one unit
    /// or text after any record.
    private static func frame(_ records: [[UInt8]])
        -> (out: [String], failure: RFBFailure?, framer: ServerMessageFramer, mostAssembling: Int) {
        let ledger = ChunkLedger()
        var framer = ServerMessageFramer(format: .bits32, size: RemotePixelSize(width: 8, height: 8),
                                         listed: ListedExtensions(encodings: [RFBNumbers.PseudoEncoding.desktopSize]),
                                         limits: limits, ledger: ledger, dialect: dialect())
        var out: [String] = []
        var mostAssembling = 0
        for content in records {
            let body = Chunk(Data(content), ledger: ledger).whole
            do throws(RFBFailure) {
                try framer.consumeRecord(body, emit: { item throws(RFBFailure) in out.append("\(Seen(item))") },
                                         extra: { item throws(RFBFailure) in
                                             if case .extensionUnit(let unit) = item {
                                                 out.append("unit \(unit.kind) \(unit.bytes.withBytes { Array($0) })")
                                             } else {
                                                 out.append("\(item)")
                                             }
                                         })
            } catch {
                return (out, error, framer, max(mostAssembling, framer.assemblingBytes))
            }
            mostAssembling = max(mostAssembling, framer.assemblingBytes)
        }
        return (out, nil, framer, mostAssembling)
    }

    func testTheFramerInRecords() throws {
        fuzz("framer-records", cases: 3_000) { one in
            var generator = one.generator
            var records: [[UInt8]] = []
            for _ in 0..<(1 + generator.below(8)) {
                records.append(Self.record(using: &generator, width: 8, height: 8))
            }
            // Then something no host should send.
            switch generator.below(6) {
            case 0:
                one.about = "valid"
            case 1:
                let index = generator.below(records.count)
                if !records[index].isEmpty {
                    let at = generator.below(records[index].count)
                    records[index][at] ^= UInt8(1 << generator.below(8))
                }
                one.about = "a bit flipped"
            case 2:
                let index = generator.below(records.count)
                records[index] = Array(records[index].prefix(generator.below(records[index].count + 1)))
                one.about = "a record cut short"
            case 3:
                if records.count > 1 { records.remove(at: generator.below(records.count)) }
                one.about = "a record dropped"
            case 4:
                if records.count > 1 {
                    let index = generator.below(records.count - 1)
                    records[index] += records.remove(at: index + 1)
                }
                one.about = "two records joined"
            default:
                records.append(FuzzStream.anyBytes(generator.below(48), using: &generator))
                one.about = "a record of any bytes"
            }
            one.input = records.flatMap { [UInt8($0.count >> 8 & 0xff), UInt8($0.count & 0xff)] + $0 }
            let first = Self.frame(records)
            let again = Self.frame(records)
            one.check(first.out == again.out && first.failure == again.failure, "the same records framed twice differ")
            if let failure = first.failure {
                one.check(failure != .internalError, "an internal error: two parts of the client disagree")
                one.wasAccepted = false
            } else {
                one.wasAccepted = true
            }
            one.check(first.framer.skippedMessages <= 4 + 1, "more skips than the dialect allows")
            one.check(first.mostAssembling <= Self.mostPutTogether, "\(first.mostAssembling) bytes put together")
        }
    }
}
