//
//  WakeTests.swift
//  TVRemoteTests
//
//  The Wake-on-LAN core is pure: parsing a MAC in the spellings people copy out of a
//  router page, and building the 102-byte magic packet. Both are pinned exactly — a
//  subtly wrong packet wakes nothing and fails silently on the real TV.
//

import XCTest
@testable import TVRemote

final class WakeTests: XCTestCase {

    private let sample: [UInt8] = [0x18, 0x4f, 0x32, 0x9b, 0x5b, 0xdf]

    // MARK: - Parsing

    func testParsesColonForm() {
        XCTAssertEqual(WakeOnLan.parse("18:4f:32:9b:5b:df"), sample)
    }

    func testParsesEveryCommonSpelling() {
        XCTAssertEqual(WakeOnLan.parse("18-4F-32-9B-5B-DF"), sample)
        XCTAssertEqual(WakeOnLan.parse("184f.329b.5bdf"), sample)
        XCTAssertEqual(WakeOnLan.parse("184F329B5BDF"), sample)
        XCTAssertEqual(WakeOnLan.parse("  18:4f:32:9b:5b:df  "), sample)
    }

    func testRejectsMalformedAddresses() {
        XCTAssertNil(WakeOnLan.parse(""))
        XCTAssertNil(WakeOnLan.parse("18:4f:32:9b:5b"))            // too short
        XCTAssertNil(WakeOnLan.parse("18:4f:32:9b:5b:df:01"))      // too long
        XCTAssertNil(WakeOnLan.parse("zz:4f:32:9b:5b:df"))         // not hex
        XCTAssertNil(WakeOnLan.parse("link/ether 18:4f:32:9b:5b:df")) // sentence, not an address
    }

    // MARK: - Formatting

    func testFormatsCanonically() {
        XCTAssertEqual(WakeOnLan.format(sample), "18:4f:32:9b:5b:df")
        XCTAssertEqual(WakeOnLan.format([0x00, 0x01, 0x0a, 0xff, 0x10, 0xab]), "00:01:0a:ff:10:ab")
    }

    func testFormatRoundTrips() {
        XCTAssertEqual(WakeOnLan.parse(WakeOnLan.format(sample)), sample)
    }

    func testFormatRejectsWrongLength() {
        XCTAssertEqual(WakeOnLan.format([0x18, 0x4f]), "")
        XCTAssertEqual(WakeOnLan.format([]), "")
    }

    // MARK: - Magic packet

    func testMagicPacketShape() {
        let packet = WakeOnLan.magicPacket(for: sample)
        XCTAssertEqual(packet.count, 102)
        XCTAssertEqual(Array(packet.prefix(6)), [0xff, 0xff, 0xff, 0xff, 0xff, 0xff])
        // Sixteen repetitions of the MAC, first and last pinned.
        XCTAssertEqual(Array(packet[6..<12]), sample)
        XCTAssertEqual(Array(packet[96..<102]), sample)
        for repetition in 0..<16 {
            let start = 6 + repetition * 6
            XCTAssertEqual(Array(packet[start..<(start + 6)]), sample,
                           "repetition \(repetition) is not the MAC")
        }
    }

    func testMagicPacketRejectsWrongLength() {
        XCTAssertTrue(WakeOnLan.magicPacket(for: [0x18, 0x4f]).isEmpty)
        XCTAssertTrue(WakeOnLan.magicPacket(for: []).isEmpty)
    }

    // MARK: - Asking the TV

    // Asking the TV for its MAC opens an adb session, and an adb session on a TV that has not
    // remembered this iPhone's key raises "Allow USB debugging?". The rules that decide when
    // the question is asked at all are therefore worth pinning exactly.

    func testAUsableAddressOnFileIsNeverAskedForAgain() {
        // The address already wakes the TV, so there is nothing to learn — even on a fresh
        // address the app has never asked.
        XCTAssertFalse(TVRemoteController.needsMACLearning(macOnFile: "18:4f:32:9b:5b:df",
                                                           address: "192.168.1.32",
                                                           attemptedFor: ""))
    }

    func testAnEmptyFieldIsAskedForOncePerAddress() {
        XCTAssertTrue(TVRemoteController.needsMACLearning(macOnFile: "",
                                                          address: "192.168.1.32",
                                                          attemptedFor: ""))
        // Already asked this address: an unanswered dialog must not repeat on every reconnect.
        XCTAssertFalse(TVRemoteController.needsMACLearning(macOnFile: "",
                                                           address: "192.168.1.32",
                                                           attemptedFor: "192.168.1.32"))
        // A different TV is a different question.
        XCTAssertTrue(TVRemoteController.needsMACLearning(macOnFile: "",
                                                          address: "192.168.1.40",
                                                          attemptedFor: "192.168.1.32"))
    }

    func testAnUnreadableFieldCountsAsEmpty() {
        XCTAssertTrue(TVRemoteController.needsMACLearning(macOnFile: "not a mac",
                                                          address: "192.168.1.32",
                                                          attemptedFor: ""))
    }
}
