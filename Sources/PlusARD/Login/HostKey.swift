import Foundation
import Security

/// The Mac's RSA public key from its key reply (docs/protocol/ard.md 5.4),
/// through Security: no parser of ours. It hides the account name in the
/// hello (5.5) and does nothing else; its SHA-256 digest is what the host
/// record keeps once the Mac's proof was right (5.11).
struct HostKey {
    private let key: SecKey
    /// The key's size in bytes, which is also the size of what it encrypts.
    let blockSize: Int
    /// SHA-256 of the DER bytes as the Mac sent them.
    let digest: [UInt8]

    /// Nil unless the system takes `der` as a public RSA key (the form that
    /// names its algorithm, or the bare one) of a size within `bits`
    /// (32, row 4).
    init?(der: [UInt8], bits: ClosedRange<Int>) {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(Data(der) as CFData, attributes as CFDictionary, &error) else {
            error?.release()
            return nil
        }
        let size = SecKeyGetBlockSize(key)
        guard bits.contains(size * 8),
              SecKeyIsAlgorithmSupported(key, .encrypt, .rsaEncryptionPKCS1) else { return nil }
        self.key = key
        blockSize = size
        digest = Digest.sha256(der)
    }

    /// `plain` encrypted with PKCS #1 version 1.5 padding, whose random
    /// bytes are the system's (RFC 8017 7.2.1): `blockSize` bytes, new every
    /// time. Nil when the system refuses, as it does for more than
    /// `blockSize` less 11 bytes. The plain bytes are handed over in place,
    /// not copied by us.
    func encrypt(_ plain: UnsafeRawBufferPointer) -> [UInt8]? {
        guard let base = plain.baseAddress?.assumingMemoryBound(to: UInt8.self),
              let data = CFDataCreateWithBytesNoCopy(nil, base, plain.count, kCFAllocatorNull) else { return nil }
        var error: Unmanaged<CFError>?
        guard let sealed = SecKeyCreateEncryptedData(key, .rsaEncryptionPKCS1, data, &error) as Data? else {
            error?.release()
            return nil
        }
        let bytes = [UInt8](sealed)
        return bytes.count == blockSize ? bytes : nil
    }
}
