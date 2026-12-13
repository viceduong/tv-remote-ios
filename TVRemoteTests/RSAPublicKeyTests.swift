//
//  RSAPublicKeyTests.swift
//  TVRemoteTests
//
//  The one piece of this app that is arithmetic rather than plumbing: the 524-byte
//  `RSAPublicKey` blob adbd wants in `ADB_AUTH_RSAPUBLICKEY`.
//
//  adbd never validates `n0inv` or `rr` (they exist only to speed up signature checking),
//  so a wrong value would not fail loudly on the TV — it would simply not work. That makes
//  an independent oracle the only way to be sure, so the expected blob below was produced
//  by a separate implementation (Python integers, no shared code with this app):
//
//      n        = a fixed 2048-bit RSA modulus
//      n0inv    = -n^-1 mod 2^32
//      rr       = 2^4096 mod n
//      blob     = u32(64) ‖ u32(n0inv) ‖ n (little-endian) ‖ rr (64 little-endian u32) ‖ u32(65537)
//
//  A full 2048-bit key is used rather than a toy number because the limb ordering and the
//  4096 doublings in `rSquaredModN` only get exercised at that size.
//

import XCTest
@testable import TVRemote

final class RSAPublicKeyTests: XCTestCase {

    /// A real RSA-2048 modulus, big-endian.
    private static let modulusHex = "bd945ff823f22e68f4d2deef486d534d5779386e23e1f0c12fe63ee748cfd2392a44321276e8cacf9d50c3f0726a81e9d91a794d6a62f913577cdbdf202cb60347454a931f45656727edf9f1cbc3611f73437b3cc86b51cb8c408522632556c134cc541c559aed1e9f2e76b1bcdffe9b432fcb22b29610d8ab3da51e02e9c6d18d58bd5b5e3d9ecab5caac88abc4f6e00fc59a39e617f5b79ff7b7527b08847e7537872c5d85663b2fe362e9bb5f458318b88b0942a1d34a41e4b74bd2c8585c0d046afe43e473d4f524961e668c0c314698cf8bb42b19cd7b29339f1367a1df61b98e97d6daf59e999d5e0cbba3ea9b4bdef0b450e04cacab41f639228390b5"

    /// `-1 / n[0] mod 2^32` for the modulus above, as a golden pair.
    private static let n0invHex = "91ab2263"

    /// The oracle: what `adb_auth_client` reads off the wire.
    private static let expectedBase64 =
        "QAAAAGMiq5G1kIMiOfZBq6xM4FC08N5Lm+qjuwxenZme9drWl465Yd+hZxOfMyl7zRkrtIvPmEYxDIxmHpYk9dRz5EP+agQNXFjI0ku35EFK06FCCYu4GINFX7vpYuMvO2aFXSyHN3V+hAh7Urf3n7f1F+Y5msUP4PbEq4isyrXKnj1eW71YjdHG6QIepT2r2BCWsiLLL0Ob/t+8sXYunx7tmlUcVMw0wVYlYyKFQIzLUWvIPHtDcx9hw8vx+e0nZ2VFH5NKRUcDtiwg39t8VxP5YmpNeRrZ6YFqcvDDUJ3Pyuh2EjJEKjnSz0jnPuYvwfDhI244eVdNU21I797S9Ggu8iP4X5S9tSWHIOgaGMkM7hRAtPazBNbzXqSGz7mUbmpoCP+0wpGIlw/RBb1/zNtXntccjJYPivh/ix+lxVL8l9kxlyToJAU3eJT54n0s7bldAus961hXSVGWvh8HYP1ClcfQo8vkhVXRH5qjTOrYWpmI43FVDIr2ghHXFcKuO0XR73cxt7I9KhJlOb+2bNDRDS4SZpQD3dHbzLWnh6jIFSJk6p2ooe4kSx1r2Fi+QSHPFK8UaH7Z+lhtc9rvX5aqR1seBunqV7oJUQ3W9CASZRKzmJKemCSy/G62aAXUrZzleHUKUnEEmTw1HhKl6kZsxXZM79lllb8+nv0HthmzcwV0rSbSJQEAAQA="

    private var modulus: Data { hexData(Self.modulusHex) }

    func testBlobMatchesIndependentImplementation() throws {
        let encoded = try AndroidRSAPublicKey.encode(modulus: modulus, exponent: 65537)
        XCTAssertEqual(encoded, Self.expectedBase64)
    }

    func testBlobIsTheStructAdbdParses() throws {
        let encoded = try AndroidRSAPublicKey.encode(modulus: modulus, exponent: 65537)
        let blob = try XCTUnwrap(Data(base64Encoded: encoded))

        // 4 (words) + 4 (n0inv) + 256 (modulus) + 256 (rr) + 4 (exponent)
        XCTAssertEqual(blob.count, 524)
        XCTAssertEqual(blob.uint32LE(at: 0), 64, "modulus_size_words")
        // n0inv = 0x91ab2263, written little-endian.
        XCTAssertEqual(hexString(blob.subdata(in: 4 ..< 8)), "6322ab91")
        // The modulus field is little-endian, so reversing it must give the big-endian input.
        XCTAssertEqual(Data(blob.subdata(in: 8 ..< 264).reversed()), modulus)
        XCTAssertEqual(blob.uint32LE(at: 520), 65537, "public exponent trails the blob")
    }

    func testLimbsAreLeastSignificantFirst() {
        let limbs = AndroidRSAPublicKey.limbs(fromBigEndian: modulus)
        XCTAssertEqual(limbs.count, 64)
        // Highest limb holds the first four big-endian bytes, lowest holds the last four.
        XCTAssertEqual(limbs[63], 0xbd94_5ff8)
        XCTAssertEqual(limbs[0], 0x2283_90b5)
    }

    /// `n0inv * n0` must be `-1 mod 2^32`, which is the definition and the only property that
    /// matters: any 32-bit inverse failing this is wrong.
    func testN0InvIsAModularInverse() {
        let n0 = AndroidRSAPublicKey.limbs(fromBigEndian: modulus)[0]
        let inverse = AndroidRSAPublicKey.n0inv(n0)
        XCTAssertEqual(String(format: "%08x", inverse), Self.n0invHex)
        XCTAssertEqual(inverse &* n0, UInt32.max)
    }

    func testRejectsKeysThatAreNot2048Bits() {
        XCTAssertThrowsError(try AndroidRSAPublicKey.encode(modulus: Data(repeating: 1, count: 128),
                                                            exponent: 3)) { error in
            guard let adbError = error as? ADBError,
                  case .keyUnavailable(let detail) = adbError else {
                return XCTFail("expected .keyUnavailable, got \(error)")
            }
            XCTAssertTrue(detail.contains("1024"), detail)
        }
    }

    // MARK: - DER

    /// `SecKeyCopyExternalRepresentation` returns exactly this shape, so the parser is only
    /// ever asked to read a SEQUENCE of two INTEGERs — including the 0x00 pad DER inserts
    /// when the modulus' top bit is set.
    func testParsesDERPublicKey() throws {
        let der = derSequence([
            derInteger(modulus),
            derInteger(hexData("010001")),
        ])
        let parts = try AndroidRSAPublicKey.publicKey(fromDER: der)
        XCTAssertEqual(parts.modulus, modulus)
        XCTAssertEqual(parts.exponent, 65537)
    }

    func testDERRejectsAKeyThatIsTooLarge() {
        let tooBig = Data(repeating: 0xFF, count: 300)
        let der = derSequence([derInteger(tooBig), derInteger(hexData("010001"))])
        XCTAssertThrowsError(try AndroidRSAPublicKey.publicKey(fromDER: der))
    }

    private func derSequence(_ fields: [Data]) -> Data {
        var body = Data()
        for field in fields { body.append(field) }
        var out = Data([0x30])
        out.append(derLength(body.count))
        out.append(body)
        return out
    }

    private func derInteger(_ bytes: Data) -> Data {
        var body = bytes
        if let first = body.first, first & 0x80 != 0 {
            body.insert(0, at: 0)   // DER keeps integers positive with a leading zero byte
        }
        var out = Data([0x02])
        out.append(derLength(body.count))
        out.append(body)
        return out
    }

    private func derLength(_ count: Int) -> Data {
        if count < 0x80 { return Data([UInt8(count)]) }
        if count <= 0xFF { return Data([0x81, UInt8(count)]) }
        return Data([0x82, UInt8((count >> 8) & 0xFF), UInt8(count & 0xFF)])
    }
}
