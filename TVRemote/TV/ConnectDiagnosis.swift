//
//  ConnectDiagnosis.swift
//  TVRemote
//
//  A failure is only worth anything if it can be read.
//
//  The only place a connect error reached the user was the status pill, which is one line with
//  `.truncationMode(.middle)` — so "The TV stopped responding (the TV did not answer the
//  connection request)." arrived on screen as "The TV stopped connection request.." and every
//  diagnosis since has been guesswork against a sentence nobody could finish reading.
//
//  So a failure is composed here instead, in the order that a reader needs it:
//
//      1. what the session said went wrong,
//      2. what the socket could report about itself (route, interface),
//      3. what the phone can still see of the TV, probed immediately afterwards.
//
//  Step 3 is the decisive one. It separates "the TV is refusing us" — a setting on the TV, a
//  dialog to accept — from "these packets never reach the TV", which is a network or permission
//  problem on the phone and is not fixable from the TV's menus.
//

import Foundation

/// Collects the notes `ADBDevice` emits while connecting.
///
/// The device reports from its own actor, and the controller reads the notes once, in order, when
/// it composes a failure. Locking rather than hopping to the main actor keeps the order the device
/// produced them in, which is the whole reason for keeping them.
final class ConnectNotes: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        lines.append(line)
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}

/// Turns a failure plus a follow-up probe into advice.
enum ConnectDiagnosis {

    /// What to do next, given what this iPhone can still see of the TV.
    ///
    /// Each branch names the single thing that would change the outcome, because the two failure
    /// families look identical on screen and want opposite responses: reach the TV and fix a
    /// setting on it, or stop reaching it at all and fix the phone's network.
    static func verdict(host: String, outcome: TVProbeOutcome) -> String {
        switch outcome {
        case .found(let result):
            switch result.trust {
            case .trusted:
                return "\(host) still answers adb from this iPhone and already trusts this key, "
                    + "so the socket reaches the TV. Retry; if it fails again, restart Network "
                    + "debugging on the TV."
            case .needsApproval:
                return "\(host) answers adb from this iPhone and is waiting for approval. Accept "
                    + "the dialog on the TV (tick “Always allow”), then connect again."
            }

        case .failed(.denied):
            return "Local Network access is off, so the follow-up check could not run at all. "
                + "Turn it on in Settings ▸ TV Remote ▸ Local Network."

        case .failed(.refused):
            return "\(host) is up but nothing listens on 5555, so turn on Developer options ▸ "
                + "Network debugging on the TV."

        case .failed(.unroutable):
            return "This iPhone has no route to \(host). It is on another network, or a VPN is "
                + "carrying that subnet away — join the TV's Wi-Fi and retry."

        case .failed(.notADB):
            return "Something answers at \(host) but does not speak adb, so \(host) is probably "
                + "no longer the TV. Scan again for its current address."

        case .failed(.timedOut):
            return "Nothing answered \(host):5555 from this iPhone, even though a socket opened "
                + "to it — which is what a VPN or a blocked local network looks like. Check for a "
                + "VPN profile on the phone, then retry."
        }
    }

    /// Emitted 20 s into the approval wait, while the user is still watching the TV.
    ///
    /// The dialog is not the only thing that can fail here: adbd hands the key to SystemServer
    /// over a socket, and if that side is not listening the key goes nowhere — same absence of a
    /// dialog, same silence. Toggling Network debugging restarts adbd and re-registers it.
    static let noDialogHint = "No approval dialog on the TV after 20 s. If none appears, turn "
        + "Developer options ▸ Network debugging off and on again, then connect again."

    /// The block of text the failure card shows.
    static func compose(error: String, notes: [String], verdict: String?) -> String {
        var lines = [error]
        lines.append(contentsOf: notes)
        if let verdict { lines.append(verdict) }
        return lines.joined(separator: "\n")
    }

    /// Whether a failed connect is worth a follow-up probe. Nothing the probe can see would
    /// improve these: the socket was never the problem.
    static func wantsProbe(for error: Error) -> Bool {
        guard let error = error as? ADBError else { return true }
        switch error {
        case .authenticationRejected, .keyUnavailable, .notConnected:
            return false
        default:
            return true
        }
    }
}
