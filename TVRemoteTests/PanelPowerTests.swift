//
//  PanelPowerTests.swift
//  TVRemoteTests
//
//  The Sleep and Wake buttons cannot send the key code their names suggest: on this BRAVIA the
//  remote service accepts KEYCODE_SLEEP (223) and KEYCODE_WAKEUP (224) and then does nothing,
//  measured 2026-12-17 in both directions, while KEYCODE_POWER (26) moves the panel in about
//  three seconds. POWER toggles, so the TV's own power report decides whether pressing it is
//  safe — that decision is the whole of `PanelPower`, and these tests pin its edges.
//

import XCTest
@testable import TVRemote

final class PanelPowerTests: XCTestCase {

    func testSleepPressesPowerOnAnAwakeTV() {
        // The bug this fixes: Sleep used to send KEYCODE_SLEEP, which the TV ignores outright.
        XCTAssertEqual(PanelPower.key(for: .sleep, wakefulness: TVCommands.awake), .power)
    }

    func testWakePressesPowerOnASleepingTV() {
        // The same measurement in the other direction, and the state Wake-on-LAN leaves the TV
        // in: the network stack is up, the panel is off, and only POWER turns it on.
        XCTAssertEqual(PanelPower.key(for: .wake, wakefulness: TVCommands.asleep), .power)
    }

    func testTheToggleIsNeverPressedIntoTheStateItIsAlreadyIn() {
        // POWER flips the panel, so asking to sleep an already-asleep TV (or wake an awake one)
        // must press nothing: the press would do the opposite of the label.
        XCTAssertNil(PanelPower.key(for: .sleep, wakefulness: TVCommands.asleep))
        XCTAssertNil(PanelPower.key(for: .wake, wakefulness: TVCommands.awake))
    }

    func testNothingIsPressedBeforeTheTVHasReportedItsPower() {
        // Create-time and pre-`remote_power` state: the readout is nil, and a toggle chosen by
        // coin flip is worse than a sentence saying to try again.
        XCTAssertNil(PanelPower.key(for: .sleep, wakefulness: nil))
        XCTAssertNil(PanelPower.key(for: .wake, wakefulness: nil))
        XCTAssertNil(PanelPower.key(for: .sleep, wakefulness: ""))
        XCTAssertNil(PanelPower.key(for: .wake, wakefulness: "Unknown"))
    }

    func testNothingToDoSaysWhichCaseItWas() {
        // The console text has to distinguish "it is already there" from "it has not said yet":
        // one is a no-op the user asked for, the other is a wait.
        XCTAssertEqual(PanelPower.nothingToDo(for: .sleep, wakefulness: TVCommands.asleep),
                       "The TV is already asleep.")
        XCTAssertEqual(PanelPower.nothingToDo(for: .wake, wakefulness: TVCommands.awake),
                       "The TV is already awake.")
        let unknown = PanelPower.nothingToDo(for: .sleep, wakefulness: nil)
        XCTAssertTrue(unknown.contains("has not said"), unknown)
    }
}
