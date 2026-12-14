//
//  ProtocolTests.swift
//  TVRemoteTests
//
//  The 24-byte adb message header. Every field is little-endian and the last one is the
//  complement of the first, which is the whole of adb's framing check — get it wrong and
//  the TV silently drops the connection, so the byte layout is asserted literally rather
//  than only through a round trip.
//

import XCTest
@testable import TVRemote

final class ProtocolTests: XCTestCase {

    func testConnectHeaderIsTheExactWireBytes() {
        let message = ADBMessage(command: .connect,
                                 arg0: ADBMessage.version,
                                 arg1: ADBMessage.maxPayload,
                                 payload: Data())
        // "CNXN" read as a little-endian word is 0x4E584E43, so the bytes are C N X N.
        XCTAssertEqual(hexString(message.encoded()),
                       "434e584e"          // command
                       + "01000001"        // arg0: protocol version
                       + "00100000"        // arg1: 4096
                       + "00000000"        // payload length
                       + "00000000"        // checksum of an empty payload
                       + "bcb1a7b1")       // magic: 0x4E584E43 ^ 0xFFFFFFFF
    }

    func testChecksumIsAWrappingByteSum() {
        let message = ADBMessage(command: .open, arg0: 1, arg1: 0, payload: Data("abc".utf8))
        XCTAssertEqual(message.checksum, 97 + 98 + 99)

        // The accumulator is `&+`: a payload long enough to wrap must saturate mod 2^32
        // rather than trap, which is why the reduction is written as a wrapping add.
        let wide = ADBMessage(command: .write, arg0: 0, arg1: 0, payload: Data([0xFF, 0xFF]))
        XCTAssertEqual(wide.checksum, 510)
    }

    func testRoundTripPreservesEveryField() throws {
        let original = ADBMessage(command: .write, arg0: 7, arg1: 9, payload: Data("hello".utf8))
        let encoded = original.encoded()
        let header = encoded.prefix(ADBMessage.headerSize)
        let payload = encoded.dropFirst(ADBMessage.headerSize)

        let decoded = try ADBMessage.decode(header: Data(header), payload: Data(payload))
        XCTAssertEqual(decoded.command, .write)
        XCTAssertEqual(decoded.arg0, 7)
        XCTAssertEqual(decoded.arg1, 9)
        XCTAssertEqual(decoded.payload, Data("hello".utf8))
    }

    func testDecodeRejectsABadMagic() {
        var encoded = ADBMessage(command: .connect, payload: Data()).encoded()
        encoded[20] = 0x00        // corrupt the magic's first byte
        XCTAssertThrowsError(try ADBMessage.decode(header: encoded, payload: Data())) { error in
            guard case .protocolViolation(let detail)? = error as? ADBError else {
                return XCTFail("expected .protocolViolation, got \(error)")
            }
            XCTAssertTrue(detail.contains("magic"), detail)
        }
    }

    func testDecodeRejectsAnUnknownCommand() {
        var encoded = ADBMessage(command: .connect, payload: Data()).encoded()
        encoded[0] = 0xFF
        encoded[1] = 0xFF
        encoded[2] = 0xFF
        encoded[3] = 0xFF
        XCTAssertThrowsError(try ADBMessage.decode(header: encoded, payload: Data())) { error in
            guard case .protocolViolation(let detail)? = error as? ADBError else {
                return XCTFail("expected .protocolViolation, got \(error)")
            }
            XCTAssertTrue(detail.contains("unknown command"), detail)
        }
    }

    func testDecodeRejectsAShortHeader() {
        XCTAssertThrowsError(try ADBMessage.decode(header: Data(count: 20), payload: Data()))
    }

    func testUint32ReadsLittleEndianAtAnOffset() {
        let data = Data([0x00, 0x11, 0x22, 0x33, 0x44])
        XCTAssertEqual(data.uint32LE(at: 1), 0x4433_2211)
    }

    func testAdbStringIsNulTerminated() {
        XCTAssertEqual(ADBMessage(command: .open, payload: .adbString("host::")).payload,
                       Data("host::\0".utf8))
    }

    /// protocol.txt: the two ids in a stream message "are always relative to the *sender* of
    /// the message, so for a receiver, the meanings are effectively reversed." The TV's own
    /// numbering is in arg0 and ours in arg1; reading them the other way round does not throw,
    /// it just marks the wrong stream ready and answers with ids the TV does not recognise —
    /// which is how a live session goes silent right after the first command.
    func testADeviceFrameNamesTheTVsStreamInArg0AndOursInArg1() {
        let ready = ADBMessage(command: .okay, arg0: 42, arg1: 7)
        let ids = StreamIDs(fromDevice: ready)

        XCTAssertEqual(ids.local, 7, "arg1 is the stream id we chose")
        XCTAssertEqual(ids.remote, 42, "arg0 is the stream id the TV chose")
    }

    /// adbd drops a public key whose last byte is not `'\0'` — silently, with no dialog and no
    /// reply — so the terminator is the difference between "approve on the TV" and a client
    /// that waits 90 s for a dialog the TV was never asked to show.
    func testTheAuthPublicKeyPayloadIsNulTerminated() throws {
        let field = try AndroidRSAPublicKey.encode(
            modulus: Data(repeating: 0xbd, count: 256), exponent: 65537) + " tvremote@ios"
        let payload = ADBDevice.authPublicKeyPayload(field)

        XCTAssertEqual(payload.last, 0)
        XCTAssertEqual(payload.count, field.utf8.count + 1)
        // The key itself is untouched: strip the terminator and the field still parses.
        let text = String(decoding: payload.dropLast(), as: UTF8.self)
        XCTAssertEqual(text, field)
        XCTAssertEqual(Data(base64Encoded: String(text.split(separator: " ")[0]))?.count, 524)
    }
}
