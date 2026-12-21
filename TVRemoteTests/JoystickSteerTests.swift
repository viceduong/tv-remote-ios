//
//  JoystickSteerTests.swift
//  TVRemoteTests
//
//  Dragging from the OK key steers the arrows, and the decision of *which* arrow is a pure
//  function of how far the thumb has moved — so it is pinned here rather than by thumb.
//

import XCTest
@testable import TVRemote

final class JoystickSteerTests: XCTestCase {
    private let diameter: CGFloat = 88

    func testARestingThumbSteersNothing() {
        XCTAssertNil(JoystickSteer.key(for: .zero, diameter: diameter, isEngaged: false))
        // Inside the engage ring: a hand resting off-centre must not walk the TV's selection.
        XCTAssertNil(JoystickSteer.key(for: CGSize(width: 14, height: -16), diameter: diameter,
                                      isEngaged: false))
    }

    func testTheDominantAxisNamesTheArrow() {
        XCTAssertEqual(JoystickSteer.key(for: CGSize(width: 0, height: -40), diameter: diameter,
                                         isEngaged: false), .up)
        XCTAssertEqual(JoystickSteer.key(for: CGSize(width: 0, height: 40), diameter: diameter,
                                         isEngaged: false), .down)
        XCTAssertEqual(JoystickSteer.key(for: CGSize(width: -40, height: 4), diameter: diameter,
                                         isEngaged: false), .left)
        XCTAssertEqual(JoystickSteer.key(for: CGSize(width: 40, height: 4), diameter: diameter,
                                         isEngaged: false), .right)
    }

    func testAnEngagedSteerHoldsUntilTheThumbComesBackInsideTheReleaseRing() {
        // 0.20 of the button: past the release ring (0.17), short of the engage ring (0.28).
        let drifting = CGSize(width: 17.6, height: 0)
        XCTAssertNil(JoystickSteer.key(for: drifting, diameter: diameter, isEngaged: false))
        XCTAssertEqual(JoystickSteer.key(for: drifting, diameter: diameter, isEngaged: true), .right)
        // Back inside the release ring the steer is let go.
        XCTAssertNil(JoystickSteer.key(for: CGSize(width: 6, height: 0), diameter: diameter,
                                       isEngaged: true))
    }
}
