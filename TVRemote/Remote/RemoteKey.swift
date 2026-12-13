//
//  RemoteKey.swift
//  TVRemote
//
//  `TVKey` speaks adb's vocabulary (`KEYCODE_DPAD_UP`), which is a name. The remote service
//  injects numbers, so each key needs its Android keycode — the same numbers `KeyEvent` uses,
//  taken from the `RemoteKeyCode` enum the TV's service declares.
//
//  The mapping lives in one table rather than in `TVKey` itself, because `TVKey` is the adb
//  vocabulary and its raw values are what `input keyevent` wants. Keeping the numbers here
//  means the two transports cannot disagree about a key: a name resolves through the same
//  table the tests check, and a key with no entry is reported instead of silently doing
//  nothing.
//

import Foundation

/// Android `KeyEvent` codes, by their `KEYCODE_`-less name.
enum AndroidKeyCode {
    static let numbers: [String: Int32] = [
        // Navigation
        "DPAD_UP": 19,
        "DPAD_DOWN": 20,
        "DPAD_LEFT": 21,
        "DPAD_RIGHT": 22,
        "DPAD_CENTER": 23,
        "BACK": 4,
        "HOME": 3,
        "MENU": 82,
        "INFO": 165,
        "SETTINGS": 176,
        "SEARCH": 84,
        "GUIDE": 172,
        "TV_INPUT": 178,
        "TV": 170,
        "ENTER": 66,
        "DEL": 67,

        // Transport
        "MEDIA_PLAY_PAUSE": 85,
        "MEDIA_PLAY": 126,
        "MEDIA_PAUSE": 127,
        "MEDIA_STOP": 86,
        "MEDIA_NEXT": 87,
        "MEDIA_PREVIOUS": 88,
        "MEDIA_REWIND": 89,
        "MEDIA_FAST_FORWARD": 90,

        // Volume / power
        "VOLUME_UP": 24,
        "VOLUME_DOWN": 25,
        "VOLUME_MUTE": 164,
        "POWER": 26,
        "WAKEUP": 224,
        "SLEEP": 223,
    ]

    /// Resolves an adb-style name, with or without the `KEYCODE_` prefix.
    static func number(for name: String) -> Int32? {
        let bare = name.hasPrefix("KEYCODE_") ? String(name.dropFirst("KEYCODE_".count)) : name
        return numbers[bare]
    }
}

extension TVKey {
    /// The keycode to inject over the remote protocol, or nil when this key has no equivalent
    /// there. Nil is a reported failure, never a silent no-op.
    var remoteKeyCode: Int32? { AndroidKeyCode.number(for: rawValue) }
}
