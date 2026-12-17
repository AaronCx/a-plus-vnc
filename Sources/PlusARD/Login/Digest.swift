import CommonCrypto
import Foundation

/// The digests of the login and the records, CommonCrypto's (design 3.4):
/// they write into memory the caller owns and can wipe, and each context is
/// wiped with `memset_s` once it is done.
enum Digest {
    static let sha512Bytes = Int(CC_SHA512_DIGEST_LENGTH)
    static let sha256Bytes = Int(CC_SHA256_DIGEST_LENGTH)
    static let sha1Bytes = Int(CC_SHA1_DIGEST_LENGTH)

    /// SHA-512 of the parts one after another, into `out`, which has room
    /// for 64 bytes.
    static func sha512(_ parts: [UnsafeRawBufferPointer], into out: UnsafeMutablePointer<UInt8>) {
        var context = CC_SHA512_CTX()
        CC_SHA512_Init(&context)
        for part in parts where part.count > 0 {
            _ = CC_SHA512_Update(&context, part.baseAddress, CC_LONG(part.count))
        }
        CC_SHA512_Final(out, &context)
        wipe(&context)
    }

    /// SHA-512 of values that are not secret.
    static func sha512(_ parts: [UInt8]...) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: sha512Bytes)
        withPointers(parts) { pointers in
            out.withUnsafeMutableBufferPointer { sha512(pointers, into: $0.baseAddress!) }
        }
        return out
    }

    /// SHA-256 of `bytes` into `out`, which has room for 32 bytes.
    static func sha256(_ bytes: UnsafeRawBufferPointer, into out: UnsafeMutablePointer<UInt8>) {
        var context = CC_SHA256_CTX()
        CC_SHA256_Init(&context)
        if bytes.count > 0 { _ = CC_SHA256_Update(&context, bytes.baseAddress, CC_LONG(bytes.count)) }
        CC_SHA256_Final(out, &context)
        wipe(&context)
    }

    static func sha256(_ bytes: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: sha256Bytes)
        bytes.withUnsafeBytes { raw in out.withUnsafeMutableBufferPointer { sha256(raw, into: $0.baseAddress!) } }
        return out
    }

    /// SHA-1 of the parts one after another, into `out`, which has room for
    /// 20 bytes (the records' digest, ard.md 9.1).
    static func sha1(_ parts: [UnsafeRawBufferPointer], into out: UnsafeMutablePointer<UInt8>) {
        var context = CC_SHA1_CTX()
        CC_SHA1_Init(&context)
        for part in parts where part.count > 0 {
            _ = CC_SHA1_Update(&context, part.baseAddress, CC_LONG(part.count))
        }
        CC_SHA1_Final(out, &context)
        wipe(&context)
    }

    /// Overwrites a value where it lies, with a call the compiler may not
    /// remove as a store nobody reads.
    static func wipe<T>(_ value: inout T) {
        withUnsafeMutableBytes(of: &value) { raw in
            if let base = raw.baseAddress, raw.count > 0 { _ = memset_s(base, raw.count, 0, raw.count) }
        }
    }

    /// Overwrites the bytes of an array where they lie.
    static func wipe(_ bytes: inout [UInt8]) {
        bytes.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress, raw.count > 0 { _ = memset_s(base, raw.count, 0, raw.count) }
        }
    }

    /// Calls `body` with a pointer to each array's bytes.
    private static func withPointers<R>(_ arrays: [[UInt8]], _ body: ([UnsafeRawBufferPointer]) -> R) -> R {
        var pointers: [UnsafeRawBufferPointer] = []
        func next(_ index: Int) -> R {
            guard index < arrays.count else { return body(pointers) }
            return arrays[index].withUnsafeBytes { raw in
                pointers.append(raw)
                return next(index + 1)
            }
        }
        return next(0)
    }
}
