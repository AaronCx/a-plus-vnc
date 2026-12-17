import CommonCrypto
import Foundation
import PlusRFB

/// Bytes a computation owns and wipes: a buffer that is never copied,
/// zeroed with `memset_s` by `wipe()` and when it goes.
final class SecretBuffer {
    let count: Int
    let pointer: UnsafeMutablePointer<UInt8>

    init(count: Int) {
        self.count = count
        pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, count))
        pointer.initialize(repeating: 0, count: max(1, count))
    }

    deinit {
        wipe()
        pointer.deallocate()
    }

    var raw: UnsafeRawBufferPointer { UnsafeRawBufferPointer(start: pointer, count: count) }

    func wipe() {
        _ = memset_s(pointer, max(1, count), 0, max(1, count))
    }

    /// A copy, for a test that checks the wipe.
    var bytes: [UInt8] { Array(raw) }
}

/// The client's side of login type 33 (docs/protocol/ard.md 5.7; design
/// 3.4): the stretching, x, k, A, u, S, K, both proofs and the login key.
/// Each formula is a function of its own, so that a test can hold it to the
/// vectors of 34.2; `SRPJob` runs them in order and wipes what is secret.
enum SRPLogin {
    /// The number in exactly as many bytes as the prime has (5.7, "full").
    static func full(_ value: BigUInt, _ size: Int) -> [UInt8] {
        value.bigEndianBytes(count: size) ?? []
    }

    /// PBKDF2 with HMAC-SHA-512 over the password into `out` (128 bytes).
    /// The rounds have passed row 12; the call takes a 32-bit count.
    static func stretch(password: UnsafeRawBufferPointer, salt: [UInt8], rounds: UInt64,
                        into out: SecretBuffer) -> Bool {
        guard let count = UInt32(exactly: rounds) else { return false }
        let status = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                          password.baseAddress?.assumingMemoryBound(to: CChar.self), password.count,
                                          salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512), count,
                                          out.pointer, out.count)
        return status == kCCSuccess
    }

    /// x = SHA-512(salt, SHA-512(":", stretched)), into `out` (64 bytes).
    static func x(salt: [UInt8], stretched: SecretBuffer, into out: SecretBuffer) {
        let inner = SecretBuffer(count: Digest.sha512Bytes)
        [ARDNumbers.Login.colon].withUnsafeBytes { colon in
            Digest.sha512([colon, stretched.raw], into: inner.pointer)
        }
        salt.withUnsafeBytes { Digest.sha512([$0, inner.raw], into: out.pointer) }
        inner.wipe()
    }

    /// k = SHA-512(N full, g full).
    static func k(prime: [UInt8], generatorFull: [UInt8]) -> [UInt8] {
        Digest.sha512(prime, generatorFull)
    }

    /// u = SHA-512(A full, B full).
    static func u(clientPublic: [UInt8], hostPublic: [UInt8]) -> [UInt8] {
        Digest.sha512(clientPublic, hostPublic)
    }

    /// Our proof: SHA-512 of (SHA-512(N) xor SHA-512(g full)), SHA-512 of
    /// nothing, the salt, A full, B full and K. g is written full: the Mac
    /// refuses the proof with g in one byte (5.7).
    static func proof(prime: [UInt8], generatorFull: [UInt8], salt: [UInt8], clientPublic: [UInt8],
                      hostPublic: [UInt8], key: SecretBuffer) -> [UInt8] {
        let mixed = zip(Digest.sha512(prime), Digest.sha512(generatorFull)).map { $0 ^ $1 }
        let empty = Digest.sha512([UInt8]())
        var out = [UInt8](repeating: 0, count: Digest.sha512Bytes)
        mixed.withUnsafeBytes { m in
            empty.withUnsafeBytes { e in
                salt.withUnsafeBytes { s in
                    clientPublic.withUnsafeBytes { a in
                        hostPublic.withUnsafeBytes { b in
                            out.withUnsafeMutableBufferPointer { Digest.sha512([m, e, s, a, b, key.raw], into: $0.baseAddress!) }
                        }
                    }
                }
            }
        }
        return out
    }

    /// The Mac's proof: SHA-512(A full, our proof, K).
    static func hostProof(clientPublic: [UInt8], proof: [UInt8], key: SecretBuffer) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: Digest.sha512Bytes)
        clientPublic.withUnsafeBytes { a in
            proof.withUnsafeBytes { p in
                out.withUnsafeMutableBufferPointer { Digest.sha512([a, p, key.raw], into: $0.baseAddress!) }
            }
        }
        return out
    }

    /// u of zero ends the login: a check of ours beyond the standard (5.7).
    static func usable(u: [UInt8]) -> Bool {
        u.contains { $0 != 0 }
    }
}

/// What the computation of login type 33 came to: what our proof's message
/// carries, and the two secrets the opening needs afterwards.
final class SRPResult: OpeningComputationResult {
    /// A full.
    let clientPublic: [UInt8]
    let proof: [UInt8]
    /// What the Mac's proof has to be; compared in full, then wiped.
    let expectedHostProof: SecretBytes
    /// The first 16 bytes of SHA-256 of K, which opens the key change
    /// (5.10); wiped once it has.
    let loginKey: SecretBytes
    /// B came in a block that began with a zero byte (Q4: logged).
    let hostPublicBeganWithZero: Bool

    init(clientPublic: [UInt8], proof: [UInt8], expectedHostProof: SecretBytes, loginKey: SecretBytes,
         hostPublicBeganWithZero: Bool) {
        self.clientPublic = clientPublic
        self.proof = proof
        self.expectedHostProof = expectedHostProof
        self.loginKey = loginKey
        self.hostPublicBeganWithZero = hostPublicBeganWithZero
    }

    func wipe() {
        expectedHostProof.wipe()
        loginKey.wipe()
    }
}

/// The computation of login type 33 as the link runs it, on its login queue
/// (design 3.4). Pure but for its random source. Every secret it makes,
/// and the password it is given, is wiped at the step after its last use
/// and on every path out.
struct SRPJob: OpeningComputation {
    let password: SecretBytes
    let challenge: LoginMessages.Challenge
    let random: @Sendable (UnsafeMutableRawBufferPointer) -> Bool
    let draws: Int
    /// For tests: shown, after the wipe, every secret buffer and number the
    /// job made, as bytes.
    var inspect: (@Sendable ([[UInt8]]) -> Void)?

    func run(shouldStop: @escaping @Sendable () -> Bool) -> Result<(any OpeningComputationResult)?, RFBFailure> {
        var secrets: [SecretBuffer] = []
        var numbers: [BigUInt] = []
        defer {
            password.wipe()
            for buffer in secrets { buffer.wipe() }
            for index in numbers.indices { numbers[index].wipe() }
            inspect?(secrets.map(\.bytes) + numbers.map { $0.bigEndianBytes(count: 8 * 136) ?? [1] })
        }
        func fail(_ kind: ARDFailure.Kind) -> Result<(any OpeningComputationResult)?, RFBFailure> {
            .failure(ARDFailure(kind, .nothingDerivedSent).rfb)
        }
        let size = challenge.prime.count
        guard !shouldStop() else { return .success(nil) }
        guard let primeValue = BigUInt(bigEndian: challenge.prime), let modulus = MontgomeryModulus(primeValue),
              let generator = BigUInt(bigEndian: challenge.generator),
              let hostValue = BigUInt(bigEndian: challenge.hostPublic) else {
            return fail(.mismatch("the group"))
        }
        let generatorFull = SRPLogin.full(generator, size)
        let hostPublic = SRPLogin.full(hostValue, size)

        // 1, 2: the stretching, then x; the password and the stretched
        // password are wiped once x exists.
        let stretched = SecretBuffer(count: ARDNumbers.Login.stretchedBytes)
        let xBytes = SecretBuffer(count: Digest.sha512Bytes)
        secrets += [stretched, xBytes]
        let stretchedOK = password.withBytes {
            SRPLogin.stretch(password: $0, salt: challenge.salt, rounds: challenge.rounds, into: stretched)
        }
        password.wipe()
        guard stretchedOK else { return fail(.system("the stretching")) }
        SRPLogin.x(salt: challenge.salt, stretched: stretched, into: xBytes)
        stretched.wipe()
        guard !shouldStop() else { return .success(nil) }

        // 3: k, reduced (in the real group it is below N already).
        guard let kValue = BigUInt(bigEndian: SRPLogin.k(prime: challenge.prime, generatorFull: generatorFull)) else {
            return fail(.mismatch("k"))
        }
        let k = modulus.reduce(kValue)

        // 4: a, drawn again while A would begin with a zero byte.
        let drawn = SecretBuffer(count: ARDNumbers.Login.secretBytes)
        secrets.append(drawn)
        var clientPublic: [UInt8] = []
        var tries = 0
        numbers.append(BigUInt(0))
        let a = numbers.count - 1
        while clientPublic.first ?? 0 == 0 {
            tries += 1
            guard tries <= draws else { return fail(.system("no secret number in \(draws) draws")) }
            guard random(UnsafeMutableRawBufferPointer(start: drawn.pointer, count: drawn.count)) else {
                return fail(.system("the random source"))
            }
            numbers[a].wipe()
            numbers[a] = BigUInt(bigEndian: drawn.raw) ?? BigUInt(0)
            drawn.wipe()
            guard let power = modulus.power(generator, numbers[a], shouldStop: shouldStop) else {
                return .success(nil)
            }
            clientPublic = SRPLogin.full(power, size)
        }

        // 5: u, not zero.
        let uBytes = SRPLogin.u(clientPublic: clientPublic, hostPublic: hostPublic)
        guard SRPLogin.usable(u: uBytes), let u = BigUInt(bigEndian: uBytes) else {
            return fail(.mismatch("u is zero"))
        }

        // 6: S = (B - k g^x)^(a + u x) mod N. Every secret number goes
        // straight into `numbers` and nowhere else, so that each has one
        // copy, which the wipe reaches where it lies.
        func keep(_ value: BigUInt?) -> Int? {
            guard let value else { return nil }
            numbers.append(value)
            return numbers.count - 1
        }
        guard let x = keep(BigUInt(bigEndian: xBytes.raw)) else { return fail(.mismatch("x")) }
        xBytes.wipe()
        guard let verifier = keep(modulus.power(generator, numbers[x], shouldStop: shouldStop)) else {
            return .success(nil)
        }
        numbers.append(modulus.multiply(k, numbers[verifier]))
        numbers.append(modulus.subtract(hostValue, numbers[numbers.count - 1]))
        let base = numbers.count - 1
        numbers.append(BigUInt.product(u, numbers[x]))
        numbers.append(BigUInt.sum(numbers[a], numbers[numbers.count - 1]))
        let exponent = numbers.count - 1
        guard let shared = keep(modulus.power(numbers[base], numbers[exponent], shouldStop: shouldStop)) else {
            return .success(nil)
        }
        var sharedFull = SRPLogin.full(numbers[shared], size)
        let key = SecretBuffer(count: Digest.sha512Bytes)
        secrets.append(key)
        sharedFull.withUnsafeBytes { Digest.sha512([$0], into: key.pointer) }
        Digest.wipe(&sharedFull)

        // 7: the proofs and the login key.
        let proof = SRPLogin.proof(prime: challenge.prime, generatorFull: generatorFull, salt: challenge.salt,
                                   clientPublic: clientPublic, hostPublic: hostPublic, key: key)
        let hostProof = SRPLogin.hostProof(clientPublic: clientPublic, proof: proof, key: key)
        let keyDigest = SecretBuffer(count: Digest.sha256Bytes)
        secrets.append(keyDigest)
        Digest.sha256(key.raw, into: keyDigest.pointer)
        let loginKey = SecretBytes(Array(keyDigest.raw.prefix(ARDNumbers.Login.loginKeyBytes)))
        return .success(SRPResult(clientPublic: clientPublic, proof: proof, expectedHostProof: SecretBytes(hostProof),
                                  loginKey: loginKey, hostPublicBeganWithZero: challenge.hostPublic.first == 0))
    }
}
