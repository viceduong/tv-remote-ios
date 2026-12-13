//
//  ADBKey.swift
//  TVRemote
//
//  The identity this iPhone presents to the TV. adb auth is a 20-byte challenge signed with
//  PKCS#1 v1.5 / SHA-1; the first connect sends a signature, and if the TV does not know the
//  key yet it asks for the public key and pops up an on-screen prompt.
//
//  The key lives in the keychain (the TV remembers it in /data/misc/adb/adb_keys after the
//  first approval), so pairing is a one-time step per TV.
//
//  Storing a key correctly is not the same as loading a key that can be used, so nothing here
//  trusts a stored key by inspection: a key is only accepted once it has produced an adb
//  signature. A keychain holding a *public* half under the app's tag looks perfect and cannot
//  sign, and that failure surfaces inside the handshake, where it reads like a network fault.
//

import CryptoKit
import Foundation
import Security

struct ADBKey {
    /// Keychain application tag. Change it to make the app look like a new host to the TV.
    private static let tag = Data("dev.pi.tvremote.adb.key".utf8)
    /// Shown in the TV's approval dialog as the requesting computer.
    private static let userInfo = "tvremote@ios"
    private static let keySizeBits = 2048
    /// A throwaway challenge, the length of a real AUTH token, used to prove a key signs.
    private static let probe = Data("tvremote-adb-probe!!".utf8)

    let privateKey: SecKey

    /// The identity this app presents to the TV, created and stored when the keychain has
    /// nothing usable.
    ///
    /// `onNote` is called when a stored key had to be replaced, or could not be read back:
    /// both mean the TV will ask for approval again, which is worth saying out loud instead
    /// of letting it look like a random dialog.
    static func loadOrCreate(onNote: (@Sendable (String) -> Void)? = nil) throws -> ADBKey {
        let stored = storedKeys()
        if let usable = stored.first(where: { canSign($0) }) {
            discardPublicHalves()
            return ADBKey(privateKey: usable)
        }
        if !stored.isEmpty {
            onNote?("The adb key stored on this iPhone could not sign a challenge, so it was replaced. The TV will ask you to approve the new one.")
            purge()
        }

        let created = try create()
        _ = try proveSigning(created)
        discardPublicHalves()
        if storedKeys().first(where: { canSign($0) }) == nil {
            // This session works — the key is in memory — but the next launch would quietly
            // make a new one and ask the TV for approval again.
            onNote?("The new adb key could not be read back from the keychain, so pairing may be asked for again after the app restarts.")
        }
        return ADBKey(privateKey: created)
    }

    /// Creates and stores a 2048-bit RSA key, keeping the private half under the app's tag.
    ///
    /// The key attributes are nested inside `kSecPrivateKeyAttrs` on purpose: the top-level
    /// dictionary is merged into the public attributes as well, so a top-level
    /// `kSecAttrApplicationTag` with `kSecAttrIsPermanent` stores *both* halves under one tag
    /// and a tag-only query can then hand back the public half — a key that exists, looks
    /// right, and cannot sign.
    private static func create() throws -> SecKey {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: keySizeBits,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: tag,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ],
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw ADBError.keyUnavailable(describeSecurityError(error))
        }
        return key
    }

    /// The keychain items carrying the app's tag, private half first, at most one of each
    /// class.
    ///
    /// Both classes are asked for by name rather than getting everything under the tag in one
    /// `kSecMatchLimitAll` query, because the only thing that matters about the result is
    /// which one can sign, and ordering the query is more honest than sorting a mixed array
    /// of CoreFoundation objects afterwards.
    private static func storedKeys() -> [SecKey] {
        var found: [SecKey] = []
        for keyClass in [kSecAttrKeyClassPrivate, kSecAttrKeyClassPublic] {
            let query: [String: Any] = [
                kSecClass as String: kSecClassKey,
                kSecAttrApplicationTag as String: tag,
                kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                kSecAttrKeyClass as String: keyClass,
                kSecReturnRef as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            var item: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
                  let stored = item else { continue }
            found.append(stored as! SecKey)
        }
        return found
    }

    /// Deletes a public half stored under the app's tag, which a tag-only query could return
    /// in place of the private key. Best effort: if it survives, the key is still chosen by
    /// whether it signs, never by the order the keychain happens to list items in.
    private static func discardPublicHalves() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// Deletes every keychain item carrying the app's tag, public half included.
    private static func purge() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag,
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// Whether a key can produce an adb signature — the only test of a key that matters here.
    private static func canSign(_ key: SecKey) -> Bool {
        (try? sign(probe, with: key)) != nil
    }

    /// Proves a freshly created key signs before it is used, so a failure names the key.
    private static func proveSigning(_ key: SecKey) throws -> SecKey {
        _ = try sign(probe, with: key)
        return key
    }

    /// Signs an AUTH token. adb has no room to negotiate: RSA-2048, PKCS#1 v1.5, SHA-1, which
    /// is exactly what adbd verifies.
    func sign(_ token: Data) throws -> Data {
        try Self.sign(token, with: privateKey)
    }

    /// The framework offers two shapes of the same signature, and a key that refuses one can
    /// take the other: the message form hashes inside the key operation, the digest form takes
    /// a SHA-1 computed here. Both emit the same bytes — PKCS#1 padding around
    /// `DigestInfo(SHA-1, H(token))` — so the second attempt costs a millisecond and nothing else.
    private static func sign(_ token: Data, with key: SecKey) throws -> Data {
        var messageError: Unmanaged<CFError>?
        if let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA1,
                                                 token as CFData, &messageError) {
            return signature as Data
        }
        let messageFailure = describeSecurityError(messageError)

        var digestError: Unmanaged<CFError>?
        if let signature = SecKeyCreateSignature(key, .rsaSignatureDigestPKCS1v15SHA1,
                                                 sha1(token) as CFData, &digestError) {
            return signature as Data
        }
        throw ADBError.signingFailed(
            "\(report(key)) would not sign the challenge. Message form: \(messageFailure) Digest form: \(describeSecurityError(digestError))")
    }

    private static func sha1(_ data: Data) -> Data {
        Data(Insecure.SHA1.hash(data: data))
    }

    /// The `AUTH arg0=3` field: `base64(blob) + " " + user@host`, as `adb` sends it.
    ///
    /// adbd forwards this whole string to SystemServer, which parses the base64 and prints the
    /// rest in the approval dialog — so the user@host half is what lets a human tell this phone
    /// apart from the PC that already paired. The terminator is `ADBDevice`'s business, because
    /// it is a property of the packet rather than of the key.
    func publicKeyField() throws -> String {
        guard let publicKey = SecKeyCopyPublicKey(privateKey) else {
            throw ADBError.keyUnavailable("the key has no public half")
        }
        var error: Unmanaged<CFError>?
        guard let der = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            throw ADBError.keyUnavailable(describeSecurityError(error))
        }
        let parts = try AndroidRSAPublicKey.publicKey(fromDER: der)
        let blob = try AndroidRSAPublicKey.encode(modulus: parts.modulus, exponent: parts.exponent)
        return "\(blob) \(Self.userInfo)"
    }

    /// One line about the key's shape — never its material — so a failure report distinguishes
    /// a public half from a private key the platform will not sign with.
    private static func report(_ key: SecKey) -> String {
        let attributes = (SecKeyCopyAttributes(key) as? [String: Any]) ?? [:]
        let bits = (attributes[kSecAttrKeySizeInBits as String] as? Int).map { "\($0)-bit" }
            ?? "size unknown,"
        let keyClass = attributes[kSecAttrKeyClass as String].map { String(describing: $0) }
            ?? "class unknown"
        let signing = (attributes[kSecAttrCanSign as String] as? Bool)
            .map { $0 ? "can sign" : "cannot sign" } ?? "signing not reported"
        return "\(bits) RSA key, class \(keyClass), \(signing),"
    }
}

/// The Security framework's own words for a `CFError`, which is where "algorithm not supported
/// by the key" comes from. File scope so the load and sign paths describe failures identically.
private func describeSecurityError(_ error: Unmanaged<CFError>?) -> String {
    guard let error else { return "unknown Security framework error" }
    return (error.takeRetainedValue() as Error).localizedDescription
}
