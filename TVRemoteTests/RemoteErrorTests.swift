//
//  RemoteErrorTests.swift
//  TVRemoteTests
//
//  The failure text is the only thing that explains a failed connection, so it is pinned here:
//  each sentence is written once and prefixed once, and the verdict names pairing when the TV
//  answered by refusing rather than by staying quiet.
//
//  A report that reached a person as "No answer from the TV: No answer from the TV: the handshake
//  with the TV did not finish" is why the first test exists: the link and the app error both
//  prefixed the same clause, and the doubled line read like a bug in the message rather than in
//  the pairing.
//

import Network
import XCTest
@testable import TVRemote

final class RemoteErrorTests: XCTestCase {
    func testTheTransportClausesCarryNoSentenceOfTheirOwn() {
        XCTAssertEqual(LinkError.timeout("the handshake with the TV did not finish").errorDescription,
                       "the handshake with the TV did not finish")
        XCTAssertEqual(LinkError.refused("Connection refused").errorDescription, "Connection refused")
        XCTAssertEqual(LinkError.closed("the TV hung up").errorDescription, "the TV hung up")
        XCTAssertEqual(LinkError.unusable("the connection is not open").errorDescription,
                       "the connection is not open")
    }

    func testTheNoAnswerSentenceIsPrefixedOnce() {
        let link = LinkError.timeout("the handshake with the TV did not finish")
        let text = GoogleTVRemote.failure(for: link).localizedDescription

        XCTAssertEqual(text, "No answer from the TV: the handshake with the TV did not finish")
        XCTAssertEqual(text.components(separatedBy: "No answer").count - 1, 1,
                       "the sentence must not be prefixed twice")
    }

    func testARefusalIsNamedAsARefusal() {
        let text = GoogleTVRemote.failure(for: LinkError.refused("Connection refused")).localizedDescription
        XCTAssertEqual(text, "The TV refused the connection: Connection refused")
    }

    func testAnErrorThatAlreadyCarriesWordingIsNotRewritten() {
        let already = GoogleTVError.needsPairing("Pair the TV, then try again.")
        XCTAssertEqual(GoogleTVRemote.failure(for: already).localizedDescription, "Pair the TV, then try again.")
    }

    func testATLSAlertIsTheTVRefusingAndSendsTheUserToPairing() {
        // The TV answered, then aborted the handshake: that is an unrecognised certificate, not a
        // dead host, so neither branch may talk about the network.
        let alert = LinkError.tls(-9846)
        XCTAssertTrue(GoogleTVRemote.isTLSRefusal(alert))

        let text = GoogleTVRemote.verdict(after: alert, pairPortAnswers: false).localizedDescription
        XCTAssertTrue(text.contains("refused the secure session"), text)
        XCTAssertTrue(text.contains("pairing"), text)
        XCTAssertFalse(text.hasPrefix("No answer from the TV"), text)
    }

    func testAQuietFailureWithAnAnsweringPairPortIsAPairingProblem() {
        let quiet = LinkError.timeout("the handshake with the TV did not finish")
        XCTAssertFalse(GoogleTVRemote.isTLSRefusal(quiet))

        let text = GoogleTVRemote.verdict(after: quiet, pairPortAnswers: true).localizedDescription
        XCTAssertTrue(text.contains("does not recognise this iPhone"), text)
    }

    func testAQuietFailureWithASilentPairPortIsNoAnswer() {
        let quiet = LinkError.timeout("the handshake with the TV did not finish")
        let text = GoogleTVRemote.verdict(after: quiet, pairPortAnswers: false).localizedDescription
        XCTAssertEqual(text, "No answer from the TV: the handshake with the TV did not finish")
    }

    // MARK: - What iOS said while it withheld the socket

    func testAParkedSocketNamesTheCodeIOSGaveIt() {
        let described = GoogleTVLink.describe(.posix(.EACCES))
        XCTAssertTrue(described.contains("POSIX 13"), described)
        XCTAssertTrue(described.contains("Permission denied"), described)
        XCTAssertTrue(GoogleTVLink.isPermissionRefusal(.posix(.EACCES)))
        XCTAssertTrue(GoogleTVLink.isPermissionRefusal(.posix(.EPERM)))
        // A route that has not come up yet parks the same way and must not be read as a refusal:
        // it clears by itself as soon as the phone is back on the network.
        XCTAssertFalse(GoogleTVLink.isPermissionRefusal(.posix(.EHOSTUNREACH)))
        XCTAssertFalse(GoogleTVLink.isPermissionRefusal(.dns(-65554)))
    }

    func testAPermissionWaitIsNotReportedAsTheTVBeingQuiet() {
        // What the link says when the deadline passes on a socket iOS parked for its permission
        // alert: the sentence still carries the clause, and the reason after it.
        let detail = "the handshake with the TV did not finish (iOS kept the connection parked: "
            + GoogleTVLink.describe(.posix(.EACCES)) + ")"
        let text = GoogleTVRemote.failure(for: LinkError.timeout(detail)).localizedDescription
        XCTAssertTrue(text.hasPrefix("No answer from the TV: the handshake with the TV did not finish"), text)
        XCTAssertTrue(text.contains("POSIX 13"), text)

        // And what the app says instead when the wait was the permission itself: no probe, no
        // prefix, and the switch named.
        let verdict = GoogleTVRemote.localNetworkBlocked.localizedDescription
        XCTAssertFalse(verdict.hasPrefix("No answer from the TV"), verdict)
        XCTAssertTrue(verdict.contains("Local Network"), verdict)
        XCTAssertTrue(verdict.contains("Settings"), verdict)
    }
}
