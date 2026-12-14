//
//  PairingTests.swift
//  TVRemoteTests
//
//  The pairing handshake fails in ways that cost the user something real: the BRAVIA starts
//  delaying pairing connections after five wrong codes, and each wrong code counts. So the
//  digest is checked locally before anything is sent, and these tests pin both the digest and
//  the exact envelope bytes the TV expects.
//

import XCTest
@testable import TVRemote

final class PairingTests: XCTestCase {

    // MARK: - Code entry

    func testCodeIsNormalisedFromWhatTheScreenShows() {
        // People type what they see: lowercase, maybe a space or a hyphen from the display.
        XCTAssertEqual(PairingCode("ab-12 34")?.text, "AB1234")
        XCTAssertEqual(PairingCode("8B34AB")?.text, "8B34AB")
    }

    func testAnythingOtherThanSixHexDigitsIsRejectedBeforeItReachesTheTV() {
        XCTAssertNil(PairingCode("12345"))
        XCTAssertNil(PairingCode("1234567"))
        XCTAssertNil(PairingCode("12345G"))
        XCTAssertNil(PairingCode(""))
    }

    func testTheCodeSplitsIntoItsCheckByteAndTail() throws {
        let code = try XCTUnwrap(PairingCode("AB1234"))
        XCTAssertEqual(code.checkByte, 0xAB)
        // Only the last four characters are hashed, and as the value they name rather than as
        // four characters of text: the reference client feeds the digest `bytes.fromhex("1234")`.
        XCTAssertEqual(hexString(code.tail), "1234")
        XCTAssertEqual(code.tail.count, 2)
    }

    // MARK: - Secret

    /// The oracle is the reference implementation's own arithmetic: SHA-256 over the four
    /// integers, each written as the minimal big-endian byte string, then the two bytes the
    /// code's last four characters name. The expected digest below was produced by an
    /// independent SHA-256 (Python's hashlib) over the same concatenation — the concatenation
    /// the reference client builds, `bytes.fromhex(pairing_code[2:])` included — so a change to
    /// `PairingSecret.digest` cannot agree with it by construction the way a self-generated
    /// constant would. (The constant this replaces was computed over the code's four ASCII
    /// characters, so it agreed with the bug and passed while pairing rejected every code.)
    func testDigestMatchesTheReferenceComputation() throws {
        let client = RSANumbers(modulus: hexData("c0ffee1234"), exponent: 65537)
        let server = RSANumbers(modulus: hexData("deadbeef5678"), exponent: 65537)
        let code = try XCTUnwrap(PairingCode("8B34AB"))

        let digest = PairingSecret.digest(code: code, client: client, server: server)
        XCTAssertEqual(hexString(digest), "8b77449cd13f788775617b5383183491b796e2487892ac0c0ecb2be3945815b7")
        // The code's first two digits have to be the digest's first byte, which is why the code
        // above is `8B`, not something chosen by hand: the user reads it off the TV, and the TV
        // picked it by computing this same digest.
        XCTAssertEqual(code.checkByte, digest.first)
        XCTAssertNoThrow(try PairingSecret.verifiedDigest(code: code, client: client, server: server))
    }

    func testTheWrongFirstTwoDigitsIsACodeMismatch() throws {
        let client = RSANumbers(modulus: hexData("c0ffee1234"), exponent: 65537)
        let server = RSANumbers(modulus: hexData("deadbeef5678"), exponent: 65537)
        // Same tail as the test above, so the digest is unchanged and only the check byte
        // differs. That is exactly the shape of a user typing the tail right and the first two
        // digits wrong, and it must be caught here rather than spent on a TV attempt.
        let wrongCheck = try XCTUnwrap(PairingCode("AB34AB"))
        XCTAssertThrowsError(try PairingSecret.verifiedDigest(code: wrongCheck, client: client, server: server)) {
            XCTAssertEqual($0 as? PairingError, .codeMismatch)
        }
    }

    func testModuliAndExponentsAreHashedWithoutLeadingZeros() {
        // A DER INTEGER whose top bit is set carries a 0x00 pad byte. Hashing that pad would
        // change the digest, so it is stripped everywhere.
        let padded = RSANumbers(modulus: hexData("00c0ffee1234"), exponent: 65537)
        XCTAssertEqual(hexString(padded.minimalModulus), "c0ffee1234")
        XCTAssertEqual(hexString(padded.minimalExponent), "010001")
    }

    // MARK: - Outgoing envelopes

    func testRequestMatchesTheReferenceBytes() {
        XCTAssertEqual(
            hexString(PairingMessage.request(serviceName: "atvremote", clientName: "tvremote-ios")),
            "080210c80152190a0961747672656d6f7465120c747672656d6f74652d696f73"
        )
    }

    func testOptionsOfferInputWithSixHexSymbols() {
        // The TV must be told which encodings this client can render and how long a code it can
        // display; six hexadecimal symbols is the only shape the app supports.
        XCTAssertEqual(hexString(PairingMessage.options()), "080210c801a201080a04080310061801")
    }

    func testConfigurationMatchesTheReferenceBytes() {
        XCTAssertEqual(hexString(PairingMessage.configuration()), "080210c801f201080a04080310061001")
    }

    func testSecretWrapsTheDigest() {
        XCTAssertEqual(
            hexString(PairingMessage.secret(hexData("aabbccdd"))),
            "080210c801c202060a04aabbccdd"
        )
    }

    // MARK: - Incoming, from the live TV

    func testParsesRequestAckWithTheDeviceName() throws {
        let event = try PairingMessage.parse(hexData("080210c8015a100a0e42524156494120344b2032303135"))
        XCTAssertEqual(event, .requestAck(serverName: "BRAVIA 4K 2015"))
    }

    func testParsesTheTVsEncodings() throws {
        // The TV answers with a single encoding: type 3 (hexadecimal), 6 symbols. Anything the
        // app cannot display has to be a refusal, not a guess.
        let event = try PairingMessage.parse(hexData("080210c801a201060a0408031006"))
        XCTAssertEqual(event, .options(encodings: [PairingEncoding(type: 3, symbols: 6)]))
    }

    func testParsesConfigurationAckAndSecretAck() throws {
        XCTAssertEqual(try PairingMessage.parse(hexData("080210c801fa0100")), .configurationAck)
        XCTAssertEqual(try PairingMessage.parse(hexData("080210c801ca02020a00")), .secretAck)
    }

    func testAWrongSecretSurfacesTheDevicesStatus() {
        // 402 is bad secret. It has to be an error, not a silent no-op: the user needs to know
        // the code was wrong rather than watching the sheet hang.
        XCTAssertThrowsError(try PairingMessage.parse(hexData("0802109203"))) {
            XCTAssertEqual($0 as? PairingError, .deviceStatus(402))
        }
    }
}
