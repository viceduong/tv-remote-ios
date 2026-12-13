//
//  TVCommands.swift
//  TVRemote
//
//  The exact shell lines the app puts on the wire, kept pure so they can be read and
//  checked against D:/plex-tv/TV-DRIVING.md without opening a socket.
//
//  Everything goes through `adb shell`, which on Android 7 runs the command in a pty as
//  the `shell` user. Two consequences drive the code below:
//
//    * quoting matters — the argument crosses two parsers (adb's service split and sh's
//      word splitting), so every user-supplied string is single-quoted with `'\''` escapes;
//    * `input text` has no escape for a space, it wants the literal two characters `%s`.
//

import Foundation

enum TVCommands {

    // MARK: - Keys

    static func keyEvent(_ key: TVKey) -> String {
        "input keyevent \(key.rawValue)"
    }

    /// Repeated key presses have to be paced: the TV is a 1.5 GB 2015 SoC and drops events
    /// that arrive faster than its input pipeline drains.
    static func keyEvent(_ key: TVKey, times count: Int) -> String {
        Array(repeating: key.rawValue, count: max(1, count))
            .map { "input keyevent \($0)" }
            .joined(separator: "; ")
    }

    static func text(_ value: String) -> String {
        "input text \(shellQuote(value.replacingOccurrences(of: " ", with: "%s")))"
    }

    // MARK: - Apps

    static func launch(_ package: String) -> String {
        "monkey -p \(package) -c android.intent.category.LEANBACK_LAUNCHER 1"
    }

    static func forceStop(_ package: String) -> String {
        "am force-stop \(package)"
    }

    static func open(uri: String, package: String) -> String {
        "am start -a android.intent.action.VIEW -d \(shellQuote(uri)) \(package)"
    }

    // MARK: - State

    /// `mResumedActivity: ActivityRecord{… u0 com.plexapp.android/.MainActivity t12}`
    static let foregroundActivity = "dumpsys activity activities | grep mResumedActivity"

    /// `mWakefulness=Awake`
    static let wakefulness = "dumpsys power | grep mWakefulness"

    /// `state=PlaybackState {state=3, position=4909000, …}` — 3 playing, 2 paused.
    static let playbackState = "dumpsys media_session | grep -m1 'state=PlaybackState'"

    static func screencap(_ path: String) -> String {
        "screencap -p \(shellQuote(path))"
    }

    /// One round trip instead of three: the TV's input/`dumpsys` path is slow enough that
    /// splitting the readout costs about a second per refresh.
    static let stateDump = [
        "echo @F; \(foregroundActivity)",
        "echo @W; \(wakefulness)",
        "echo @P; \(playbackState)",
    ].joined(separator: "; ")

    struct State: Sendable, Equatable {
        var foreground: String?
        var wakefulness: String?
        var playback: String?

        static let empty = State(foreground: nil, wakefulness: nil, playback: nil)
    }

    /// The two `mWakefulness=` values that matter, so the remote session and the shell agree on
    /// the words. The TV's own dump uses these spellings.
    static let awake = "Awake"
    static let asleep = "Asleep"

    /// Re-syncing the clock is the documented fix for Plex losing HTTPS after a power cut.
    static let resyncClock = "settings put global auto_time 0; settings put global auto_time 1"

    // MARK: - Parsing

    /// Pulls `com.plexapp.android` out of the `dumpsys activity activities` line.
    static func parseForeground(_ output: String) -> String? {
        guard let marker = output.range(of: "u0 ") else { return nil }
        let after = output[marker.upperBound...]
        guard let slash = after.firstIndex(of: "/") else { return nil }
        let package = after[after.startIndex ..< slash].trimmingCharacters(in: .whitespaces)
        return package.isEmpty ? nil : package
    }

    /// `mWakefulness=Awake`
    static func parseWakefulness(_ output: String) -> String? {
        guard let equals = output.firstIndex(of: "=") else { return nil }
        let value = output[output.index(after: equals)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// `state=3` from a media-session dump, mapped to something a human reads.
    ///
    /// The line it arrives on reads `state=PlaybackState {state=3, …}`, so the first `state=`
    /// belongs to the type name, not the value: only an occurrence followed by a digit counts.
    static func parsePlayback(_ output: String) -> String? {
        var cursor = output.startIndex
        while let range = output.range(of: "state=", range: cursor ..< output.endIndex) {
            let rest = output[range.upperBound...]
            if let first = rest.first, first.isNumber {
                let digits = String(rest.prefix { $0.isNumber })
                switch digits {
                case "2": return "Paused"
                case "3": return "Playing"
                case "6": return "Buffering"
                default: return "State \(digits)"
                }
            }
            cursor = range.upperBound
        }
        return nil
    }

    /// Splits the three-section `stateDump` back into fields.
    static func parseState(_ output: String) -> State {
        var state = State.empty
        var section = ""
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = line.trimmingCharacters(in: .whitespaces)
            switch text {
            case "@F": section = "F"
            case "@W": section = "W"
            case "@P": section = "P"
            case "": continue
            default:
                switch section {
                case "F": state.foreground = state.foreground ?? parseForeground(text)
                case "W": state.wakefulness = state.wakefulness ?? parseWakefulness(text)
                case "P": state.playback = state.playback ?? parsePlayback(text)
                default: break
                }
            }
        }
        return state
    }

    // MARK: - Quoting

    /// Wraps `value` in single quotes for `sh`, escaping embedded quotes the only way a
    /// single-quoted string allows: close, emit an escaped quote, reopen.
    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
