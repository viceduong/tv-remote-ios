//
//  ADBKey.swift
//  TVRemote
//
//  The identity this iPhone presents to the TV. adb auth is a 20-byte challenge signed
//  with PKCS#1 v1.5 / SHA-1; the first connect sends a signature, and if the TV does not
//  know the key yet it asks for the public key and pops up an on-screen prompt.
//
//  The key lives in the keychain (the TV remembers it in /data/misc/adb/adb_keys after
//  the first approval), so pairing is a one-time step per TV.
//

import Foundation
import Security

struct ADBKey {
    /// Keychain application tag. Change it to make the app look like a new host to the TV.
    private static let tag = Data("dev.pi.tvremote.adb.key".utf8)
    /// Shown in the TV's approval dialog as the requesting computer.
    private static let userInfo = "tvremote@ios"
    private static let keySizeBits = 2048

    let privateKey: SecKey

    static func loadOrCreate() throws -> ADBKey {
        if let existing = loadFromKeychain() {
            return ADBKey(privateKey: existing)
        }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: keySizeBits,
            kSecAttrIsPermanent as String: true,
            kSecAttrApplicationTag as String: tag,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw ADBError.keyUnavailable(describe(error))
        }
        return ADBKey(privateKey: key)
    }

    private static func loadFromKeychain() -> SecKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag,
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let found = item else { return nil }
        return (found as! SecKey)
    }

    /// Signs an AUTH token. adb has no room for negotiation: it is RSA-2048 + SHA-1,
    /// which is exactly what the protocol specifies.
    func sign(_ token: Data) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(privateKey,
                                                   .rsaSignatureMessagePKCS1v15SHA1,
                                                   token as CFData,
                                                   &error) else {
            throw ADBError.signingFailed(describe(error))
        }
        return signature as Data
    }

    /// The `base64 + " " + user@host` blob for `ADB_AUTH_RSAPUBLICKEY`.
    func androidPublicKey() throws -> String {
        guard let publicKey = SecKeyCopyPublicKey(privateKey) else {
            throw ADBError.keyUnavailable("the key has no public half")
        }
        var error: Unmanaged<CFError>?
        guard let der = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            throw ADBError.keyUnavailable(describe(error))
        }
        let parts = try DER.rsaPublicKey(from: der)
        let blob = try AndroidRSAPublicKey.encode(modulus: parts.modulus, exponent: parts.exponent)
        return "\(blob) \(Self.userInfo)"
    }

    private func describe(_ error: Unmanaged<CFError>?) -> String {
        Self.describe(error)
    }

    private static func describe(_ error: Unmanaged<CFError>?) -> String {
        guard let error else { return "unknown Security framework error" }
        return (error.takeRetainedValue() as Error).localizedDescription
    }
}
