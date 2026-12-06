//
//  CatalogTests.swift
//  TVRemoteTests
//
//  Cheap invariants over the hand-written tables. They exist because a duplicate package or a
//  duplicate keycode is invisible in the UI — two tiles would simply do the same thing, and a
//  wrong keycode would send a key the TV ignores.
//

import XCTest
@testable import TVRemote

final class CatalogTests: XCTestCase {

    func testPackageNamesAreUnique() {
        let packages = TVAppCatalog.all.map(\.package)
        XCTAssertEqual(Set(packages).count, packages.count, "duplicate package in the catalog")
    }

    func testNamesAreUnique() {
        let names = TVAppCatalog.all.map(\.name)
        XCTAssertEqual(Set(names).count, names.count, "duplicate display name in the catalog")
    }

    func testEveryGroupedAppIsAlsoInAll() {
        for app in TVAppCatalog.streaming + TVAppCatalog.liveTV {
            XCTAssertTrue(TVAppCatalog.all.contains(app), "\(app.name) is missing from all")
        }
        // Plex and the launcher are listed as system apps, above the two groups.
        XCTAssertTrue(TVAppCatalog.all.contains(TVAppCatalog.plex))
        XCTAssertTrue(TVAppCatalog.all.contains(TVAppCatalog.launcher))
        XCTAssertEqual(TVAppCatalog.all.count,
                       2 + TVAppCatalog.streaming.count + TVAppCatalog.liveTV.count)
    }

    func testPlexIsAlsoReachableAsAShortcut() {
        // Plex appears twice on purpose: once as the app, once as the movies shortcut the Plex
        // build on this TV registers.
        XCTAssertEqual(TVAppCatalog.plex.package, "com.plexapp.android")
        XCTAssertEqual(TVAppCatalog.plexShortcut.package, "tv.local.plexmovies")
        XCTAssertTrue(TVAppCatalog.streaming.contains(TVAppCatalog.plexShortcut))
    }

    func testPlexDeepLinks() {
        let id = TVAppCatalog.plexLibraryID
        XCTAssertEqual(PlexLink.uri(source: .movies, tab: .library),
                       "plex://libraries/\(id)/source/1/library")
        XCTAssertEqual(PlexLink.uri(source: .tv, tab: .recommended),
                       "plex://libraries/\(id)/source/2/recommended")
        // The id is a 40-character hash, which is what the Plex build on this TV expects.
        XCTAssertEqual(id.count, 40)
    }

    func testKeycodesAreUnique() {
        let codes = TVKey.allCases.map(\.rawValue)
        XCTAssertEqual(Set(codes).count, codes.count, "duplicate keycode")
        XCTAssertTrue(codes.allSatisfy { $0.hasPrefix("KEYCODE_") })
    }

    func testEveryKeyHasATitle() {
        for key in TVKey.allCases {
            XCTAssertFalse(key.title.isEmpty, "\(key.rawValue) has no title")
        }
    }
}
