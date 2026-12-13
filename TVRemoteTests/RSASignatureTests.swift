//
//  RSASignatureTests.swift
//  TVRemoteTests
//
//  The pairing identity is signed with the same path the certificate is, so a mistake here is
//  expensive in a way that hides: `SecKeyCreateSignature` answers `errSecParam (-50)` "RSAsign
//  wrong input data length" when a message is handed to the digest shape of the operation, the
//  identity then fails its own proof, and the TV forgets this iPhone on every launch. These
//  tests keep that shape mismatch from coming back.
//

import CryptoKit
import XCTest
@testable import TVRemote

final class RSASignatureTests: XCTestCase {

    /// A throwaway key. Not stored in the keychain: the point is the signing call, not storage.
    private func makeKey() throws -> SecKey {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
            kSecAttrIsPermanent as String: false,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw XCTSkip("no RSA key on this platform: \(String(describing: error))")
        }
        return key
    }

    func testAMessageSignsAndVerifies() throws {
        let key = try makeKey()
        let publicKey = try XCTUnwrap(SecKeyCopyPublicKey(key))
        let message = Data("tvremote-gtv-identity-probe".utf8)

        let signature = try RSASignature.sign(message, using: key)

        XCTAssertTrue(RSASignature.verify(signature, over: message, using: publicKey))
        XCTAssertFalse(RSASignature.verify(signature, over: message + Data([0]), using: publicKey),
                       "a changed message must not verify")
    }

    func testALongMessageSigns() throws {
        // The certificate's TBS is hundreds of bytes, not 28: if the helper ever moves back to the
        // digest shape, this is the call site that notices first.
        let key = try makeKey()
        let publicKey = try XCTUnwrap(SecKeyCopyPublicKey(key))
        let message = Data((0 ..< 700).map { UInt8($0 % 251) })

        let signature = try RSASignature.sign(message, using: key)

        XCTAssertTrue(RSASignature.verify(signature, over: message, using: publicKey))
    }

    func testTheFallbackShapeSignsTheSameBytesAsTheMessageShape() throws {
        // `RSASignature.sign` tries the message shape and falls back to the digest shape over
        // SHA-256. The fallback is only safe because PKCS#1 v1.5 signs the digest, not the
        // message, so both calls produce identical bytes — pinned here, because a future edit
        // that made the two paths diverge would be invisible until a device refused a
        // signature. Deliberately not asserted as "the digest shape rejects a message": on the
        // simulator it happily pads and signs any short input, and on the phone it answers
        // errSecParam (-50). The shapes' equivalence is the portable fact.
        let key = try makeKey()
        let publicKey = try XCTUnwrap(SecKeyCopyPublicKey(key))
        let message = Data("tvremote-gtv-identity-probe".utf8)

        let viaMessage = try XCTUnwrap(SecKeyCreateSignature(
            key, .rsaSignatureMessagePKCS1v15SHA256, message as CFData, nil))
        let viaDigest = try XCTUnwrap(SecKeyCreateSignature(
            key, .rsaSignatureDigestPKCS1v15SHA256, Data(SHA256.hash(data: message)) as CFData, nil))

        XCTAssertEqual(viaMessage as Data, viaDigest as Data)
        XCTAssertTrue(RSASignature.verify(viaDigest as Data, over: message, using: publicKey))
    }
}
