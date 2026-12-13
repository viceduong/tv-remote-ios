//
//  ClientIdentity.swift
//  TVRemote
//
//  The TLS identity the TV learns during pairing.
//
//  Pairing is not a login: the TV stores this certificate and later challenges us to prove we
//  hold its key. So the identity has to survive relaunches, which rules out the in-memory key
//  that is enough for the adb path — both halves go to the keychain, under their own tags:
//
//    * the RSA private key, permanent, so the TV recognises it on every launch;
//    * the self-signed certificate, so the key can be presented as a `SecIdentity` without
//      regenerating (and thus changing) it.
//
//  Like ADBKey, nothing is trusted by inspection. A stored key and a stored certificate can
//  both look right and belong to different keys, and the TV would reject every connection with
//  no explanation, so the pair is only accepted once the key has signed a probe that verifies
//  against the certificate's own public key.
//
//  That proof is also why a failure has to name *which* kind of failure it is. A key that will
//  not sign is a key to throw away: the TV only knows the certificate, so an identity we cannot
//  prove is no identity at all. But a keychain that is merely locked — a phone that has not been
//  unlocked since it booted — would be a terrible reason to forget a pairing, so an unavailable
//  keychain is reported and the stored identity is kept.
//
//  The identity is the keychain's job, not ours: iOS has no `SecIdentityCreate`
//  (`SecIdentityCreateWithCertificate` is macOS-only, and `SecPKCS12Import` wants a PKCS#12
//  that only an identity could produce), but a certificate whose public key matches a stored
//  private key *is* an identity, and `kSecClassIdentity` asks for that pairing. Both halves are
//  already stored, so the identity is found where the keychain made it.
//

import Foundation
import Network
import Security

enum IdentityError: LocalizedError, Equatable {
    case keychain(String)
    case signing(String)
    case certifying(String)
    case identityUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .keychain(let detail):
            return "Keychain: \(detail)"
        case .signing(let detail):
            return "Could not sign with the pairing key: \(detail)"
        case .certifying(let detail):
            return "Could not build the client certificate: \(detail)"
        case .identityUnavailable(let detail):
            return "Could not form a TLS identity: \(detail)"
        }
    }
}

/// The identity to use, and whether it is a new one.
///
/// A replacement is not a detail. The TV only knows the certificate it was paired with, so a new
/// key and certificate mean the TV does not recognise this iPhone any more and pairing is the
/// only way back — the caller has to say that rather than start a connection the TV will drop.
struct LoadedIdentity {
    let identity: ClientIdentity
    let wasReplaced: Bool
}

struct ClientIdentity {
    /// Common name of the certificate. The TV shows the client name from the pairing request
    /// rather than this, so the value only has to be stable and valid as a DNS label.
    static let commonName = "tvremote-ios"

    private static let keyTag = Data("dev.pi.tvremote.gtv.key".utf8)
    private static let certificateTag = Data("dev.pi.tvremote.gtv.cert".utf8)
    private static let keySizeBits = 2048
    /// A throwaway message, used to prove the stored key and certificate belong together.
    private static let probe = Data("tvremote-gtv-identity-probe".utf8)

    let identity: SecIdentity
    let certificate: SecCertificate
    let privateKey: SecKey
    /// The numbers pairing hashes. Read from the key, never guessed.
    let numbers: RSANumbers

    /// A `sec_identity_t` for `sec_protocol_options_set_local_identity`, or nil when the
    /// identity cannot be bridged (which would mean the certificate is not usable as one).
    var tlsIdentity: sec_identity_t? {
        sec_identity_create(identity)
    }

    /// The stored identity, created and paired with a fresh certificate only when what is
    /// there cannot be proven usable.
    ///
    /// `onNote` reports a replacement: a new identity means the TV no longer recognises this
    /// iPhone, so the user has to pair again, and that is worth saying rather than leaving it
    /// to look like a network fault.
    static func loadOrCreate(onNote: (@Sendable (String) -> Void)? = nil) throws -> LoadedIdentity {
        if let stored = load() {
            switch usability(of: stored) {
            case .usable:
                return LoadedIdentity(identity: stored, wasReplaced: false)
            case .unavailable(let detail):
                // Kept, not purged: the pairing is intact and only the keychain is shut.
                throw IdentityError.identityUnavailable(detail)
            case .broken:
                break
            }
        } else if case .unavailable(let detail) = usabilityOfStoredKey() {
            // `load()` comes back empty either because nothing is stored or because the keychain
            // would not hand it over. Ask the key itself before destroying anything.
            throw IdentityError.identityUnavailable(detail)
        }

        let replacing = hasStoredItems()
        if replacing {
            onNote?("The pairing identity stored on this iPhone could not be used, so it was replaced. Pair with the TV again to authorise the new one.")
            purge()
        }

        let created = try create()
        switch usability(of: created) {
        case .usable:
            return LoadedIdentity(identity: created, wasReplaced: replacing)
        case .unavailable(let detail):
            throw IdentityError.identityUnavailable(detail)
        case .broken:
            throw IdentityError.identityUnavailable("the new identity did not verify")
        }
    }

    /// Drops the identity, so the next pairing starts from a new key. Used when the TV has
    /// forgotten this client and the stored certificate is worthless.
    static func forget() {
        purge()
    }

    // MARK: - Creation

    private static func create() throws -> ClientIdentity {
        let key = try createKey()
        let publicKeyDER = try exportPublicKey(key)

        let der = try X509Certificate.makeSelfSigned(commonName: commonName,
                                                    publicKeyDER: publicKeyDER) { tbs in
            try sign(tbs, with: key)
        }
        guard let certificate = SecCertificateCreateWithData(kCFAllocatorDefault, der as CFData) else {
            throw IdentityError.certifying("the TV would not be able to read the encoding")
        }
        try store(certificate)

        // Read the identity back instead of assuming the store took. An identity that cannot be
        // found is one the TLS handshake cannot present, so the failure belongs here, where it
        // can be explained, rather than at connect time as a handshake the TV silently drops.
        guard let identity = storedIdentity(),
              let paired = copyCertificate(of: identity),
              let privateKey = copyPrivateKey(of: identity)
        else {
            throw IdentityError.identityUnavailable(
                "the keychain did not pair the new certificate with its private key")
        }
        // A paired identity carrying someone else's certificate would make the TV trust a key
        // this app cannot prove it holds, so the bytes have to be ours before they are used.
        let pairedDER = SecCertificateCopyData(paired) as Data
        guard pairedDER == der else {
            throw IdentityError.identityUnavailable(
                "the identity the keychain returned carries a different certificate")
        }
        return ClientIdentity(identity: identity,
                              certificate: paired,
                              privateKey: privateKey,
                              numbers: try X509Certificate.rsaNumbers(fromCertificateDER: pairedDER))
    }

    /// The private half, stored so the TV keeps recognising it across launches.
    private static func createKey() throws -> SecKey {
        // Nested inside kSecPrivateKeyAttrs for the same reason as ADBKey: top-level
        // attributes apply to the public half too, which puts both under one tag.
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: keySizeBits,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: keyTag,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ],
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            let reason = error.map { ($0.takeRetainedValue() as Error).localizedDescription }
            throw IdentityError.keychain(reason ?? "the key could not be generated")
        }
        return key
    }

    private static func exportPublicKey(_ key: SecKey) throws -> Data {
        guard let publicKey = SecKeyCopyPublicKey(key),
              let der = SecKeyCopyExternalRepresentation(publicKey, nil) else {
            throw IdentityError.keychain("the public key could not be exported")
        }
        return der as Data
    }

    private static func sign(_ message: Data, with key: SecKey) throws -> Data {
        do {
            return try RSASignature.sign(message, using: key)
        } catch RSASignatureError.unavailable(let detail) {
            throw IdentityError.identityUnavailable(detail)
        } catch {
            throw IdentityError.signing(error.localizedDescription)
        }
    }

    // MARK: - Storage

    /// The identity the keychain formed from the stored certificate and its private key.
    ///
    /// The label narrows the query to our own certificate rather than any identity on the
    /// device; what comes back is still only trusted after `isUsable` proves the halves match.
    private static func storedIdentity() -> SecIdentity? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecAttrLabel as String: commonName,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return (item as! SecIdentity)
    }

    private static func copyCertificate(of identity: SecIdentity) -> SecCertificate? {
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess else { return nil }
        return certificate
    }

    private static func copyPrivateKey(of identity: SecIdentity) -> SecKey? {
        var key: SecKey?
        guard SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess else { return nil }
        return key
    }

    /// Stores the certificate under the label `storedIdentity()` looks up.
    ///
    /// The label is cleared first, not only our own tag: an identity query is answered by label,
    /// so a certificate left behind by an earlier build would be the one the keychain pairs with
    /// the new key — and the TV would then be shown a certificate whose key this app cannot use.
    /// A store that fails is worth saying out loud, because the failure it causes later ("no
    /// identity") points nowhere near the real cause.
    private static func store(_ certificate: SecCertificate) throws {
        deleteCertificate()
        deleteCertificates(matching: [kSecAttrLabel as String: commonName])
        let query: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrApplicationTag as String: certificateTag,
            kSecAttrLabel as String: commonName,
            kSecValueRef as String: certificate,
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw IdentityError.keychain("the certificate could not be stored: \(describe(status))")
        }
    }

    /// The stored identity, with everything taken from it rather than looked up separately: the
    /// certificate it carries is the one the TV will see, and the key it carries is the one that
    /// has to match it.
    private static func load() -> ClientIdentity? {
        guard let identity = storedIdentity(),
              let certificate = copyCertificate(of: identity),
              let key = copyPrivateKey(of: identity),
              let numbers = try? X509Certificate.rsaNumbers(
                  fromCertificateDER: SecCertificateCopyData(certificate) as Data)
        else { return nil }
        return ClientIdentity(identity: identity,
                              certificate: certificate,
                              privateKey: key,
                              numbers: numbers)
    }

    private static func storedKey() -> SecKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: keyTag,
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return (item as! SecKey)
    }

    private static func storedCertificate() -> SecCertificate? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrApplicationTag as String: certificateTag,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return (item as! SecCertificate)
    }

    private static func hasStoredItems() -> Bool {
        storedKey() != nil || storedCertificate() != nil
    }

    private static func deleteCertificate() {
        deleteCertificates(matching: [kSecAttrApplicationTag as String: certificateTag])
    }

    private static func deleteCertificates(matching match: [String: Any]) {
        var query: [String: Any] = [kSecClass as String: kSecClassCertificate]
        query.merge(match) { _, new in new }
        SecItemDelete(query as CFDictionary)
    }

    /// The keychain's own words for a status, so a failure names something that can be looked up.
    private static func describe(_ status: OSStatus) -> String {
        let words = SecCopyErrorMessageString(status, nil) as String? ?? "no description"
        return "\(words) (\(status))"
    }

    private static func purge() {
        SecItemDelete([
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: keyTag,
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
        ] as CFDictionary)
        deleteCertificate()
    }

    // MARK: - Proof

    /// What the proof found. The middle case is the one that must not be mistaken for the last:
    /// a locked keychain is a reason to wait, a broken key a reason to start over.
    private enum Usability {
        case usable
        case unavailable(String)
        case broken
    }

    /// Whether the key and the certificate belong to each other and can actually be used.
    ///
    /// Signing a probe and verifying it against the certificate's own public key is the only
    /// check that covers both failure modes at once: a certificate for another key, and a
    /// "private" key that cannot sign (a public half stored under the same tag, which is what
    /// a careless attribute dictionary produces).
    private static func usability(of candidate: ClientIdentity) -> Usability {
        guard candidate.tlsIdentity != nil else { return .broken }
        let signature: Data
        do {
            signature = try RSASignature.sign(probe, using: candidate.privateKey)
        } catch RSASignatureError.unavailable(let detail) {
            return .unavailable(detail)
        } catch {
            return .broken
        }
        guard let publicKey = certifyingPublicKey(of: candidate.certificate) else { return .broken }
        return RSASignature.verify(signature, over: probe, using: publicKey) ? .usable : .broken
    }

    /// The same question asked of the key alone, for when no identity could be assembled.
    private static func usabilityOfStoredKey() -> Usability {
        guard let key = storedKey() else { return .broken }
        do {
            _ = try RSASignature.sign(probe, using: key)
            return .usable
        } catch RSASignatureError.unavailable(let detail) {
            return .unavailable(detail)
        } catch {
            return .broken
        }
    }

    /// The public key the certificate carries, rebuilt from its own bytes rather than from
    /// whatever key the keychain happens to associate with our tag.
    private static func certifyingPublicKey(of certificate: SecCertificate) -> SecKey? {
        let certDER = SecCertificateCopyData(certificate) as Data
        guard let numbers = try? X509Certificate.rsaNumbers(fromCertificateDER: certDER),
              let publicDER = try? publicKeyDER(from: numbers) else { return nil }
        return SecKeyCreateWithData(publicDER as CFData, [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ] as CFDictionary, nil)
    }

    /// The PKCS#1 public key for `SecKeyCreateWithData`, which wants the bare
    /// `{ modulus, exponent }` sequence.
    private static func publicKeyDER(from numbers: RSANumbers) throws -> Data {
        var exponent = numbers.exponent.bigEndian
        let exponentBytes = withUnsafeBytes(of: &exponent) { Data($0.drop { $0 == 0 }) }
        return DER.sequence([DER.integer(numbers.modulus), DER.integer(exponentBytes)])
    }


}
