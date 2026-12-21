//
//  TVEndpointTests.swift
//  TVRemoteTests
//
//  The address is one text field and the ports are three; this pins how a typed address turns
//  into the endpoint the rest of the app dials, and which hosts count as "the phone's own
//  network" — because that answer decides whether a failure tells the user to join the TV's
//  Wi-Fi or to check their internet connection.
//

import XCTest
@testable import TVRemote

final class TVEndpointTests: XCTestCase {

    // MARK: - Parsing

    func testABareHostGetsTheProtocolPorts() {
        let endpoint = TVEndpoint.parse("192.168.1.25")
        XCTAssertEqual(endpoint, TVEndpoint(host: "192.168.1.25", remotePort: 6466,
                                            pairPort: 6467, adbPort: 5555))
    }

    func testAPortInTheTextIsTheRemotePort() {
        let endpoint = TVEndpoint.parse("tv.2031.lol:16466")
        XCTAssertEqual(endpoint?.host, "tv.2031.lol")
        XCTAssertEqual(endpoint?.remotePort, 16466)
        XCTAssertEqual(endpoint?.pairPort, 6467)
        XCTAssertEqual(endpoint?.adbPort, 5555)
    }

    func testTheOtherPortsKeepWhatTheFallbackHolds() {
        let fallback = TVEndpoint(host: "192.168.1.25", remotePort: 6466,
                                  pairPort: 26467, adbPort: 25555)
        let endpoint = TVEndpoint.parse("tv.2031.lol:16466", keeping: fallback)
        XCTAssertEqual(endpoint?.remotePort, 16466)
        XCTAssertEqual(endpoint?.pairPort, 26467)
        XCTAssertEqual(endpoint?.adbPort, 25555)
    }

    func testSchemeAndTrailingPathAreIgnored() {
        let endpoint = TVEndpoint.parse("  http://tv.2031.lol:16466/some/path ")
        XCTAssertEqual(endpoint?.host, "tv.2031.lol")
        XCTAssertEqual(endpoint?.remotePort, 16466)
    }

    func testABracketedIPv6AddressCarriesItsPort() {
        let endpoint = TVEndpoint.parse("[fe80::1]:6466")
        XCTAssertEqual(endpoint?.host, "fe80::1")
        XCTAssertEqual(endpoint?.remotePort, 6466)
    }

    func testAnUnusableAddressIsRefused() {
        XCTAssertNil(TVEndpoint.parse(""))
        XCTAssertNil(TVEndpoint.parse("   "))
        XCTAssertNil(TVEndpoint.parse("tv.2031.lol:0"))
        XCTAssertNil(TVEndpoint.parse("tv.2031.lol:99999"))
        XCTAssertNil(TVEndpoint.parse("tv.2031.lol:abc"))
        XCTAssertNil(TVEndpoint.parse("two words"))
        XCTAssertNil(TVEndpoint.parse("tv.2031.lol:"))
    }

    func testPortTextNeedsADigitsOnlyNumberInRange() {
        XCTAssertEqual(TVEndpoint.port(from: "16466"), 16466)
        XCTAssertEqual(TVEndpoint.port(from: " 5555 "), 5555)
        XCTAssertNil(TVEndpoint.port(from: ""))
        XCTAssertNil(TVEndpoint.port(from: "0"))
        XCTAssertNil(TVEndpoint.port(from: "65536"))
        XCTAssertNil(TVEndpoint.port(from: "55a5"))
    }

    // MARK: - Locality

    func testLocalNamesAndPrivateAddressesAreLocal() {
        let local = ["192.168.1.25", "10.0.0.4", "172.16.3.9", "127.0.0.1", "169.254.1.2",
                     "100.64.1.7", "bravia", "tv.local", "TV.LAN", "localhost", "::1",
                     "fe80::1"]
        for host in local {
            XCTAssertTrue(TVEndpoint(host: host).isLocal, "\(host) should count as local")
        }
    }

    func testAPublicNameIsTheInternet() {
        let remote = ["tv.2031.lol", "2031.lol", "8.8.8.8", "172.32.0.1", "100.128.0.1"]
        for host in remote {
            XCTAssertFalse(TVEndpoint(host: host).isLocal, "\(host) should count as internet")
        }
    }

    // MARK: - Display

    func testDisplayNamesTheHostAndRemotePort() {
        XCTAssertEqual(TVEndpoint(host: "tv.2031.lol", remotePort: 16466).display,
                       "tv.2031.lol:16466")
    }
}
