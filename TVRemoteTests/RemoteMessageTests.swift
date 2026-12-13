//
//  RemoteMessageTests.swift
//  TVRemoteTests
//
//  Every outgoing message is pinned to the exact bytes the reference implementation produces,
//  and every incoming branch is exercised with a message the real TV sent during the live
//  capture on 192.168.1.32. A protobuf field number that is quietly wrong throws nothing and
//  fails nothing — it just makes the TV ignore the key press — so the byte comparison is the
//  only assertion that actually protects this layer.
//

import XCTest
@testable import TVRemote

final class RemoteMessageTests: XCTestCase {

    // MARK: - Feature mask

    func testRequestedFeaturesAreTheOnesThisClientImplements() {
        // ping, key, power, volume, app_link. IME and voice are deliberately absent: the TV
        // switches its input method to a bridge while IME is subscribed, and this remote never
        // types text over the remote protocol.
        XCTAssertEqual(RemoteFeature.requested.rawValue, 611)
        XCTAssertFalse(RemoteFeature.requested.contains(.ime))
        XCTAssertFalse(RemoteFeature.requested.contains(.voice))
    }

    // MARK: - Outgoing

    func testConfigureReplyMatchesTheReferenceBytes() {
        // code1 611, device_info (unknown1 1, unknown2 "1", "atvremote", "1.0.0"). Model and
        // vendor stay empty: the reference client sends neither, and both are strings, so an
        // int32 written into field 1 would be a wire-type mismatch at the TV's parser.
        XCTAssertEqual(
            hexString(RemoteMessage.configure(.requested)),
            "0a1c08e304121718012201312a0961747672656d6f74653205312e302e30"
        )
    }

    func testSetActiveMatchesTheReferenceBytes() {
        XCTAssertEqual(hexString(RemoteMessage.setActive(.requested)), "120308e304")
    }

    func testKeyInjectMatchesTheReferenceBytes() {
        // KEYCODE_DPAD_CENTER 23, direction SHORT.
        XCTAssertEqual(hexString(RemoteMessage.key(23)), "520408171003")
    }

    func testLongPressUsesTheStartAndEndDirections() {
        // A long press is two messages — start, then end — not one message with a flag. Each
        // carries both fields, so each is 0x5204 followed by 08 17 and then 10 01 / 10 02.
        XCTAssertEqual(hexString(RemoteMessage.key(23, direction: .startLong)), "520408171001")
        XCTAssertEqual(hexString(RemoteMessage.key(23, direction: .endLong)), "520408171002")
    }

    func testPingResponseEchoesTheChallenge() {
        XCTAssertEqual(hexString(RemoteMessage.pingResponse(val1: 7)), "4a020807")
    }

    func testAppLinkCarriesTheURIVerbatim() {
        XCTAssertEqual(
            hexString(RemoteMessage.appLink("market://launch?id=com.plexapp.android")),
            "d205280a266d61726b65743a2f2f6c61756e63683f69643d636f6d2e706c65786170702e616e64726f6964"
        )
    }

    func testLaunchingAnAppGoesThroughTheMarketScheme() {
        // The BRAVIA answers a bare package name with a protocol error and a disconnect; only a
        // URI is accepted, so the package is wrapped.
        XCTAssertEqual(
            RemoteMessage.launch(appID: "com.plexapp.android"),
            RemoteMessage.appLink("market://launch?id=com.plexapp.android")
        )
    }

    // MARK: - Incoming, from the live TV

    func testParsesTheServerConfigure() throws {
        // The mask is 0x4ef — 1263, which needs a two-byte varint (ef 09). Reading it as ef 04
        // gives 623, so this byte pair is itself part of what the test checks.
        let event = try RemoteMessage.parse(hexData(
            "0a5308ef09124e0a0e42524156494120344b20323031351204536f6e791801"
            + "2a24636f6d2e676f6f676c652e616e64726f69642e74762e72656d6f74652e73657276696365"
            + "320e372e30302e393939323335343935"
        ))
        guard case .configure(let features, let device) = event else {
            return XCTFail("expected .configure, got \(event)")
        }
        // 0x4ef is the TV's own mask and carries features this client does not model (128,
        // 1024), which is exactly why the reply has to be an intersection.
        XCTAssertEqual(features.rawValue, 0x4ef)
        XCTAssertEqual(device.model, "BRAVIA 4K 2015")
        XCTAssertEqual(device.vendor, "Sony")
        XCTAssertEqual(device.appVersion, "7.00.999235495")
    }

    func testParsesRemoteStart() throws {
        let event = try RemoteMessage.parse(hexData("c202020801"))
        XCTAssertEqual(event, .start(started: true))
    }

    func testParsesTheVolumeReport() throws {
        let event = try RemoteMessage.parse(hexData("92030430643805"))
        // field 6 is the maximum, field 7 the level; muted is absent and therefore false.
        XCTAssertEqual(event, .volume(TVVolume(level: 5, max: 100, muted: false)))
    }

    func testParsesAMutedVolumeReport() throws {
        let event = try RemoteMessage.parse(hexData("920306306438054001"))
        XCTAssertEqual(event, .volume(TVVolume(level: 5, max: 100, muted: true)))
    }

    func testParsesPingRequest() throws {
        let event = try RemoteMessage.parse(hexData("42020863"))
        XCTAssertEqual(event, .pingRequest(val1: 99))
    }

    func testParsesImeKeyInjectForTheForegroundApp() throws {
        let event = try RemoteMessage.parse(hexData(
            "a2011c0a16080c62126e65742e667074706c61792e6f7474626f7812020822"
        ))
        // The counters are what a text edit would have to quote; they are carried even though
        // this client does not send edits, because the package is the only way to know what is
        // on screen when IME is off.
        XCTAssertEqual(
            event,
            .currentApp(package: "net.fptplay.ottbox", imeCounter: 12, fieldCounter: 34)
        )
    }

    func testAProtocolErrorIsNamedAfterTheMessageItWraps() throws {
        // field 3 wrapping a remote_set_volume_level (field 50). The TV sends no error code, so
        // the only useful thing to report is which message it refused — and this one was real:
        // absolute volume is inert on this TV, which is why volume is keys now.
        let event = try RemoteMessage.parse(hexData("1a09080112059203023809"))
        guard case .refused(let reason) = event else {
            return XCTFail("expected .refused, got \(event)")
        }
        XCTAssertTrue(reason.contains("set_volume_level"), reason)
    }

    func testAnUnmodelledBranchIsReportedRatherThanDropped() throws {
        // field 22 (remote_ime_show_request) is never sent to the TV by this client, but if one
        // arrives the pump should be able to log it instead of silently swallowing it.
        XCTAssertEqual(try RemoteMessage.parse(hexData("b20100")), .unhandled(field: 22))
    }
}
