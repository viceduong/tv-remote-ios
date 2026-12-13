//
//  ProtobufTests.swift
//  TVRemoteTests
//
//  The protobuf layer the remote protocol rides on. Two kinds of assertion here:
//
//    * Byte-for-byte against messages built by the reference client's own generated code
//      (`androidtvremote2`'s `remotemessage_pb2`), so a transcription slip in a field number
//      or a wire type fails here rather than as a TV that ignores keys.
//    * The framing and reader edge cases that only show up on a real socket: a length prefix
//      split mid-varint, two messages in one read, a corrupt length.
//

import XCTest
@testable import TVRemote

final class ProtobufTests: XCTestCase {

    // MARK: - Writer

    func testVarintIsBase128() {
        var writer = ProtoWriter()
        writer.varint(1)
        XCTAssertEqual(hexString(writer.bytes), "01")

        // 300 = 0b100101100, so it splits into 7-bit groups 0x2C and 0x02 with the
        // continuation bit set on the first — the classic two-byte varint.
        writer = ProtoWriter()
        writer.varint(300)
        XCTAssertEqual(hexString(writer.bytes), "ac02")

        writer = ProtoWriter()
        writer.varint(0)
        XCTAssertEqual(hexString(writer.bytes), "00")
    }

    func testNegativeInt32IsSignExtendedToTenBytes() {
        var writer = ProtoWriter()
        writer.int32(1, -1)
        // Not 0xFFFFFFFF: a negative int32 is written as the 64-bit two's complement.
        XCTAssertEqual(hexString(writer.bytes), "08ffffffffffffffffff01")
    }

    func testProto3DefaultsAreOmitted() {
        var writer = ProtoWriter()
        writer.uint32(1, 0)
        writer.int32(2, 0)
        writer.bool(3, false)
        writer.string(4, "")
        XCTAssertTrue(writer.isEmpty)

        writer.uint32(5, 1)
        XCTAssertEqual(hexString(writer.bytes), "2801")
    }

    func testEmptySubmessageIsStillWritten() {
        // An empty nested message means "this branch was chosen", which is how the TV tells
        // a configure reply from silence, so it must not be dropped as a default.
        var writer = ProtoWriter()
        writer.message(1, ProtoWriter())
        XCTAssertEqual(hexString(writer.bytes), "0a00")
    }

    // MARK: - Reader

    func testReaderReturnsFieldsInOrderAndSkipsUnknownNumbers() throws {
        // field 1 varint 7, field 9 string "hi", field 2 varint 3. Field 9's tag is 0x4a —
        // 0x12 would be field 2, and the assertion below would be reading the wrong field.
        let body = hexData("08074a0268691003")
        var reader = ProtoReader(body)

        let first = try XCTUnwrap(try reader.next())
        XCTAssertEqual(first.number, 1)
        XCTAssertEqual(first.int32, 7)

        let second = try XCTUnwrap(try reader.next())
        XCTAssertEqual(second.number, 9)
        XCTAssertEqual(second.string, "hi")

        let third = try XCTUnwrap(try reader.next())
        XCTAssertEqual(third.number, 2)
        XCTAssertEqual(third.int32, 3)

        XCTAssertNil(try reader.next())
    }

    func testReaderRejectsATruncatedVarint() {
        var reader = ProtoReader(hexData("08ff"))
        XCTAssertThrowsError(try reader.next()) { error in
            XCTAssertEqual(error as? ProtoError, .truncated)
        }
    }

    func testReaderRejectsALengthThatOverrunsTheBuffer() {
        // field 1, length-delimited, claims 8 bytes and carries 2.
        var reader = ProtoReader(hexData("0a086869"))
        XCTAssertThrowsError(try reader.next()) { error in
            guard case .malformed(let detail)? = error as? ProtoError else {
                return XCTFail("expected .malformed, got \(error)")
            }
            XCTAssertTrue(detail.contains("claims 8"), detail)
        }
    }

    func testReaderRejectsGroups() {
        // Wire type 3 (start group) is not part of this protocol; guessing at its semantics
        // would desynchronise the stream, so it is an error rather than a skip.
        var reader = ProtoReader(hexData("0b"))
        XCTAssertThrowsError(try reader.next())
    }

    // MARK: - Framing

    func testFramerReassemblesAMessageSplitAcrossReads() throws {
        let framed = hexData("520408171003").framed()
        var framer = ProtoFramer()
        // One byte at a time is the worst case TCP can hand us: the length prefix itself
        // arrives split, which is the case a naive `read(count:)` gets wrong. Every byte but
        // the last must report "need more" rather than a short body — the last one completes
        // the message, so it is fed separately.
        for byte in framed.dropLast() {
            framer.append(Data([byte]))
            XCTAssertNil(try framer.next())
        }
        framer.append(Data([framed[framed.index(before: framed.endIndex)]]))
        let body = try framer.next()
        XCTAssertEqual(hexString(try XCTUnwrap(body)), "520408171003")
        let leftover = try framer.next()
        XCTAssertNil(leftover)
    }

    func testFramerSplitsTwoMessagesFromOneRead() throws {
        var framer = ProtoFramer()
        framer.append(hexData("520408171003").framed() + hexData("4a020807").framed())
        let first = try framer.next()
        let second = try framer.next()
        XCTAssertEqual(hexString(try XCTUnwrap(first)), "520408171003")
        XCTAssertEqual(hexString(try XCTUnwrap(second)), "4a020807")
        let leftover = try framer.next()
        XCTAssertNil(leftover)
    }

    func testFramerRefusesAnOversizedLength() {
        // A varint that decodes to 4 GiB: without the cap this asks for a four-gigabyte
        // allocation before a single byte of body has arrived.
        var framer = ProtoFramer()
        framer.append(hexData("ffffffff0f"))
        XCTAssertThrowsError(try framer.next()) { error in
            guard case .oversized? = error as? ProtoError else {
                return XCTFail("expected .oversized, got \(error)")
            }
        }
        // The buffer is dropped, so the next read starts clean rather than replaying garbage.
        framer.append(hexData("4a020807").framed())
        let recovered = try? framer.next()
        XCTAssertEqual(recovered.flatMap { $0 }.map(hexString), "4a020807")
    }

    func testLengthPrefixPartialVarintIsNotConsumed() {
        var consumed = 7
        XCTAssertNil(ProtoFramer.length(of: hexData("80"), consumed: &consumed))
        XCTAssertEqual(consumed, 7, "an incomplete varint must leave the offset alone")

        XCTAssertEqual(ProtoFramer.length(of: hexData("c801"), consumed: &consumed), 200)
        XCTAssertEqual(consumed, 2)
    }
}
