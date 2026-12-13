//
//  KeychainCertificateTests.swift
//  TVRemoteTests
//
//  The certificate half of the pairing identity, asked of a real keychain.
//
//  This exists because the mistake it pins is silent. Handing `kSecAttrApplicationTag` — the
//  handle that works for the private key — to a `kSecClassCertificate` add does not complain
//  about an unknown argument; the keychain answers `errSecNoSuchAttr` (-25303), the app reports
//  "the certificate could not be stored", throws the identity away, and every launch starts over.
//  Nothing above this layer can tell that from a keychain that is merely busy.
//

import Security
import XCTest
@testable import TVRemote

final class KeychainCertificateTests: XCTestCase {
    /// A label of its own, so the test never touches the identity the app has stored.
    private let label = "tvremote-ios-keychain-certificate-test"

    override func setUp() {
        super.setUp()
        KeychainCertificate.delete(label: label)
    }

    override func tearDown() {
        KeychainCertificate.delete(label: label)
        super.tearDown()
    }

    func testTheKeychainHoldsACertificateUnderItsLabelAndGivesItBack() throws {
        let certificate = try makeCertificate()

        let status = KeychainCertificate.store(certificate, label: label)
        if status == errSecMissingEntitlement {
            throw XCTSkip("this runner withholds keychain access: \(describe(status))")
        }
        XCTAssertEqual(status, errSecSuccess, describe(status))

        let stored = try XCTUnwrap(KeychainCertificate.certificate(label: label),
                                   "the keychain accepted the certificate but returns nothing for its label")
        XCTAssertEqual(SecCertificateCopyData(stored) as Data,
                       SecCertificateCopyData(certificate) as Data,
                       "the certificate under the label is not the one that was stored")
    }

    /// Storing twice has to replace, not duplicate: the label is what an identity query is
    /// answered by, so two certificates under it would make which one the TV sees a question.
    func testStoringAgainReplacesTheCertificateRatherThanAddingASecond() throws {
        let first = try makeCertificate()
        let second = try makeCertificate()
        guard KeychainCertificate.store(first, label: label) == errSecSuccess else {
            throw XCTSkip("this runner withholds keychain access")
        }

        XCTAssertEqual(KeychainCertificate.store(second, label: label), errSecSuccess)

        let stored = try XCTUnwrap(KeychainCertificate.certificate(label: label))
        XCTAssertEqual(SecCertificateCopyData(stored) as Data,
                       SecCertificateCopyData(second) as Data,
                       "the label still answers with the first certificate")
    }

    func testDeletingLeavesNothingUnderTheLabel() throws {
        guard KeychainCertificate.store(try makeCertificate(), label: label) == errSecSuccess else {
            throw XCTSkip("this runner withholds keychain access")
        }

        KeychainCertificate.delete(label: label)

        XCTAssertNil(KeychainCertificate.certificate(label: label))
    }

    // MARK: - Fixture

    /// A certificate shaped exactly like the app's: self-signed over a real 2048-bit RSA key,
    /// built by the same encoder and signer, so the bytes the keychain is asked to hold here are
    /// the bytes it will be asked to hold at launch.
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

    private func describe(_ status: OSStatus) -> String {
        let words = SecCopyErrorMessageString(status, nil) as String? ?? "no description"
        return "\(words) (\(status))"
    }
}
