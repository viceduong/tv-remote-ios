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

    func testTheDeflectionPuckStopsAtTheGateAndKeepsItsDirection() {
        // Inside the gate the puck follows the thumb exactly.
        let inside = JoystickSteer.deflection(for: CGSize(width: 10, height: -5), diameter: diameter)
        XCTAssertEqual(inside.width, 10)
        XCTAssertEqual(inside.height, -5)

        // Past the gate only the length is clamped; a thumb dragged off the button still reads as
        // a full push in the direction it went.
        let gate = diameter * JoystickSteer.deflectionRatio
        let far = JoystickSteer.deflection(for: CGSize(width: 300, height: 0), diameter: diameter)
        XCTAssertEqual(far.width, gate, accuracy: 0.001)
        XCTAssertEqual(far.height, 0, accuracy: 0.001)

        let diagonal = JoystickSteer.deflection(for: CGSize(width: 300, height: 300),
                                                diameter: diameter)
        XCTAssertEqual(hypot(diagonal.width, diagonal.height), gate, accuracy: 0.001)
        XCTAssertEqual(diagonal.width, diagonal.height, accuracy: 0.001)
    }
}
