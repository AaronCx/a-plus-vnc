import Foundation
import Security

/// Throwaway RSA keys of the tests' own, made by the system, never kept.
final class TestKey: @unchecked Sendable {
    let privateKey: SecKey
    /// The public key as a Mac sends it: the DER form that names its
    /// algorithm (SubjectPublicKeyInfo, docs/protocol/ard.md 5.4).
    let der: [UInt8]
    /// The bare form the system exports.
    let bare: [UInt8]

    init?(bits: Int) {
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: bits]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
              let publicKey = SecKeyCopyPublicKey(key),
              let exported = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else { return nil }
        privateKey = key
        bare = [UInt8](exported)
        der = TestKey.wrap(bare)
    }

    /// What the private half makes of a block of PKCS #1 version 1.5.
    func decrypt(_ block: [UInt8]) -> [UInt8]? {
        var error: Unmanaged<CFError>?
        let data = SecKeyCreateDecryptedData(privateKey, .rsaEncryptionPKCS1, Data(block) as CFData, &error)
        return (data as Data?).map { [UInt8]($0) }
    }

    /// A bare public key in the DER form that names the algorithm:
    /// SEQUENCE { SEQUENCE { rsaEncryption, NULL }, BIT STRING { 0, key } }.
    static func wrap(_ bare: [UInt8]) -> [UInt8] {
        let algorithm: [UInt8] = [0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00]
        let bitString = [0x03] + length(bare.count + 1) + [0x00] + bare
        let body = algorithm + bitString
        return [0x30] + length(body.count) + body
    }

    private static func length(_ count: Int) -> [UInt8] {
        if count < 0x80 { return [UInt8(count)] }
        if count < 0x100 { return [0x81, UInt8(count)] }
        return [0x82, UInt8(count >> 8), UInt8(count & 0xff)]
    }

    /// One key of 2,048 bits for the whole run: making one takes a while.
    static let shared: TestKey = TestKey(bits: 2_048)!
    /// For a Mac whose key has changed.
    static let other: TestKey = TestKey(bits: 2_048)!
}
