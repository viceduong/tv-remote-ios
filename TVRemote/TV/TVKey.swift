//
//  TVKey.swift
//  TVRemote
//
//  Keycodes go straight to `input keyevent`, exactly as `tv-launcher` / adb shell does.
//  Only keys the KD-49X8000C actually reacts to are listed.
//

import Foundation

enum TVKey: String, CaseIterable, Identifiable, Sendable {
    // Navigation
    case up = "KEYCODE_DPAD_UP"
    case down = "KEYCODE_DPAD_DOWN"
    case left = "KEYCODE_DPAD_LEFT"
    case right = "KEYCODE_DPAD_RIGHT"
    case center = "KEYCODE_DPAD_CENTER"
    case back = "KEYCODE_BACK"
    case home = "KEYCODE_HOME"
    case menu = "KEYCODE_MENU"
    case info = "KEYCODE_INFO"
    case settings = "KEYCODE_SETTINGS"
    case search = "KEYCODE_SEARCH"
    case guide = "KEYCODE_GUIDE"
    case tvInput = "KEYCODE_TV_INPUT"

    // Transport
    case playPause = "KEYCODE_MEDIA_PLAY_PAUSE"
    case play = "KEYCODE_MEDIA_PLAY"
    case pause = "KEYCODE_MEDIA_PAUSE"
    case stop = "KEYCODE_MEDIA_STOP"
    case next = "KEYCODE_MEDIA_NEXT"
    case previous = "KEYCODE_MEDIA_PREVIOUS"
    case rewind = "KEYCODE_MEDIA_REWIND"
    case fastForward = "KEYCODE_MEDIA_FAST_FORWARD"

    // Volume / power
    case volumeUp = "KEYCODE_VOLUME_UP"
    case volumeDown = "KEYCODE_VOLUME_DOWN"
    case volumeMute = "KEYCODE_VOLUME_MUTE"
    case power = "KEYCODE_POWER"
    /// An unambiguous on/off pair. `KEYCODE_POWER` toggles; these do not. Android 7 has both.
    case wake = "KEYCODE_WAKEUP"
    case sleep = "KEYCODE_SLEEP"

    var id: String { rawValue }

    /// Short caption used by the accessibility label and the console echo.
    var title: String {
        switch self {
        case .up: return "Up"
        case .down: return "Down"
        case .left: return "Left"
        case .right: return "Right"
        case .center: return "OK"
        case .back: return "Back"
        case .home: return "Home"
        case .menu: return "Menu"
        case .info: return "Info"
        case .settings: return "Settings"
        case .search: return "Search"
        case .guide: return "Guide"
        case .tvInput: return "Input"
        case .playPause: return "Play/Pause"
        case .play: return "Play"
        case .pause: return "Pause"
        case .stop: return "Stop"
        case .next: return "Next"
        case .previous: return "Previous"
        case .rewind: return "Rewind (10 s)"
        case .fastForward: return "Forward (10 s)"
        case .volumeUp: return "Volume Up"
        case .volumeDown: return "Volume Down"
        case .volumeMute: return "Mute"
        case .power: return "Power"
        case .wake: return "Wake"
        case .sleep: return "Sleep"
        }
    }

    var systemImage: String {
        switch self {
        case .up: return "chevron.up"
        case .down: return "chevron.down"
        case .left: return "chevron.left"
        case .right: return "chevron.right"
        case .center: return "circle.circle"
        case .back: return "arrow.uturn.backward"
        case .home: return "house"
        case .menu: return "line.3.horizontal"
        case .info: return "info.circle"
        case .settings: return "gearshape"
        case .search: return "magnifyingglass"
        case .guide: return "calendar"
        case .tvInput: return "rectangle.on.rectangle"
        case .playPause: return "playpause"
        case .play: return "play.fill"
        case .pause: return "pause.fill"
        case .stop: return "stop.fill"
        case .next: return "forward.end.fill"
        case .previous: return "backward.end.fill"
        case .rewind: return "gobackward.10"
        case .fastForward: return "goforward.10"
        case .volumeUp: return "speaker.fill"
        case .volumeDown: return "speaker.fill"
        case .volumeMute: return "speaker.slash.fill"
        case .power: return "power"
        case .wake: return "sun.max"
        case .sleep: return "moon.zzz"
        }
    }

    /// A mark drawn beside the glyph where the base symbol cannot say which way the key goes.
    ///
    /// `speaker.plus.fill` and `speaker.minus.fill` arrived with iOS 16, and the phone this app
    /// runs on is on 15.6.1 — a symbol that iOS does not have draws nothing at all, so the two
    /// volume keys rendered as empty circles. The base `speaker.fill` exists since iOS 13, and
    /// `plus` / `minus` are as old, so the direction is carried by a badge instead.
    var systemImageBadge: String? {
        switch self {
        case .volumeUp: return "plus"
        case .volumeDown: return "minus"
        default: return nil
        }
    }
}
