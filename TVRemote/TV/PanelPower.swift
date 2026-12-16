//
//  PanelPower.swift
//  TVRemote
//
//  Which key actually moves the KD-49X8000C's panel, and when pressing it would be wrong.
//
//  The remote protocol carries a dedicated pair of codes — `KEYCODE_WAKEUP` (224) and
//  `KEYCODE_SLEEP` (223) — and Android 7 declares both, so the obvious implementation is to
//  send them. Measured on this BRAVIA over the paired 6466 session (2026-12-17):
//
//    * `KEYCODE_WAKEUP` does nothing from the half-awake network-standby state that Wake-on-LAN
//      leaves the TV in, and `KEYCODE_SLEEP` does nothing from a TV that is fully on: `is_on`
//      never moves in either direction, though the TV answers the frame without an error.
//    * `KEYCODE_POWER` (26) does move the panel. It took about three seconds in both
//      directions — off from `is_on == true`, on from `is_on == false`.
//
//  `KEYCODE_POWER` toggles, so the intent alone cannot decide to press it: the press is only
//  right when the TV's own report says it moves the panel towards the requested state. Pressed
//  while the TV already sits there, it would do the opposite — so `key(for:wakefulness:)`
//  answers nil, and the caller says there was nothing to do. The same nil is the only honest
//  answer before the TV has reported its power at all: a coin-flip toggle is worse than a
//  sentence asking to try again.
//

import Foundation

enum PanelPower {
    enum Move {
        case wake
        case sleep
    }

    /// The key to press to move the panel the way `move` asks, or nil when there is nothing to
    /// press. `wakefulness` is the TV's own last report, in the spelling `TVCommands` uses.
    static func key(for move: Move, wakefulness: String?) -> TVKey? {
        switch (move, wakefulness) {
        case (.wake, TVCommands.asleep): return .power
        case (.sleep, TVCommands.awake): return .power
        default: return nil
        }
    }

    /// Why `key(for:wakefulness:)` came back nil, worded for the console.
    static func nothingToDo(for move: Move, wakefulness: String?) -> String {
        switch wakefulness {
        case TVCommands.awake:
            return "The TV is already awake."
        case TVCommands.asleep:
            return "The TV is already asleep."
        default:
            return "The TV has not said whether it is on yet — give it a moment and try again."
        }
    }
}
