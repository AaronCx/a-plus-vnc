import Foundation
import XCTest

/// The protocol notes, docs/protocol/ard.md, read from the package at run
/// time, so that a vector copied into a test and the same vector in the
/// notes cannot drift apart: a byte changed on one side fails the test that
/// compares them (design 10.3).
enum Notes {
    /// The option text of the vectors' challenge (34.3 writes it as
    /// `<option text>`).
    static let optionText = Array("mda=SHA-512,replay_detection,conf+int=ChaCha20-Poly1305,kdf=SALTED-SHA512-PBKDF2".utf8)

    static func text() throws -> String {
        // This file is Tests/PlusARDTests/Support/Notes.swift.
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { url.deleteLastPathComponent() }
        url.appendPathComponent("docs")
        url.appendPathComponent("protocol")
        url.appendPathComponent("ard.md")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The labelled byte strings of the code blocks of the section whose
    /// heading begins with `heading`, in their order. A label stands
    /// at the start of a line, up to two spaces; its bytes are the pairs of
    /// hexadecimal digits that follow, on its line and on the indented lines
    /// after it, up to the first word that is not such a pair. A line with
    /// no two spaces is a title and has no bytes. `<option text>` stands
    /// for `optionText`.
    static func vectorList(after heading: String) throws -> [(label: String, bytes: [UInt8])] {
        let lines = try text().components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.hasPrefix(heading) }) else {
            throw Missing(what: heading)
        }
        var inBlock = false
        var result: [(label: String, bytes: [UInt8])] = []
        var open = false
        for line in lines[(start + 1)...] {
            if line.hasPrefix("### ") { break }
            if line.hasPrefix("```") {
                inBlock.toggle()
                open = false
                continue
            }
            guard inBlock, !line.isEmpty else { continue }
            if line.first != " " {
                guard let gap = line.range(of: "  ") else {
                    open = false
                    continue
                }
                result.append((String(line[..<gap.lowerBound]), hexPairs(line[gap.upperBound...])))
                open = true
            } else if open {
                result[result.count - 1].bytes += hexPairs(Substring(line))
            }
        }
        return result
    }

    /// `vectorList` as a table; a label that comes twice keeps its first
    /// bytes.
    static func vectors(after heading: String) throws -> [String: [UInt8]] {
        var table: [String: [UInt8]] = [:]
        for (label, bytes) in try vectorList(after: heading) where table[label] == nil {
            table[label] = bytes
        }
        return table
    }

    /// The bytes of a vector of 34.6 written as lines of bytes and a
    /// remark (`**Vector S7**`): its first code block, or the one after it
    /// with `block: 1`.
    static func vector(_ name: String, block index: Int = 0) throws -> [UInt8] {
        let lines = try text().components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.hasPrefix("**Vector \(name)**") }) else {
            throw Missing(what: "vector \(name)")
        }
        var from = start + 1
        var block = (begin: 0, close: 0)
        for _ in 0...index {
            guard let begin = lines[from...].firstIndex(of: "```"),
                  let close = lines[(begin + 1)...].firstIndex(of: "```") else { throw Missing(what: name) }
            block = (begin, close)
            from = close + 1
        }
        // A remark begins after two spaces, and may hold numbers.
        return lines[(block.begin + 1)..<block.close].flatMap { line in
            hexPairs(line.range(of: "  ").map { line[..<$0.lowerBound] } ?? Substring(line))
        }
    }

    /// The 512 bytes of the prime as 5.6 prints them.
    static func primeBytes() throws -> [UInt8] {
        let lines = try text().components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.hasPrefix("**The prime.**") }),
              let open = lines[start...].firstIndex(of: "```"),
              let close = lines[(open + 1)...].firstIndex(of: "```") else { throw Missing(what: "the prime") }
        return lines[(open + 1)..<close].flatMap { hexPairs(Substring($0)) }
    }

    /// The pairs of hexadecimal digits at the start of `text`, up to the
    /// first word that is not one.
    static func hexPairs(_ text: Substring) -> [UInt8] {
        var bytes: [UInt8] = []
        let words = text.split(separator: " ")
        var index = 0
        while index < words.count {
            let word = words[index]
            if word == "<option", index + 1 < words.count, words[index + 1] == "text>" {
                bytes += optionText
                index += 2
                continue
            }
            guard word.count == 2, let byte = UInt8(word, radix: 16) else { break }
            bytes.append(byte)
            index += 1
        }
        return bytes
    }

    struct Missing: Error, CustomStringConvertible {
        let what: String
        var description: String { "ard.md has no \(what)" }
    }
}

/// Hexadecimal digits as bytes, white space ignored: the notes' own form.
func hex(_ text: String) -> [UInt8] {
    var bytes: [UInt8] = []
    var high: UInt8?
    for scalar in text.unicodeScalars {
        guard let digit = UInt8(String(scalar), radix: 16) else { continue }
        if let first = high {
            bytes.append(first << 4 | digit)
            high = nil
        } else {
            high = digit
        }
    }
    return bytes
}
