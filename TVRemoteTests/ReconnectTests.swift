//
//  ReconnectTests.swift
//  TVRemoteTests
//
//  When returning to the app should dial the TV again.
//
//  iOS drops a socket while the app is suspended, so a session that was healthy when the user
//  switched away is dead on return. Without a rule for that, the app sits on "Connection failed"
//  until the user taps Connect — which reads as an intermittent connection failure. The rule is
//  pure, so the whole table is pinned without a controller or a network.
//

import XCTest
@testable import TVRemote

@MainActor
final class ReconnectTests: XCTestCase {

    func testALostSessionIsReopenedWhenTheAppComesBack() {
        XCTAssertTrue(TVRemoteController.shouldReconnectOnForeground(wantsConnection: true,
                                                                      status: .failed("gone")))
        XCTAssertTrue(TVRemoteController.shouldReconnectOnForeground(wantsConnection: true,
                                                                      status: .disconnected))
    }

    func testNothingIsDialledAfterAnExplicitDisconnect() {
        XCTAssertFalse(TVRemoteController.shouldReconnectOnForeground(wantsConnection: false,
                                                                       status: .failed("gone")))
        XCTAssertFalse(TVRemoteController.shouldReconnectOnForeground(wantsConnection: false,
                                                                       status: .disconnected))
    }

    func testALiveOrInFlightSessionIsLeftAlone() {
        XCTAssertFalse(TVRemoteController.shouldReconnectOnForeground(wantsConnection: true,
                                                                       status: .connected))
        XCTAssertFalse(TVRemoteController.shouldReconnectOnForeground(wantsConnection: true,
                                                                       status: .connecting(.handshaking)))
        XCTAssertFalse(TVRemoteController.shouldReconnectOnForeground(wantsConnection: true,
                                                                       status: .connecting(.waitingForTV)))
    }

    /// A reconnect cannot pair: the TV has to show a code and the user has to type it. Dialling
    /// again would turn a pairing prompt into a "connection failed" message.
    func testPairingIsNotTurnedIntoAConnectFailure() {
        XCTAssertFalse(TVRemoteController.shouldReconnectOnForeground(wantsConnection: true,
                                                                       status: .needsPairing("pair first")))
    }
}
