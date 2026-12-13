//
//  DiscoveryTests.swift
//  TVRemoteTests
//
//  Discovery talks to sockets, so it cannot be exercised on a CI runner — but the decisions it
//  makes about a failed probe are pure, and they are the whole point of the layer: "the TV is
//  off", "the port is closed" and "iOS is withholding local-network access" look identical
//  from the outside, and getting them confused is what makes a scan report an empty network.
//  Everything below is off-device verifiable.
//

import Darwin
import XCTest
@testable import TVRemote

final class DiscoveryTests: XCTestCase {

    // MARK: - Subnet prefixes

    func testSubnetPrefixKeepsThreeOctets() {
        XCTAssertEqual(TVDiscovery.subnetPrefix(ofAddress: "192.168.1.25"), "192.168.1")
        XCTAssertEqual(TVDiscovery.subnetPrefix(ofAddress: "10.0.0.1"), "10.0.0")
        XCTAssertEqual(TVDiscovery.subnetPrefix(ofAddress: "172.20.10.2"), "172.20.10")
    }

    func testSubnetPrefixRejectsNonIPv4() {
        // IPv6, a hostname, too few octets, too many, and an out-of-range octet.
        XCTAssertNil(TVDiscovery.subnetPrefix(ofAddress: "fe80::1c2b:3fff:fe12:3456"))
        XCTAssertNil(TVDiscovery.subnetPrefix(ofAddress: "tv.local"))
        XCTAssertNil(TVDiscovery.subnetPrefix(ofAddress: "192.168.1"))
        XCTAssertNil(TVDiscovery.subnetPrefix(ofAddress: "192.168.1.1.5"))
        XCTAssertNil(TVDiscovery.subnetPrefix(ofAddress: "192.168.256.1"))
        XCTAssertNil(TVDiscovery.subnetPrefix(ofAddress: "192..1.1"))
        XCTAssertNil(TVDiscovery.subnetPrefix(ofAddress: ""))
    }

    func testSubnetPrefixAcceptsBoundaryOctets() {
        XCTAssertEqual(TVDiscovery.subnetPrefix(ofAddress: "255.255.255.255"), "255.255.255")
        XCTAssertEqual(TVDiscovery.subnetPrefix(ofAddress: "0.0.0.0"), "0.0.0")
    }

    // MARK: - POSIX classification

    func testPermissionErrorsAreDenied() {
        XCTAssertEqual(TVDiscovery.classify(posixCode: EACCES), .denied)
        XCTAssertEqual(TVDiscovery.classify(posixCode: EPERM), .denied)
    }

    func testRefusedMeansTheHostIsUp() {
        // A refused connection is proof of a live host with a closed port — the single most
        // useful thing a scan can report, and never an error.
        XCTAssertEqual(TVDiscovery.classify(posixCode: ECONNREFUSED), .refused)
    }

    func testUnreachableCodesAreUnroutable() {
        for code in [EHOSTUNREACH, ENETUNREACH, EHOSTDOWN, ENETDOWN, EADDRNOTAVAIL] {
            XCTAssertEqual(TVDiscovery.classify(posixCode: code), .unroutable, "errno \(code)")
        }
    }

    func testTransientCodesAreNotFailures() {
        // A timeout or an interrupted connect can recover while iOS shows the permission
        // alert, so it must not settle a probe — the deadline decides those.
        XCTAssertNil(TVDiscovery.classify(posixCode: EAGAIN))
        XCTAssertNil(TVDiscovery.classify(posixCode: EINPROGRESS))
        XCTAssertNil(TVDiscovery.classify(posixCode: ETIMEDOUT))
        XCTAssertNil(TVDiscovery.classify(posixCode: ECONNRESET))
    }

    // MARK: - DNS classification

    func testPolicyDeniedIsTheOnlyDNSFailure() {
        // kDNSServiceErr_PolicyDenied — the one signal iOS gives for a refused app.
        XCTAssertEqual(TVDiscovery.policyDeniedDNS, -65_555)
        XCTAssertEqual(TVDiscovery.classify(dnsCode: -65_555), .denied)
        XCTAssertNil(TVDiscovery.classify(dnsCode: -65_554))   // kDNSServiceErr_NoAuth
        XCTAssertNil(TVDiscovery.classify(dnsCode: 0))
    }

    // MARK: - Tally

    func testTallyCountsEveryOutcome() {
        var tally = ProbeTally()
        tally.record(.found(TVProbeResult(host: "192.168.1.25", port: 5555,
                                          model: "KD-49X8000C", trust: .trusted)))
        tally.record(.failed(.refused))
        tally.record(.failed(.refused))
        tally.record(.failed(.notADB))
        tally.record(.failed(.denied))
        tally.record(.failed(.unroutable))
        tally.record(.failed(.timedOut))
        tally.record(.failed(.silent))

        XCTAssertEqual(tally.checked, 8)
        XCTAssertEqual(tally.refused, 2)
        XCTAssertEqual(tally.notADB, 1)
        XCTAssertEqual(tally.denied, 1)
        XCTAssertEqual(tally.unroutable, 1)
        XCTAssertEqual(tally.timedOut, 1)
        XCTAssertEqual(tally.silent, 1)
        // Every outcome must land in exactly one bucket, or the summary under-reports what the
        // scan actually did: the buckets plus the one device found have to add up to `checked`.
        XCTAssertEqual(tally.refused + tally.notADB + tally.denied + tally.unroutable
                       + tally.timedOut + tally.silent + 1, tally.checked)
    }

    func testTallyMergeIsAdditive() {
        var seeds = ProbeTally()
        seeds.record(.failed(.refused))
        var sweep = ProbeTally()
        sweep.record(.failed(.timedOut))
        sweep.record(.failed(.timedOut))
        sweep.record(.found(TVProbeResult(host: "192.168.1.25", port: 5555,
                                          model: nil, trust: .needsApproval)))

        let total = seeds.merged(with: sweep)
        XCTAssertEqual(total.checked, 4)
        XCTAssertEqual(total.refused, 1)
        XCTAssertEqual(total.timedOut, 2)
        // Merging must not fold one side's zero over the other's count.
        XCTAssertEqual(seeds.merged(with: sweep), total)
        XCTAssertEqual(sweep.merged(with: seeds).checked, total.checked)
    }

    // MARK: - Summary wording

    func testSummaryDistinguishesClosedPortsFromSilence() {
        var summary = ScanSummary()
        summary.subnet = "192.168.1"
        summary.found = 0
        var tally = ProbeTally()
        for _ in 0 ..< 254 { tally.record(.failed(.timedOut)) }
        summary.tally = tally
        let silent = summary.describe()

        var noisy = summary
        var noisyTally = ProbeTally()
        for _ in 0 ..< 250 { noisyTally.record(.failed(.timedOut)) }
        for _ in 0 ..< 4 { noisyTally.record(.failed(.refused)) }
        noisy.tally = noisyTally

        XCTAssertTrue(silent.contains("192.168.1.0/24"), silent)
        XCTAssertTrue(silent.contains("254 checked"), silent)
        // 250 silent + 4 refused hosts must not read the same as 254 silent ones.
        XCTAssertNotEqual(silent, noisy.describe())
        XCTAssertTrue(noisy.describe().contains("port 5555 closed"), noisy.describe())
        XCTAssertTrue(noisy.describe().contains("4"), noisy.describe())
    }

    func testSummaryReportsDeniedPermissionAheadOfSilence() {
        var summary = ScanSummary()
        var tally = ProbeTally()
        for _ in 0 ..< 10 { tally.record(.failed(.denied)) }
        summary.tally = tally
        XCTAssertTrue(summary.describe().contains("permission"), summary.describe())
    }

    func testSummaryExplainsATotallySilentScan() {
        // The first scan on a fresh install looks exactly like this: every socket parked in
        // `.waiting` behind the local-network alert until the deadline. The summary has to
        // hint at the prompt rather than leave the user staring at "0 adb".
        var summary = ScanSummary()
        summary.subnet = "192.168.1"
        var tally = ProbeTally()
        for _ in 0 ..< 254 { tally.record(.failed(.timedOut)) }
        summary.tally = tally
        let text = summary.describe()
        XCTAssertTrue(text.contains("nothing answered"), text)
        XCTAssertTrue(text.contains("Local Network"), text)
    }

    func testSummaryWithNoSubnetStillReads() {
        var summary = ScanSummary()
        summary.subnet = nil
        XCTAssertTrue(summary.describe().contains("the network"), summary.describe())
    }

    // MARK: - Results

    func testProbeResultIdentityAndNaming() {
        let named = TVProbeResult(host: "192.168.1.25", port: 5555,
                                 model: "KD-49X8000C", trust: .trusted)
        XCTAssertEqual(named.displayName, "KD-49X8000C")
        XCTAssertEqual(named.id, "192.168.1.25:5555")
        XCTAssertFalse(named.requiresApproval)

        let anonymous = TVProbeResult(host: "192.168.1.25", port: 5555,
                                      model: nil, trust: .needsApproval)
        XCTAssertEqual(anonymous.displayName, "Android TV")
        XCTAssertTrue(anonymous.requiresApproval)

        // The TV's banner sometimes reports an empty model field.
        let blank = TVProbeResult(host: "192.168.1.25", port: 5555, model: "", trust: .trusted)
        XCTAssertEqual(blank.displayName, "Android TV")
    }

    func testProbeResultNameFallsBackToTheHostForOtherPorts() {
        let other = TVProbeResult(host: "192.168.1.25", port: 5037, model: nil, trust: .trusted)
        XCTAssertEqual(other.displayName, "adb on 192.168.1.25")
    }

    // MARK: - Blocks

    func testEveryBlockExplainsItself() {
        for block in [TVDiscoveryBlock.noWiFi, .localNetworkDenied] {
            XCTAssertFalse(block.message.isEmpty)
        }
        // The permission message has to name the exact switch, or it is not actionable.
        XCTAssertTrue(TVDiscoveryBlock.localNetworkDenied.message.contains("Local Network"),
                      TVDiscoveryBlock.localNetworkDenied.message)
    }

    // MARK: - Service declarations

    /// The app bundle's two declarations, when the test host is the app. `nil` for an
    /// un-hosted test bundle, in which case the check below is skipped rather than failed --
    /// the CI job asserts the same thing against the built .app with PlistBuddy, which is the
    /// authoritative check.
    private var appDeclaration: (services: [String], description: String)? {
        for bundle in [Bundle(for: TVRemoteController.self), Bundle.main] {
            guard let services = bundle.object(forInfoDictionaryKey: "NSBonjourServices") as? [String]
            else { continue }
            let description = bundle.object(forInfoDictionaryKey: "NSLocalNetworkUsageDescription")
                as? String ?? ""
            return (services, description)
        }
        return nil
    }

    func testBrowsedServiceTypesAreDeclaredInInfoPlist() throws {
        // iOS refuses to browse a type missing from NSBonjourServices, and treats an empty
        // array as a deny-all list -- a failure that looks exactly like an empty network.
        guard let declared = appDeclaration else {
            throw XCTSkip("app Info.plist not reachable from this test bundle")
        }
        XCTAssertFalse(declared.services.isEmpty, "an empty NSBonjourServices denies every browse type")
        for type in TVDiscovery.serviceTypes {
            XCTAssertTrue(declared.services.contains(type), "\(type) is browsed but not declared")
        }
        XCTAssertFalse(declared.description.isEmpty,
                       "NSLocalNetworkUsageDescription is required or the alert has no text")
    }
}
