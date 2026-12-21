//
//  ConnectDiagnosisTests.swift
//  TVRemoteTests
//
//  The failure text is the only thing that ever explains a failed connection, so its shape is
//  pinned here: the error first, the device's notes in the order it produced them, the verdict
//  last. Swapping those is how a diagnosis stops being a diagnosis.
//

import XCTest
@testable import TVRemote

final class ConnectDiagnosisTests: XCTestCase {

    private let host = "192.168.1.24"

    private func found(_ trust: TVProbeResult.Trust) -> TVProbeOutcome {
        .found(TVProbeResult(host: "192.168.1.24", port: 5555, model: "BRAVIA", trust: trust))
    }

    // MARK: - Verdicts

    /// Every outcome must name the one thing that would change it. "It failed" left the user with
    /// nothing to do; these are the actions.
    func testEveryOutcomeGivesAnAction() {
        let cases: [(TVProbeOutcome, String)] = [
            (found(.trusted), "still answers adb"),
            (found(.needsApproval), "waiting for approval"),
            (.failed(.denied), "Local Network"),
            (.failed(.refused), "Network debugging"),
            (.failed(.unroutable), "no route"),
            (.failed(.notADB), "does not speak adb"),
            (.failed(.timedOut), "VPN"),
            (.failed(.silent), "never answered")
        ]
        for (outcome, expected) in cases {
            let verdict = ConnectDiagnosis.verdict(host: host, outcome: outcome)
            XCTAssertTrue(verdict.contains(expected),
                          "verdict for \(outcome) should mention \(expected), got: \(verdict)")
            XCTAssertTrue(verdict.contains(host) || outcome == .failed(.denied),
                          "verdict for \(outcome) should name the address (except when the "
                              + "permission blocked the probe): \(verdict)")
        }
    }

    /// The two families look identical on screen and want opposite fixes, so the wording has to
    /// separate them: reachable-but-refusing is a TV setting, unreachable is the phone's network.
    func testReachableAndUnreachableReadDifferently() {
        let reachable = ConnectDiagnosis.verdict(host: host, outcome: found(.trusted))
        let unreachable = ConnectDiagnosis.verdict(host: host, outcome: .failed(.timedOut))
        XCTAssertNotEqual(reachable, unreachable)
        XCTAssertTrue(reachable.contains("reaches the TV") || reachable.contains("socket"))
        XCTAssertTrue(unreachable.contains("Nothing connected"), unreachable)
    }

    /// A probe that never connected must not report that a socket opened, and one whose socket
    /// was accepted must not be told to look for a VPN. The old single `.timedOut` branch
    /// claimed both at once — "Nothing answered … even though a socket opened to it" — which is
    /// self-contradictory, wrong about the one fact the probe had measured, and sent a user
    /// hunting for a VPN profile while the TV was simply asleep.
    func testSilenceIsNotReportedAsAConnectionAndAbsenceIsNotBlamedOnTheVPN() {
        let absent = ConnectDiagnosis.verdict(host: host, outcome: .failed(.timedOut), transport: .remote)
        XCTAssertFalse(absent.contains("socket opened"), absent)
        XCTAssertTrue(absent.contains("asleep"), "standby is the commonest cause: \(absent)")

        let silent = ConnectDiagnosis.verdict(host: host, outcome: .failed(.silent), transport: .remote)
        XCTAssertNotEqual(absent, silent)
        XCTAssertTrue(silent.contains("6466"), silent)
        XCTAssertFalse(silent.contains("VPN"), silent)

        let silentShell = ConnectDiagnosis.verdict(host: host, outcome: .failed(.silent), transport: .shell)
        XCTAssertTrue(silentShell.contains("Network debugging"), silentShell)
        XCTAssertNotEqual(silentShell, silent)
    }

    /// The probe only speaks adb, so a remote-session failure must not be answered with advice
    /// about an adb dialog: accepting the TV's debugging prompt cannot authorise the remote
    /// service, and a reader who follows it ends up on a screen that changes nothing.
    func testARemoteFailureIsNotAnsweredWithAnADBDialog() {
        let remote = ConnectDiagnosis.verdict(host: host, outcome: found(.needsApproval),
                                             transport: .remote)
        XCTAssertFalse(remote.contains("waiting for approval"), remote)
        XCTAssertTrue(remote.contains("reach"), "the probe's one useful fact is reachability: \(remote)")

        let shell = ConnectDiagnosis.verdict(host: host, outcome: found(.needsApproval),
                                            transport: .shell)
        XCTAssertTrue(shell.contains("waiting for approval"), shell)
        XCTAssertNotEqual(remote, shell)
    }

    /// Nothing listening on 5555 is a reason to enable Network debugging when a shell was wanted,
    /// and merely a missing second opinion when the remote session was.
    func testAnUnprobeableTVIsNotToldToEnableADBNeedlessly() {
        let remote = ConnectDiagnosis.verdict(host: host, outcome: .failed(.refused), transport: .remote)
        XCTAssertFalse(remote.contains("Network debugging"), remote)
        let shell = ConnectDiagnosis.verdict(host: host, outcome: .failed(.refused), transport: .shell)
        XCTAssertTrue(shell.contains("Network debugging"), shell)
    }

    // MARK: - The internet

    /// Over the internet "join the TV's Wi-Fi" is advice that cannot work: the public name is
    /// not on any Wi-Fi this phone can join, and the thing to check is the phone's connection
    /// or the forward that carries the name to the TV.
    func testAnInternetFailureDoesNotTellTheUserToJoinTheTVsWiFi() {
        let unroutable = ConnectDiagnosis.verdict(host: "tv.2031.lol",
                                                 outcome: .failed(.unroutable),
                                                 isLocal: false)
        XCTAssertFalse(unroutable.contains("Wi-Fi"), unroutable)
        XCTAssertTrue(unroutable.contains("tv.2031.lol"), unroutable)
        XCTAssertNotEqual(unroutable,
                          ConnectDiagnosis.verdict(host: "tv.2031.lol", outcome: .failed(.unroutable)))

        let timedOut = ConnectDiagnosis.verdict(host: "tv.2031.lol",
                                               outcome: .failed(.timedOut),
                                               transport: .remote,
                                               isLocal: false)
        XCTAssertFalse(timedOut.contains("asleep — its Wi-Fi sleeps with it"), timedOut)
        XCTAssertTrue(timedOut.contains("forward"), timedOut)
    }

    /// The sentences name the ports that were actually dialled, not the protocol's defaults.
    func testTheVerdictNamesThePortsThatWereUsed() {
        let refused = ConnectDiagnosis.verdict(host: "tv.2031.lol",
                                              outcome: .failed(.refused),
                                              transport: .shell,
                                              adbPort: 25555)
        XCTAssertTrue(refused.contains("25555"), refused)
        XCTAssertFalse(refused.contains("on 5555"), refused)

        let remoteRefused = ConnectDiagnosis.verdict(host: "tv.2031.lol",
                                                    outcome: .failed(.refused),
                                                    transport: .remote,
                                                    adbPort: 25555,
                                                    remotePort: 16466)
        XCTAssertTrue(remoteRefused.contains("25555"), remoteRefused)
    }

    // MARK: - Composition

    func testComposeKeepsTheOrderErrorThenNotesThenVerdict() {
        let text = ConnectDiagnosis.compose(
            error: "The TV stopped responding (the TV did not answer the connection request).",
            notes: ["Socket opened to 192.168.1.24:5555 from 192.168.1.42:51000 over Wi-Fi"],
            verdict: "Nothing answered 192.168.1.24:5555 from this iPhone.")

        let lines = text.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].hasPrefix("The TV stopped responding"))
        XCTAssertTrue(lines[1].hasPrefix("Socket opened"))
        XCTAssertTrue(lines[2].hasPrefix("Nothing answered"))
    }

    /// No probe means no verdict — and no stray blank line where one would have been.
    func testComposeWithoutVerdictHasNoEmptyLastLine() {
        let text = ConnectDiagnosis.compose(error: "The TV refused this key.", notes: [], verdict: nil)
        XCTAssertEqual(text, "The TV refused this key.")
    }

    func testComposeWithNoNotesStillReadsAsTwoLines() {
        let text = ConnectDiagnosis.compose(error: "boom", notes: [], verdict: "try again")
        XCTAssertEqual(text, "boom\ntry again")
    }

    // MARK: - Notes

    /// The notes are written from the device's own actor and read once on the main actor, so the
    /// order they were produced in is the contract, not an accident.
    func testNotesKeepTheOrderTheyWereAppendedIn() {
        let notes = ConnectNotes()
        for index in 0..<50 {
            notes.append("note \(index)")
        }
        XCTAssertEqual(notes.all, (0..<50).map { "note \($0)" })
    }

    // MARK: - When not to probe

    /// Probing a rejected key solves nothing: the socket worked, the TV said no. The probe would
    /// only delay the one sentence that matters.
    func testProbeIsSkippedWhenTheSocketWasNeverTheProblem() {
        XCTAssertFalse(ConnectDiagnosis.wantsProbe(for: ADBError.authenticationRejected))
        XCTAssertFalse(ConnectDiagnosis.wantsProbe(for: ADBError.keyUnavailable("no keychain")))
        XCTAssertFalse(ConnectDiagnosis.wantsProbe(for: ADBError.notConnected))
    }

    /// iOS withholding the local network is already the verdict: a probe would park in exactly
    /// the same way, and waiting for it would only delay the sentence that names the switch.
    func testProbeIsSkippedWhenIOSWithheldTheNetwork() {
        XCTAssertFalse(ConnectDiagnosis.wantsProbe(for: GoogleTVRemote.localNetworkBlocked))
    }

    func testProbeRunsForEveryTransportFailure() {
        XCTAssertTrue(ConnectDiagnosis.wantsProbe(for: ADBError.timeout("no answer")))
        XCTAssertTrue(ConnectDiagnosis.wantsProbe(for: ADBError.io("cancelled")))
        XCTAssertTrue(ConnectDiagnosis.wantsProbe(for: ADBError.connectFailed("no route")))
        XCTAssertTrue(ConnectDiagnosis.wantsProbe(for: ADBError.protocolViolation("junk")))
    }

    // MARK: - Route

    /// A VPN over Wi-Fi reports Wi-Fi as its interface type, so asking `NWPath` "does this use
    /// Wi-Fi?" answers yes on the exact connection that is carrying the TV's subnet away. The
    /// note names interfaces instead, and a tunnel in the list has to be called out.
    func testTunnelInterfaceIsCalledOut() {
        let note = SocketRoute.describe(interfaces: ["en0", "utun3"])
        XCTAssertTrue(note.contains("utun3"), note)
        XCTAssertTrue(note.contains("tunnel"), note)
        XCTAssertTrue(note.contains("en0"), "the interfaces that are present still belong in the note: \(note)")
        XCTAssertNotEqual(note, SocketRoute.describe(interfaces: ["en0"]))
    }

    func testPlainWiFiIsNotDescribedAsATunnel() {
        let note = SocketRoute.describe(interfaces: ["en0"])
        XCTAssertTrue(note.contains("en0"), note)
        XCTAssertFalse(note.contains("tunnel"), note)
    }

    /// An empty path is a real answer — the socket was made before the phone had one — and it has
    /// to read as absence rather than as a bug in the app.
    func testNoInterfaceSaysSo() {
        XCTAssertTrue(SocketRoute.describe(interfaces: []).contains("no interface"))
    }

    func testTunnelKindsAreRecognised() {
        for name in ["utun0", "ipsec1", "ppp0", "tap2"] {
            XCTAssertTrue(SocketRoute.isTunnel(name), "\(name) is a tunnel")
        }
        for name in ["en0", "pdp_ip0", "lo0", "awdl0"] {
            XCTAssertFalse(SocketRoute.isTunnel(name), "\(name) is not a tunnel")
        }
    }

    // MARK: - Deadline

    /// The whole point of `Deadline`: a socket cancelled by its own watchdog reports a timeout,
    /// and a socket cancelled for any other reason does not. Conflating the two is what turned
    /// "we stopped waiting" into "the TV is slow".
    func testDeadlineReportsOnlyWhenItElapses() {
        let deadline = Deadline()
        XCTAssertFalse(deadline.hasElapsed)
        deadline.elapse()
        XCTAssertTrue(deadline.hasElapsed)
    }

    func testDeadlineIsSafeToElapseAndReadConcurrently() {
        let deadline = Deadline()
        DispatchQueue.concurrentPerform(iterations: 200) { _ in
            deadline.elapse()
            _ = deadline.hasElapsed
        }
        XCTAssertTrue(deadline.hasElapsed)
    }
}
