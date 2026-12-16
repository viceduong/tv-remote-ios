//
//  KeyGlyphTests.swift
//  TVRemoteTests
//
//  A key with no glyph is a dead-looking key: SF Symbols are versioned with iOS, and a name the
//  running system does not have draws nothing at all. `speaker.plus.fill` / `speaker.minus.fill`
//  are iOS 16, so on the 15.6.1 phone the two volume keys rendered as empty circles.
//

import XCTest
import UIKit
@testable import TVRemote

final class KeyGlyphTests: XCTestCase {

    func testEveryKeyGlyphResolvesToASymbol() {
        for key in TVKey.allCases {
            XCTAssertNotNil(UIImage(systemName: key.systemImage),
                            "systemImage \(key.systemImage) for \(key.rawValue) does not resolve")
            if let badge = key.systemImageBadge {
                XCTAssertNotNil(UIImage(systemName: badge),
                                "badge \(badge) for \(key.rawValue) does not resolve")
            }
        }
    }

    func testTheVolumeKeysCarryTheirDirectionOnABadge() {
        // The base glyph has to be one that predates iOS 16; the direction rides on the badge so
        // older systems still draw something rather than nothing.
        XCTAssertEqual(TVKey.volumeUp.systemImage, "speaker.fill")
        XCTAssertEqual(TVKey.volumeDown.systemImage, "speaker.fill")
        XCTAssertEqual(TVKey.volumeUp.systemImageBadge, "plus")
        XCTAssertEqual(TVKey.volumeDown.systemImageBadge, "minus")
        XCTAssertNil(TVKey.volumeMute.systemImageBadge)
    }
}
