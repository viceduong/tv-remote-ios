//
//  X509Tests.swift
//  TVRemoteTests
//
//  The certificate is the hardest piece to check without a device: it is written by hand, it is
//  only ever read back by a TLS stack that reports failures as a single opaque error, and the
//  pairing secret depends on the exact integers inside the TV's own certificate. So these tests
//  round-trip through the reader, compare whole encodings against hand-checked DER, and parse a
//  certificate the real BRAVIA serves on port 6467.
//

import Security
import XCTest
@testable import TVRemote

final class X509Tests: XCTestCase {

    /// The certificate the BRAVIA actually serves on port 6467, captured live. Its subject packs
    /// the whole model string and device id into one CN, and it is self-signed with an empty
    /// signature — the link accepts it unconditionally and reads the pairing numbers out of it
    /// instead of verifying it. Note that the trailing `59eb1d013401201` is a 15-hex-character
    /// device id, not a MAC, so Wake-on-LAN still needs the address from adb or the user.
    private static let braviaCertificate = hexData(
        "30820213308201fca0030201020206014aa2cb5e68300d06092a864886f70d01"
        + "010b0500304b3149304706035504030c4061747672656d6f74652f535650344b"
        + "44545631355f50412f5356502d44545631352f42524156494120344b20323031"
        + "352f353965623164303133343031323031301e170d3134313233313137303030"
        + "305a170d3338303131393033313430375a304b3149304706035504030c406174"
        + "7672656d6f74652f535650344b44545631355f50412f5356502d44545631352f"
        + "42524156494120344b20323031352f3539656231643031333430313230313082"
        + "0122300d06092a864886f70d01010105000382010f003082010a0282010100f8"
        + "42a400307440c9b992f9ced077726cf3f7f4c860ecb27a87ad73d0d8e76a7a8a"
        + "2a25a2fe9b40fcd9ee514767265f80b3e4e449856cb5a9b2d8d5c11db3d1e14a"
        + "8d446c02a13f139319f692568f43ec8bd6785605d0ec13fc139ab41b0d5cd8bd"
        + "12ad2014cbf2f3cb06ab4c2a4055c54833c4440666612defc65b9dda5f27b1d6"
        + "dabc813ebc72cda71e816d65e89cf03c121f2cf8008cdb612bc9a066e9cf7240"
        + "5fbc65cb55941182cfc4155b10fa5e4bb4fba291772a6cb109417a7d94b44d22"
        + "455408ef15b48c521e1cb1376da2b9df1f735f4705a2f9fac3bfedd81306b4d1"
        + "54870e74c32952171fb333d0dba6e577ff92243543792218390f819df0c8dd02"
        + "03010001300d06092a864886f70d01010b050003020000"
    )

    // MARK: - Helpers

    /// The value of an INTEGER element, read the way a DER reader is supposed to: unsigned.
    private func integer(_ element: DERElement) -> Int {
        element.unsignedBytes.reduce(0) { $0 << 8 | Int($1) }
    }

    private func text(_ element: DERElement) -> String {
        String(decoding: element.body, as: UTF8.self)
    }

    // MARK: - DER writer

    func testLengthUsesTheShortestForm() {
        XCTAssertEqual(hexString(DER.length(0)), "00")
        XCTAssertEqual(hexString(DER.length(127)), "7f")
        // 128 is the first length that cannot be written in one byte.
        XCTAssertEqual(hexString(DER.length(128)), "8180")
        XCTAssertEqual(hexString(DER.length(300)), "82012c")
    }

    func testObjectIdentifierEncoding() {
        // 1.2 -> 1*40+2 = 42; then base-128 groups. sha256WithRSAEncryption is the one that
        // matters and its twelve bytes are worth pinning.
        XCTAssertEqual(hexString(DER.oid("2.5.4.3")), "0603550403")
        XCTAssertEqual(hexString(DER.oid("1.2.840.113549.1.1.11")), "06092a864886f70d01010b")
        XCTAssertEqual(hexString(DER.oid("1.2.840.113549.1.1.1")), "06092a864886f70d010101")
    }

    func testIntegerIsMinimalAndKeepsTheSignBitUnset() {
        // A positive integer whose top bit is set needs a 0x00 pad, otherwise a reader sees a
        // negative number and every modulus comparison fails.
        XCTAssertEqual(hexString(DER.integer(1000)), "020203e8")
        XCTAssertEqual(hexString(DER.integer(0)), "020100")
        XCTAssertEqual(hexString(DER.integer(hexData("c0ffee"))), "020400c0ffee")
        XCTAssertEqual(hexString(DER.integer(hexData("00c0ffee"))), "020400c0ffee")
        XCTAssertEqual(hexString(DER.integer(hexData("c0ffee1234"))), "020600c0ffee1234")
    }

    func testTimeSwitchesFromUTCTimeToGeneralizedTimeAt2050() {
        // UTCTime is two-digit years and only unambiguous below 2050, so anything later must be
        // written as GeneralizedTime or it reads as 1950-something.
        let epoch = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(hexString(DER.time(epoch)), "170d3730303130313030303030305a")

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let later = calendar.date(from: DateComponents(year: 2051, month: 3, day: 4,
                                                      hour: 5, minute: 6, second: 7))!
        XCTAssertEqual(hexString(DER.time(later)), "180f32303531303330343035303630375a")
    }

    func testBitStringPrefixesTheUnusedBitCount() {
        XCTAssertEqual(hexString(DER.bitString(hexData("abcd"))), "030300abcd")
    }

    // MARK: - DER reader

    func testReaderWalksNestedElements() throws {
        let encoded = DER.sequence([DER.integer(1), DER.sequence([DER.utf8String("hi")])])
        let root = try DERElement.first(encoded)
        XCTAssertEqual(root.tag, DERTag.sequence)
        XCTAssertEqual(root.children.count, 2)
        XCTAssertEqual(integer(root.children[0]), 1)
        XCTAssertEqual(text(root.children[1].children[0]), "hi")
    }

    func testReaderStripsTheIntegerPad() throws {
        let root = try DERElement.first(DER.integer(hexData("00c0ffee")))
        XCTAssertEqual(hexString(root.unsignedBytes), "c0ffee")
    }

    func testReaderRejectsATruncatedElement() {
        // A length that runs past the buffer must throw, not return a short body: a short
        // modulus would produce a digest the TV rejects with no explanation.
        XCTAssertThrowsError(try DERElement.first(hexData("3005020101")))
    }

    // MARK: - Certificate construction

    func testSelfSignedCertificateRoundTripsThroughTheReader() throws {
        let modulus = hexData("c0ffee1234")
        let publicKey = DER.sequence([DER.integer(modulus), DER.integer(65537)])
        let notBefore = Date(timeIntervalSince1970: 0)

        let certificate = try X509Certificate.makeSelfSigned(
            commonName: "tvremote-ios",
            publicKeyDER: publicKey,
            notBefore: notBefore,
            notAfter: notBefore.addingTimeInterval(60),
            sign: { tbs in
                // Stand-in for RSA: the reader never verifies, it only reads the shape.
                XCTAssertFalse(tbs.isEmpty)
                return hexData("deadbeef")
            }
        )

        let root = try DERElement.first(certificate)
        XCTAssertEqual(root.tag, DERTag.sequence)
        XCTAssertEqual(root.children.count, 3, "TBSCertificate, signatureAlgorithm, signatureValue")

        let tbs = root.children[0]
        let expected: [UInt8] = [
            DERTag.context(0, constructed: true),  // explicit v3 version
            DERTag.integer,                       // serialNumber
            DERTag.sequence,                      // signature algorithm
            DERTag.sequence,                      // issuer
            DERTag.sequence,                      // validity
            DERTag.sequence,                      // subject
            DERTag.sequence,                      // subjectPublicKeyInfo
            DERTag.context(3, constructed: true), // extensions
        ]
        XCTAssertEqual(tbs.children.map(\.tag), expected)
        XCTAssertEqual(integer(tbs.children[0].children[0]), 2, "v3 is version 2")
        XCTAssertEqual(integer(tbs.children[1]), X509Certificate.serialNumber)
        // Issuer and subject are the same Name, which is what makes it self-signed.
        XCTAssertEqual(tbs.children[3], tbs.children[5])
        // The signature is carried verbatim in a BIT STRING with no unused bits.
        XCTAssertEqual(hexString(root.children[2].body), "00deadbeef")
    }

    /// The only test here that asks the question the phone actually asks at launch: are these
    /// bytes a certificate? The reader in `X509.swift` is forgiving by design and the hand-checked
    /// encodings only cover the writer's arithmetic, so a well-formed-looking but unparseable
    /// certificate passed everything else. A fifteen-byte UTCTime — six format placeholders fed
    /// five arguments — did exactly that, and `SecCertificateCreateWithData` answered nil, which
    /// surfaced as "the TV would not be able to read the encoding" and left the app with no
    /// identity to present.
    func testTheSecurityFrameworkAcceptsTheCertificateItBuilds() throws {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
            kSecAttrIsPermanent as String: false,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw XCTSkip("no RSA key on this platform: \(String(describing: error))")
        }
        // `SecKeyCreateRandomKey` returns a private key, and exporting that yields a PKCS#1
        // RSAPrivateKey whose second field is the modulus, not the exponent. Exporting the
        // public half is what `ClientIdentity.exportPublicKey` does, and it is the difference
        // between a certificate the TV can verify and one carrying the private key's shape.
        let publicKey = try XCTUnwrap(SecKeyCopyPublicKey(key))
        let publicKeyDER = try XCTUnwrap(SecKeyCopyExternalRepresentation(publicKey, &error) as Data?)

        let certificate = try X509Certificate.makeSelfSigned(
            commonName: "tvremote-ios",
            publicKeyDER: publicKeyDER,
            sign: { try RSASignature.sign($0, using: key) }
        )

        // Security's parser is the only authority that matters here, and it answers with nil
        // rather than a reason — so the failure carries the DER itself, which is what makes a
        // rejection diagnosable from a CI log instead of from a round trip.
        let parsed = SecCertificateCreateWithData(nil, certificate as CFData)
        XCTAssertNotNil(parsed, "Security refused the certificate the app writes: \(hexString(certificate))")

        // The numbers read back out of it must be the key's own. A 2048-bit modulus has its top
        // bit set, so this exercises the sign-bit pad on a real key rather than a stub.
        let fromCertificate = try X509Certificate.rsaNumbers(fromCertificateDER: certificate)
        let fromKey = try X509Certificate.rsaNumbers(fromPublicKeyDER: publicKeyDER)
        XCTAssertEqual(fromCertificate.modulus, fromKey.modulus,
                       "the certificate carries a different modulus than the key that signed it")
        XCTAssertEqual(fromCertificate.exponent, fromKey.exponent,
                       "the certificate carries a different exponent than the key that signed it")
    }

    func testCertificateRefusesAnEmptyCommonName() {
        XCTAssertThrowsError(try X509Certificate.makeSelfSigned(
            commonName: "", publicKeyDER: Data(), sign: { _ in Data() }
        ))
    }

    func testCertificateCarriesTheKeysNumbers() throws {
        // The modulus deliberately has its top bit set, so the DER writer pads it and the reader
        // has to strip the pad again: this is the exact path the pairing digest depends on.
        let modulus = hexData("c0ffee1234")
        let publicKey = DER.sequence([DER.integer(modulus), DER.integer(65537)])
        let certificate = try X509Certificate.makeSelfSigned(
            commonName: "tvremote-ios", publicKeyDER: publicKey, sign: { _ in Data([1]) }
        )

        let numbers = try X509Certificate.rsaNumbers(fromCertificateDER: certificate)
        XCTAssertEqual(hexString(numbers.minimalModulus), "c0ffee1234")
        XCTAssertEqual(numbers.exponent, 65537)
    }

    func testPublicKeyParserRejectsAnOversizedExponent() {
        let key = DER.sequence([DER.integer(hexData("c0ffee")), DER.integer(hexData("0100000001"))])
        XCTAssertThrowsError(try X509Certificate.rsaNumbers(fromPublicKeyDER: key)) {
            XCTAssertEqual($0 as? X509Error, .unsupported("exponent is wider than 32 bits"))
        }
    }

    func testPublicKeyParserRejectsANonKey() {
        XCTAssertThrowsError(try X509Certificate.rsaNumbers(fromPublicKeyDER: DER.integer(1)))
    }

    // MARK: - A real certificate

    func testParsingTheBraviasCertificateYieldsItsPairingNumbers() throws {
        // If this fails, pairing fails with a digest the TV rejects and no explanation, so the
        // numbers are checked against what OpenSSL reads from the same bytes.
        let numbers = try X509Certificate.rsaNumbers(fromCertificateDER: Self.braviaCertificate)

        XCTAssertEqual(numbers.modulus.count, 256, "2048-bit key")
        XCTAssertEqual(numbers.exponent, 65537)
        // The DER integer carries a 0x00 pad because the top bit is set; it must be stripped or
        // the digest changes.
        XCTAssertEqual(hexString(numbers.minimalModulus.prefix(8)), "f842a400307440c9")
        XCTAssertEqual(numbers.minimalModulus.first, 0xF8)
    }

    func testTheBraviasCertificateSurvivesTheShapeBasedSearch() throws {
        // The SPKI is located by shape, not by index, because a v3 TBSCertificate may carry
        // [1] issuerUniqueID and [3] extensions that shift any fixed index. This certificate has
        // no extensions at all, which is the other half of the range the search must handle.
        let root = try DERElement.first(Self.braviaCertificate)
        XCTAssertEqual(root.children.count, 3)
        let tbs = root.children[0]
        XCTAssertEqual(tbs.children.map(\.tag).prefix(3), [0xA0, DERTag.integer, DERTag.sequence])
        // Issuer and subject are byte-identical, which is what makes it self-signed.
        XCTAssertEqual(tbs.children[3], tbs.children[5])
    }
}
