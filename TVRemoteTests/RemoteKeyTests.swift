//
//  RemoteKeyTests.swift
//  TVRemoteTests
//
//  One table decides what every key means, for both transports: adb wants the name
//  (`input keyevent KEYCODE_DPAD_UP`), the remote service wants the number. A key that resolves
//  to nothing has to be reported rather than silently ignored, so the completeness test here is
//  the one that protects the UI from a dead button.
//

import XCTest
@testable import TVRemote

final class RemoteKeyTests: XCTestCase {

    func testEveryKeyInTheVocabularyHasAKeycode() {
        // TVKey is CaseIterable precisely so this can be exhaustive: a new key with no entry in
        // the table shows up here instead of as a button that does nothing.
        let unmapped = TVKey.allCases.filter { $0.remoteKeyCode == nil }
        XCTAssertTrue(unmapped.isEmpty, "no keycode for: \(unmapped.map(\.rawValue))")
    }

    func testWellKnownKeycodesMatchAndroidKeyEvent() {
        let expected: [TVKey: Int32] = [
            .up: 19, .down: 20, .left: 21, .right: 22, .center: 23,
            .back: 4, .home: 3, .menu: 82, .info: 165, .settings: 176,
            .playPause: 85, .rewind: 89, .fastForward: 90,
            .volumeUp: 24, .volumeDown: 25, .volumeMute: 164,
            .power: 26, .wake: 224, .sleep: 223,
        ]
        for (key, code) in expected {
            XCTAssertEqual(key.remoteKeyCode, code, "\(key.rawValue)")
        }
    }

    func testTheNameResolvesWithOrWithoutTheKeycodePrefix() {
        // TVKey carries the prefix because that is what adb's `input keyevent` accepts; the table
        // is keyed without it so a bare name works too.
        XCTAssertEqual(AndroidKeyCode.number(for: "KEYCODE_DPAD_CENTER"), 23)
        XCTAssertEqual(AndroidKeyCode.number(for: "DPAD_CENTER"), 23)
        XCTAssertNil(AndroidKeyCode.number(for: "KEYCODE_NOT_A_KEY"))
        XCTAssertNil(AndroidKeyCode.number(for: ""))
    }

    func testTheHomeAndBackCodesAreTheAndroidConstants() {
        // Worth pinning separately: 3 and 4 are the two codes a wrong table gets wrong most
        // easily, and on this TV they are the difference between leaving an app and closing it.
        XCTAssertEqual(TVKey.home.remoteKeyCode, 3)
        XCTAssertEqual(TVKey.back.remoteKeyCode, 4)
        XCTAssertNotEqual(TVKey.back.remoteKeyCode, TVKey.home.remoteKeyCode)
    }

    func testVolumeIsKeysBecauseTheProtocolsVolumeMessageIsInert() {
        // Measured on the BRAVIA: remote_set_volume_level left the reported level unchanged,
        // while VOLUME_UP/DOWN/MUTE moved it. These three codes are the whole volume surface.
        XCTAssertEqual(VolumeAdjustment.raise.keyCode, 24)
        XCTAssertEqual(VolumeAdjustment.lower.keyCode, 25)
        XCTAssertEqual(VolumeAdjustment.mute.keyCode, 164)
    }

    func testAKeyPressEncodesWithItsOwnCode() {
        // The end-to-end shape: TVKey -> number -> wire bytes, matching the reference client.
        XCTAssertEqual(
            hexString(RemoteMessage.key(TVKey.center.remoteKeyCode ?? 0)),
            "520408171003"
        )
    }
}
