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

    /// Which session failed. The probe can only speak one language — adb on 5555 — so its answer
    /// has to be read differently depending on what was actually being opened. A TV that answers
    /// adb and waits for an approval dialog is *reachable*, which is all the probe is asked; that
    /// dialog has nothing to do with the remote session, and telling someone to accept it when
    /// the remote port is the one that refused sends them to the wrong screen.
    enum Transport {
        /// The Google TV remote session on 6466 — what the app is for.
        case remote
        /// The adb shell on 5555 — needed by a few commands, opened on demand.
        case shell
    }

    /// What to do next, given what this iPhone can still see of the TV.
    ///
    /// Each branch names the single thing that would change the outcome, because the two failure
    /// families look identical on screen and want opposite responses: reach the TV and fix a
    /// setting on it, or stop reaching it at all and fix the phone's network.
    /// - Parameters:
    ///   - adbPort: the port the follow-up probe actually dialled, so the sentence names the
    ///     door that was knocked on rather than the protocol's default.
    ///   - remotePort: the remote session's port, which the probe never touches but the advice
    ///     about it does.
    ///   - isLocal: whether the host is on this phone's own network. A public name is not, and
    ///     telling somebody dialling one to "join the TV's Wi-Fi" would send them to a network
    ///     that cannot reach it.
    static func verdict(host: String,
                        outcome: TVProbeOutcome,
                        transport: Transport = .shell,
                        adbPort: UInt16 = TVDiscovery.adbPort,
                        remotePort: UInt16 = TVEndpoint.defaultRemotePort,
                        isLocal: Bool = true) -> String {
        let adb = "\(adbPort)"
        let remote = "\(remotePort)"
        switch outcome {
        case .found(let result):
            switch (transport, result.trust) {
            case (.remote, _):
                return "\(host) is up — it answers on \(adb), so the packets do reach the TV. "
                    + "The remote service on \(remote) did not answer: check that the TV accepts "
                    + "remote control over the network (its Remote start setting), then connect "
                    + "again."
            case (.shell, .trusted):
                return "\(host) still answers adb from this iPhone and already trusts this key, "
                    + "so the socket reaches the TV. Retry; if it fails again, restart Network "
                    + "debugging on the TV."
            case (.shell, .needsApproval):
                return "\(host) answers adb from this iPhone and is waiting for approval. Accept "
                    + "the dialog on the TV (tick “Always allow”), then connect again."
            }

        case .failed(.denied):
            return "Local Network access is off, so the follow-up check could not run at all. "
                + "Turn it on in Settings ▸ TV Remote ▸ Local Network."

        case .failed(.refused):
            if case .remote = transport {
                return "\(host) is up but nothing listens on \(adb), so the TV cannot be read "
                    + "more closely from here — connect again, and if the remote port keeps "
                    + "refusing, pair this iPhone with the TV."
            }
            return "\(host) is up but nothing listens on \(adb), so turn on Developer options ▸ "
                + "Network debugging on the TV."

        case .failed(.unroutable):
            if !isLocal {
                return "This iPhone has no route to \(host). Either the phone has no working "
                    + "internet connection, or the name no longer points at the TV — check the "
                    + "phone's connection and that the address is still right, then retry."
            }
            return "This iPhone has no route to \(host). It is on another network, or a VPN is "
                + "carrying that subnet away — join the TV's Wi-Fi and retry."

        case .failed(.notADB):
            return "Something answers at \(host) but does not speak adb, so \(host) is probably "
                + "no longer the TV. Scan again for its current address."

        case .failed(.timedOut):
            // Not "a socket opened to it": nothing opened. The old wording asserted a
            // connection the probe never had, and then blamed the phone's network for it, which
            // sent a user looking for a VPN profile that was never there. Nothing connected at
            // all is exactly what a BRAVIA in standby looks like, so standby is named first.
            if !isLocal {
                if case .remote = transport {
                    return "Nothing connected to \(host):\(adb) either, so no part of that "
                        + "address answered this iPhone. Over the internet the usual causes are "
                        + "the TV being off or asleep, or the port forward to \(remote) not being "
                        + "up — wake the TV and check that the address still forwards to it."
                }
                return "Nothing connected to \(host):\(adb), so no part of that address "
                    + "answered this iPhone. The TV is off or in standby, or its port forward is "
                    + "not up: wake the TV first, then check the forward."
            }
            if case .remote = transport {
                return "Nothing connected to \(host):\(adb) either, so no part of that address "
                    + "answered this iPhone. The usual cause is that the TV is asleep — its Wi-Fi "
                    + "sleeps with it — so wake it (Wake, on the connect screen) and retry. If it "
                    + "is awake, then check the phone for a VPN profile."
            }
            return "Nothing connected to \(host):\(adb), so no part of that address answered this "
                + "iPhone. The TV is off or in standby with its network asleep, or this phone's "
                + "traffic is not reaching it: wake the TV first, then check for a VPN profile."

        case .failed(.silent):
            // The connection was accepted, so every "you cannot reach the TV" explanation is
            // wrong here; what is missing is an answer, not a route. What the probe measured is
            // the adb port going quiet, so that is all this may report: the remote port is
            // named as the next thing to check, not as something observed to have failed.
            if case .remote = transport {
                return "\(host) accepted a connection on \(adb) and then said nothing, so the "
                    + "address is live and this iPhone's packets do reach it — the silence is "
                    + "adbd's, not the network's. The remote session this app uses runs on "
                    + "\(remote) instead: check that the TV accepts remote control over the "
                    + "network (its Remote start setting), then pair this iPhone with it."
            }
            return "\(host) accepted a connection on \(adb) but never answered the adb handshake, "
                + "which is what adbd looks like when it has stopped serving: turn Developer "
                + "options ▸ Network debugging off and on again, then retry."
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
        // iOS withheld the network, so anything the probe dialled would be withheld too: the
        // verdict is already known and a second measurement would only add noise.
        if let remote = error as? GoogleTVError, case .blocked = remote { return false }
        guard let error = error as? ADBError else { return true }
        switch error {
        case .authenticationRejected, .keyUnavailable, .notConnected:
            return false
        default:
            return true
        }
    }
}
