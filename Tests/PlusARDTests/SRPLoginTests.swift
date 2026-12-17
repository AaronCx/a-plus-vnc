import Foundation
import Synchronization
import XCTest
@testable import PlusARD
import PlusRFB

/// The client's computation of login type 33 against docs/protocol/ard.md
/// 34.2, in the small group and in the real one, and its wiping.
final class SRPLoginTests: XCTestCase {
    private var small: [String: [UInt8]] = [:]

    override func setUpWithError() throws {
        small = try Notes.vectors(after: "### 34.2")
    }

    private func v(_ label: String, file: StaticString = #filePath, line: UInt = #line) throws -> [UInt8] {
        try XCTUnwrap(small[label], "34.2 has no \(label)", file: file, line: line)
    }

    /// A random source that hands out these blocks in turn, then fails.
    private func source(_ blocks: [[UInt8]]) -> @Sendable (UnsafeMutableRawBufferPointer) -> Bool {
        let left = Mutex(blocks)
        return { buffer in
            left.withLock { blocks in
                guard !blocks.isEmpty, blocks[0].count == buffer.count else { return false }
                let block = blocks.removeFirst()
                for index in block.indices { buffer[index] = block[index] }
                return true
            }
        }
    }

    private func challenge(prime: [UInt8], hostPublic: [UInt8]) throws -> LoginMessages.Challenge {
        LoginMessages.Challenge(prime: prime, generator: [5], salt: try v("salt"), hostPublic: hostPublic,
                                rounds: 1_000, options: Notes.optionText)
    }

    private func job(_ challenge: LoginMessages.Challenge, a: [[UInt8]],
                     inspect: (@Sendable ([[UInt8]]) -> Void)? = nil) -> SRPJob {
        SRPJob(password: SecretBytes(Array("xyz".utf8)), challenge: challenge, random: source(a), draws: 64,
               inspect: inspect)
    }

    private func result(_ job: SRPJob) throws -> SRPResult {
        let outcome = try job.run(shouldStop: { false }).get()
        return try XCTUnwrap(outcome as? SRPResult)
    }

    /// `a` of the small vectors in the secret's 64 bytes.
    private func smallA() throws -> [UInt8] {
        [UInt8](repeating: 0, count: 48) + (try v("a"))
    }

    // MARK: The small group

    func testEveryFormulaOfTheSmallGroup() throws {
        let stretched = SecretBuffer(count: 128)
        let ok = Array("xyz".utf8).withUnsafeBytes {
            SRPLogin.stretch(password: $0, salt: (try? v("salt")) ?? [], rounds: 1_000, into: stretched)
        }
        XCTAssertTrue(ok)
        XCTAssertEqual(stretched.bytes, try v("stretched password"))
        let x = SecretBuffer(count: 64)
        SRPLogin.x(salt: try v("salt"), stretched: stretched, into: x)
        XCTAssertEqual(x.bytes, try v("x"))
        let gFull = [UInt8](repeating: 0, count: 15) + [5]
        XCTAssertEqual(SRPLogin.k(prime: try v("N"), generatorFull: gFull), try v("k"))
        XCTAssertEqual(SRPLogin.u(clientPublic: try v("A"), hostPublic: try v("B")), try v("u"))
        let key = SecretBuffer(count: 64)
        try v("K").withUnsafeBytes { raw in key.pointer.update(from: raw.bindMemory(to: UInt8.self).baseAddress!, count: 64) }
        let proof = SRPLogin.proof(prime: try v("N"), generatorFull: gFull, salt: try v("salt"),
                                   clientPublic: try v("A"), hostPublic: try v("B"), key: key)
        XCTAssertEqual(proof, try v("our proof"))
        // The form a Mac refuses, with g in one byte, is not ours.
        XCTAssertEqual(SRPLogin.proof(prime: try v("N"), generatorFull: [5], salt: try v("salt"),
                                      clientPublic: try v("A"), hostPublic: try v("B"), key: key),
                       try v("our proof, g short"))
        XCTAssertNotEqual(proof, try v("our proof, g short"))
        XCTAssertEqual(SRPLogin.hostProof(clientPublic: try v("A"), proof: proof, key: key), try v("the Mac's proof"))
    }

    func testTheWholeJobInTheSmallGroup() throws {
        let done = try result(job(try challenge(prime: try v("N"), hostPublic: try v("B")), a: [try smallA()]))
        XCTAssertEqual(done.clientPublic, try v("A"))
        XCTAssertEqual(done.proof, try v("our proof"))
        XCTAssertEqual(done.expectedHostProof.withBytes { Array($0) }, try v("the Mac's proof"))
        XCTAssertEqual(done.loginKey.withBytes { Array($0) }, try v("login key"))
        XCTAssertFalse(done.hostPublicBeganWithZero)
    }

    func testAnAThatBeginsWithAZeroByteIsDrawnAgain() throws {
        // Find a secret whose A begins with a zero byte in the small group.
        let prime = try v("N")
        let modulus = try XCTUnwrap(MontgomeryModulus(try XCTUnwrap(BigUInt(bigEndian: prime))))
        var candidate = [UInt8](repeating: 0, count: 64)
        var found: [UInt8]?
        for seed in 1...20_000 {
            candidate[62] = UInt8(seed >> 8)
            candidate[63] = UInt8(seed & 0xff)
            let power = modulus.power(BigUInt(bigEndian: [5])!, BigUInt(bigEndian: candidate)!, shouldStop: { false })
            if power?.bigEndianBytes(count: 16)?.first == 0 {
                found = candidate
                break
            }
        }
        let leading = try XCTUnwrap(found)
        let done = try result(job(try challenge(prime: prime, hostPublic: try v("B")), a: [leading, try smallA()]))
        XCTAssertEqual(done.clientPublic, try v("A"))
        // With only such draws the login ends.
        let ended = job(try challenge(prime: prime, hostPublic: try v("B")), a: [leading, leading])
        XCTAssertThrowsError(try ended.run(shouldStop: { false }).get())
    }

    func testBIsWrittenFullWhateverItsBlock() throws {
        let prime = try v("N")
        let shortB: [UInt8] = [0x01] + [UInt8](repeating: 0x5a, count: 14)
        let one = try result(job(try challenge(prime: prime, hostPublic: shortB), a: [try smallA()]))
        let two = try result(job(try challenge(prime: prime, hostPublic: [0] + shortB), a: [try smallA()]))
        XCTAssertEqual(one.proof, two.proof)
        XCTAssertEqual(one.loginKey.withBytes { Array($0) }, two.loginKey.withBytes { Array($0) })
        XCTAssertTrue(two.hostPublicBeganWithZero)
        XCTAssertFalse(one.hostPublicBeganWithZero)
    }

    func testUOfZeroIsRefused() {
        XCTAssertFalse(SRPLogin.usable(u: [UInt8](repeating: 0, count: 64)))
        XCTAssertTrue(SRPLogin.usable(u: [UInt8](repeating: 0, count: 63) + [1]))
    }

    func testEverySecretIsWipedAndThePasswordToo() throws {
        let seen = Mutex<[[UInt8]]>([])
        let password = SecretBytes(Array("xyz".utf8))
        let made = SRPJob(password: password, challenge: try challenge(prime: try v("N"), hostPublic: try v("B")),
                          random: source([try smallA()]), draws: 64, inspect: { all in seen.withLock { $0 = all } })
        _ = try result(made)
        let buffers = seen.withLock { $0 }
        XCTAssertGreaterThanOrEqual(buffers.count, 10)
        for (index, buffer) in buffers.enumerated() {
            XCTAssertTrue(buffer.allSatisfy { $0 == 0 }, "secret \(index) was not wiped")
        }
        XCTAssertTrue(password.withBytes { $0.allSatisfy { $0 == 0 } })
    }

    func testAStopEndsTheJobAndWipesThePassword() throws {
        let password = SecretBytes(Array("xyz".utf8))
        let made = SRPJob(password: password, challenge: try challenge(prime: try v("N"), hostPublic: try v("B")),
                          random: source([try smallA()]), draws: 64)
        let outcome = try made.run(shouldStop: { true }).get()
        XCTAssertNil(outcome)
        XCTAssertTrue(password.withBytes { $0.allSatisfy { $0 == 0 } })
    }

    // MARK: The real group

    func testTheRealGroupOfTheVectors() throws {
        let prime = ARDNumbers.prime
        let modulus = try XCTUnwrap(MontgomeryModulus(try XCTUnwrap(BigUInt(bigEndian: prime))))
        let g = try XCTUnwrap(BigUInt(bigEndian: [5]))
        // The Mac's half: v = g^x, B = k v + g^b.
        let x = try XCTUnwrap(BigUInt(bigEndian: try v("x")))
        let verifier = try XCTUnwrap(modulus.power(g, x, shouldStop: { false }))
        XCTAssertEqual(Digest.sha256(SRPLogin.full(verifier, 512)), try v("SHA-256 of real v"))
        let k = try XCTUnwrap(BigUInt(bigEndian: try v("real k")))
        let gb = try XCTUnwrap(modulus.power(g, try XCTUnwrap(BigUInt(bigEndian: try v("real b"))), shouldStop: { false }))
        let hostPublic = SRPLogin.full(modulus.add(modulus.multiply(k, verifier), gb), 512)
        XCTAssertEqual(Digest.sha256(hostPublic), try v("SHA-256 of real B"))
        XCTAssertEqual(SRPLogin.k(prime: prime, generatorFull: SRPLogin.full(g, 512)), try v("real k"))

        let done = try result(job(try challenge(prime: prime, hostPublic: hostPublic), a: [try v("real a")]))
        XCTAssertEqual(Digest.sha256(done.clientPublic), try v("SHA-256 of real A"))
        XCTAssertEqual(SRPLogin.u(clientPublic: done.clientPublic, hostPublic: hostPublic), try v("real u"))
        XCTAssertEqual(done.proof, try v("real proof"))
        XCTAssertNotEqual(done.proof, try v("real proof, g short"))
        XCTAssertEqual(done.expectedHostProof.withBytes { Array($0) }, try v("real Mac's proof"))
        XCTAssertEqual(done.loginKey.withBytes { Array($0) }, try v("real login key"))
        // The Mac's S, (A v^u)^b, is the one of the vectors.
        let u = try XCTUnwrap(BigUInt(bigEndian: try v("real u")))
        let aValue = try XCTUnwrap(BigUInt(bigEndian: done.clientPublic))
        let vu = try XCTUnwrap(modulus.power(verifier, u, shouldStop: { false }))
        let b = try XCTUnwrap(BigUInt(bigEndian: try v("real b")))
        let shared = try XCTUnwrap(modulus.power(modulus.multiply(aValue, vu), b, shouldStop: { false }))
        XCTAssertEqual(Digest.sha256(SRPLogin.full(shared, 512)), try v("SHA-256 of real S"))
        XCTAssertEqual(Digest.sha512(SRPLogin.full(shared, 512)), try v("real K"))
    }

    // MARK: Timed, by hand

    /// The client's arithmetic of one login in the real group, optimised,
    /// for docs/benchmarks.md. Runs only with `PLUSRFB_BENCH=1`.
    func testTheLoginTimed() throws {
        guard ProcessInfo.processInfo.environment["PLUSRFB_BENCH"] == "1" else { return }
        let prime = ARDNumbers.prime
        let modulus = try XCTUnwrap(MontgomeryModulus(try XCTUnwrap(BigUInt(bigEndian: prime))))
        let g = try XCTUnwrap(BigUInt(bigEndian: [5]))
        let verifier = try XCTUnwrap(modulus.power(g, try XCTUnwrap(BigUInt(bigEndian: try v("x"))),
                                                   shouldStop: { false }))
        let k = try XCTUnwrap(BigUInt(bigEndian: try v("real k")))
        let b = try XCTUnwrap(BigUInt(bigEndian: try v("real b")))
        let gb = try XCTUnwrap(modulus.power(g, b, shouldStop: { false }))
        let hostPublic = SRPLogin.full(modulus.add(modulus.multiply(k, verifier), gb), 512)
        let challenge = try challenge(prime: prime, hostPublic: hostPublic)
        var times: [Double] = []
        for _ in 0..<7 {
            let start = DispatchTime.now().uptimeNanoseconds
            _ = try result(job(challenge, a: [try v("real a")]))
            times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        }
        let median = times.sorted()[times.count / 2]
        let row = "the client's arithmetic of one login of type 33, 4,096-bit group, 1,000 rounds"
        print("bench-row: | \(row) | \(String(format: "%.1f", median)) ms |")
    }
}
