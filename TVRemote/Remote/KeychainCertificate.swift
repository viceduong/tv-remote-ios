//
//  KeychainCertificate.swift
//  TVRemote
//
//  A certificate in the keychain, which is a different question than a key.
//
//  The private key is ours to name: it carries `kSecAttrApplicationTag`, so `storedKey()` can ask
//  for exactly it. A certificate has no tag to give it. Its attributes are its content — the
//  subject key ID and public key hash the keychain derives from the DER — plus a label, and
//  handing it a key attribute is not rejected as a bad argument: the keychain answers
//  `errSecNoSuchAttr` (-25303), "The specified attribute does not exist", which reads like a
//  missing field rather than a misused one.
//
//  So the label is the only handle here, and it is the one that matters: an identity query is
//  answered by label, which is how `storedIdentity()` finds the certificate paired with its key.
//

import Foundation
import Security

enum KeychainCertificate {
    /// Attributes that are ours to ask for, and the ones that must never appear here.
    ///
    /// A certificate add accepts the class, its own content-derived attributes and a label. The
    /// key attributes — the application tag the private key carries, the key type, the key class —
    /// belong to `kSecClassKey`, and putting one in this dictionary is the mistake this type
    /// exists to make impossible. `KeychainCertificateTests` pins the line.
    static func storeAttributes(_ certificate: SecCertificate, label: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: label,
            kSecValueRef as String: certificate,
        ]
    }

    /// What finds the certificate a previous run stored.
    static func matchAttributes(label: String, returningRef: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: label,
        ]
        if returningRef {
            query[kSecReturnRef as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
        }
        return query
    }

    /// Adds the certificate under `label`, replacing whatever that label already held.
    ///
    /// The label is cleared first rather than only checking for our own item: an identity query is
    /// answered by label, so a certificate left behind by an earlier build would be the one the
    /// keychain pairs with the new key, and the TV would then be shown a certificate whose key
    /// this app cannot use.
    ///
    /// Returns the keychain's answer instead of throwing, so the caller words it for the user and
    /// a test can assert which status came back rather than only that something went wrong.
    static func store(_ certificate: SecCertificate, label: String) -> OSStatus {
        delete(label: label)
        return SecItemAdd(storeAttributes(certificate, label: label) as CFDictionary, nil)
    }

    /// The certificate stored under `label`, or nil when there is none or it cannot be read.
    static func certificate(label: String) -> SecCertificate? {
        var item: CFTypeRef?
        let query = matchAttributes(label: label, returningRef: true) as CFDictionary
        guard SecItemCopyMatching(query, &item) == errSecSuccess,
              let item, CFGetTypeID(item) == SecCertificateGetTypeID()
        else { return nil }
        return (item as! SecCertificate)
    }

    static func delete(label: String) {
        SecItemDelete(matchAttributes(label: label, returningRef: false) as CFDictionary)
    }
}
