//
//  PeerCertificateTests.swift
//  TVRemoteTests
//
//  The TV's key, as pairing can only see it once.
//
//  Pairing proves that both ends hold the same code by hashing the two RSA public keys together.
//  Ours comes from the keychain; the TV's arrives exactly once, inside the certificate it presents
//  while the secure session opens. There is no request that asks the TV for its key afterwards, so
//  a handshake that completes without those bytes having been read is indistinguishable, at the
//  code screen, from one whose key was read and then lost.
//
//  That is the failure this covers: the session opened, the TV showed a code, and the app reported
//  "the TV's certificate never arrived". The capture used to depend on the peer-chain visitor,
//  which reported nothing on iOS 15.6.1 even though the connection was up and carrying pairing
//  messages. The verify block's `sec_trust_t` carries the same chain and is the direct route, so
//  what is pinned here is that a trust built from one certificate yields exactly that
//  certificate's DER, and that the DER still parses into the RSA numbers the digest consumes —
//  plus the account a miss will print, since both routes can come back empty for one reason that
//  has nothing to do with either: a resumed session carries no certificate.
//

import Network
import Security
import XCTest
@testable import TVRemote

final class PeerCertificateTests: XCTestCase {
    func testTheTrustsChainYieldsTheCertificateThePeerPresented() throws {
        let (certificate, _) = try makeCertificate()
        let trust = try makeTrust(for: certificate)

        let captured = try XCTUnwrap(PeerCertificate.leaf(from: trust))
        XCTAssertEqual(captured, SecCertificateCopyData(certificate) as Data)
    }

    func testTheCapturedBytesStillCarryTheNumbersPairingHashes() throws {
        let (certificate, key) = try makeCertificate()
        let trust = try makeTrust(for: certificate)
        let captured = try XCTUnwrap(PeerCertificate.leaf(from: trust))

        let publicKey = try XCTUnwrap(SecKeyCopyPublicKey(key))
        var error: Unmanaged<CFError>?
        let publicKeyDER = try XCTUnwrap(SecKeyCopyExternalRepresentation(publicKey, &error) as Data?)

        let fromCertificate = try X509Certificate.rsaNumbers(fromCertificateDER: captured)
        let fromPublicKey = try X509Certificate.rsaNumbers(fromPublicKeyDER: publicKeyDER)
        XCTAssertEqual(fromCertificate.modulus, fromPublicKey.modulus)
        XCTAssertEqual(fromCertificate.exponent, fromPublicKey.exponent)
    }

    /// A miss that says nothing useful is how the reader ended up hunting the network the last
    /// time, so the account names what was seen — and when nothing was seen at all it names the
    /// one cause that produces no certificate on a handshake that otherwise succeeds.
    func testTheAccountOfAMissNamesWhatWasSeenAndTheLikeliestCause() {
        let nothing = PeerCertificate.account(chainCount: 0, visited: false)
        XCTAssertTrue(nothing.contains("the trust held 0 certificates"), nothing)
        XCTAssertTrue(nothing.contains("the visitor offered nothing"), nothing)
        XCTAssertTrue(nothing.contains("resumed session"), nothing)
        XCTAssertFalse(nothing.contains("network"), nothing)

        let read = PeerCertificate.account(chainCount: 1, visited: true)
        XCTAssertTrue(read.contains("the trust held 1 certificate;" ), read)
        XCTAssertTrue(read.contains("the visitor offered a chain"), read)
        XCTAssertFalse(read.contains("resumed session"), read)
    }

    // MARK: - Fixtures

    /// A self-signed certificate and the private key that signed it, made the way `ClientIdentity`
    /// makes the iPhone's own: `RSASignature.sign` over the TBS bytes.
    private func makeCertificate() throws -> (SecCertificate, SecKey) {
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
        let der = try X509Certificate.makeSelfSigned(commonName: "atvremote-peer-certificate-test",
                                                     publicKeyDER: publicKeyDER) { tbs in
            try RSASignature.sign(tbs, using: key)
        }
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
        return (certificate, key)
    }

    /// The trust a verify block is handed: the TV's chain, with the TV as its own anchor because
    /// the certificate is self-signed and has no authority to chain to.
    private func makeTrust(for certificate: SecCertificate) throws -> SecTrust {
        var trust: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates([certificate] as CFArray,
                                                     SecPolicyCreateBasicX509(),
                                                     &trust),
                       errSecSuccess)
        let created = try XCTUnwrap(trust)
        SecTrustSetAnchorCertificates(created, [certificate] as CFArray)
        SecTrustSetAnchorCertificatesOnly(created, true)
        var error: CFError?
        XCTAssertTrue(SecTrustEvaluateWithError(created, &error),
                      "a self-signed certificate anchored to itself must evaluate: \(String(describing: error))")
        return created
    }
}
