//
//  KeychainCertificateTests.swift
//  TVRemoteTests
//
//  What a certificate add is allowed to say to the keychain.
//
//  This suite tests attribute dictionaries rather than the keychain itself, and that is a limit
//  worth naming: `TVRemoteTests` is a hostless unit-test bundle, so the `xctest` runner it lives
//  in carries no application-identifier entitlement and every keychain call comes back
//  `errSecMissingEntitlement` (-34018). A test that skipped there would read as coverage while
//  covering nothing. What can be proven here is the contract that actually broke.
//
//  The mistake this pins is silent at every layer above the keychain. `kSecAttrApplicationTag`
//  belongs to `kSecClassKey`; handing it to a `kSecClassCertificate` add is not rejected as a bad
//  argument, it comes back as `errSecNoSuchAttr` (-25303), "The specified attribute does not
//  exist". The app reported that as "the certificate could not be stored", threw the identity
//  away, and regenerated the key on the next launch — which is indistinguishable, from outside,
//  from a keychain that was merely busy.
//

import Security
import XCTest
@testable import TVRemote

final class KeychainCertificateTests: XCTestCase {
    private let label = "tvremote-ios-keychain-certificate-test"

    /// Attributes that describe a key, and therefore cannot describe a certificate.
    private let keyOnlyAttributes = [
        kSecAttrApplicationTag,
        kSecAttrKeyType,
        kSecAttrKeyClass,
        kSecAttrKeySizeInBits,
        kSecPrivateKeyAttrs,
        kSecPublicKeyAttrs,
    ]

    func testACertificateAddCarriesNoKeyOnlyAttribute() throws {
        let attributes = KeychainCertificate.storeAttributes(try makeCertificate(), label: label)

        for attribute in keyOnlyAttributes {
            XCTAssertNil(attributes[attribute as String],
                         "\(attribute) is a key attribute; the keychain answers errSecNoSuchAttr "
                            + "for it on a certificate add")
        }
    }

    func testTheAddIsACertificateWithALabelAndAValue() throws {
        let certificate = try makeCertificate()
        let attributes = KeychainCertificate.storeAttributes(certificate, label: label)

        XCTAssertEqual(attributes[kSecClass as String] as? String, kSecClassCertificate)
        XCTAssertEqual(attributes[kSecAttrLabel as String] as? String, label)
        let value = try XCTUnwrap(attributes[kSecValueRef as String] as? SecCertificate)
        XCTAssertTrue(CFEqual(value, certificate),
                      "the add must carry the certificate itself, not its bytes")
    }

    /// What a previous run stored is found by label: a certificate has no tag to look it up by,
    /// and the label is also what an identity query is answered by.
    func testTheLookupIsByLabelAndSaysWhatItWantsBack() {
        let lookup = KeychainCertificate.matchAttributes(label: label, returningRef: true)

        XCTAssertEqual(lookup[kSecClass as String] as? String, kSecClassCertificate)
        XCTAssertEqual(lookup[kSecAttrLabel as String] as? String, label)
        XCTAssertEqual(lookup[kSecReturnRef as String] as? Bool, true)
        XCTAssertEqual(lookup[kSecMatchLimit as String] as? String, kSecMatchLimitOne)
        for attribute in keyOnlyAttributes {
            XCTAssertNil(lookup[attribute as String], "\(attribute) does not belong in a lookup")
        }
    }

    /// A delete that names a value would never match, so it takes the label alone — the same
    /// query `store` runs before adding, which is what keeps one certificate under the label.
    func testTheDeleteMatchesTheLabelWithoutAskingForTheItemBack() {
        let deletion = KeychainCertificate.matchAttributes(label: label, returningRef: false)

        XCTAssertEqual(deletion[kSecClass as String] as? String, kSecClassCertificate)
        XCTAssertEqual(deletion[kSecAttrLabel as String] as? String, label)
        XCTAssertNil(deletion[kSecReturnRef as String])
        XCTAssertNil(deletion[kSecMatchLimit as String])
    }

    // MARK: - Fixture

    /// A certificate built by the same encoder and signer the app uses. Creating one touches no
    /// keychain — only storing it would — so this stays inside the hostless bundle.
    private func makeCertificate() throws -> SecCertificate {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
            kSecAttrIsPermanent as String: false,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw XCTSkip("no RSA key on this platform: \(String(describing: error))")
        }
        let publicKey = try XCTUnwrap(SecKeyCopyPublicKey(key))
        let publicKeyDER = try XCTUnwrap(SecKeyCopyExternalRepresentation(publicKey, &error) as Data?)
        let der = try X509Certificate.makeSelfSigned(commonName: ClientIdentity.commonName,
                                                     publicKeyDER: publicKeyDER) { tbs in
            try RSASignature.sign(tbs, using: key)
        }
        return try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
    }
}
