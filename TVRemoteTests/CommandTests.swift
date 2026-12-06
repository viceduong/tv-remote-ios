//
//  CommandTests.swift
//  TVRemoteTests
//
//  The shell lines and their parsers. These are the strings that actually drive the TV, so
//  they are asserted literally against what `adb shell` was proven to accept in
//  D:/plex-tv/TV-DRIVING.md, and the parsers are fed the real dumpsys shapes rather than
//  tidied-up ones.
//

import XCTest
@testable import TVRemote

final class CommandTests: XCTestCase {

    // MARK: - Keys

    func testKeyEvent() {
        XCTAssertEqual(TVCommands.keyEvent(.up), "input keyevent KEYCODE_DPAD_UP")
        XCTAssertEqual(TVCommands.keyEvent(.center), "input keyevent KEYCODE_DPAD_CENTER")
    }

    func testRepeatedKeyEventJoinsWithSemicolons() {
        XCTAssertEqual(TVCommands.keyEvent(.volumeUp, times: 2),
                       "input keyevent KEYCODE_VOLUME_UP; input keyevent KEYCODE_VOLUME_UP")
        // A count of zero would otherwise produce an empty command that still costs a round trip.
        XCTAssertEqual(TVCommands.keyEvent(.down, times: 0), "input keyevent KEYCODE_DPAD_DOWN")
    }

    // MARK: - Text

    func testTextUsesThePercentSPlaceholder() {
        // `input text` has no escape for a space; the literal two characters `%s` are the only
        // thing it understands.
        XCTAssertEqual(TVCommands.text("hello world"), "input text 'hello%sworld'")
        XCTAssertEqual(TVCommands.text("no-spaces"), "input text 'no-spaces'")
    }

    func testShellQuoteEscapesSingleQuotes() {
        XCTAssertEqual(TVCommands.shellQuote("don't"), "'don'\\''t'")
        XCTAssertEqual(TVCommands.shellQuote(""), "''")
        // The TV's own `input text` path also gets quoted, so a quote survives both parsers.
        XCTAssertEqual(TVCommands.text("it's"), "input text 'it'\\''s'")
    }

    // MARK: - Apps

    func testLaunchGoesThroughMonkey() {
        XCTAssertEqual(TVCommands.launch("com.plexapp.android"),
                       "monkey -p com.plexapp.android -c android.intent.category.LEANBACK_LAUNCHER 1")
    }

    func testForceStop() {
        XCTAssertEqual(TVCommands.forceStop("com.netflix.ninja"), "am force-stop com.netflix.ninja")
    }

    func testOpenQuotesTheDeepLink() {
        let uri = PlexLink.uri(source: .movies, tab: .library)
        XCTAssertEqual(TVCommands.open(uri: uri, package: TVAppCatalog.plex.package),
                       "am start -a android.intent.action.VIEW -d '\(uri)' com.plexapp.android")
    }

    func testScreencapQuotesThePath() {
        XCTAssertEqual(TVCommands.screencap("/sdcard/tvremote-screen.png"),
                       "screencap -p '/sdcard/tvremote-screen.png'")
    }

    // MARK: - Parsing

    func testParsesForegroundPackage() {
        let line = "  mResumedActivity: ActivityRecord{8b5f1a2 u0 com.plexapp.android/.MainActivity t12}"
        XCTAssertEqual(TVCommands.parseForeground(line), "com.plexapp.android")
        XCTAssertEqual(TVCommands.parseForeground("no activity here"), nil)
    }

    func testParsesWakefulness() {
        XCTAssertEqual(TVCommands.parseWakefulness("mWakefulness=Awake"), "Awake")
        XCTAssertEqual(TVCommands.parseWakefulness("mWakefulness=Asleep\n"), "Asleep")
        XCTAssertEqual(TVCommands.parseWakefulness("mWakefulness=\n"), nil)
        XCTAssertEqual(TVCommands.parseWakefulness("nothing"), nil)
    }

    func testParsesPlaybackState() {
        // The real line: the first `state=` is part of the type name.
        XCTAssertEqual(TVCommands.parsePlayback(
            "    state=PlaybackState {state=3, position=4909000, speed=1.0, updated=1s ago}"),
            "Playing")
        XCTAssertEqual(TVCommands.parsePlayback("state=PlaybackState {state=2, position=0}"),
                       "Paused")
        XCTAssertEqual(TVCommands.parsePlayback("state=PlaybackState {state=6, position=0}"),
                       "Buffering")
        // An unrecognised code is reported rather than hidden.
        XCTAssertEqual(TVCommands.parsePlayback("state=PlaybackState {state=7, position=0}"),
                       "State 7")
        // Nothing playing at all.
        XCTAssertEqual(TVCommands.parsePlayback(""), nil)
        XCTAssertEqual(TVCommands.parsePlayback("state=PlaybackState {position=0}"), nil)
    }

    /// The combined dump is the readout used by every refresh, so the marker walk is checked
    /// together with the three parsers on one realistic buffer.
    func testParsesTheCombinedStateDump() {
        let output = """
        @F
          mResumedActivity: ActivityRecord{8b5f1a2 u0 com.plexapp.android/.MainActivity t12}
        @W
        mWakefulness=Awake
        @P
            state=PlaybackState {state=3, position=4909000, speed=1.0, updated=1s ago}

        """
        XCTAssertEqual(TVCommands.parseState(output),
                       TVCommands.State(foreground: "com.plexapp.android",
                                        wakefulness: "Awake",
                                        playback: "Playing"))
    }

    func testCombinedDumpWithNothingPlayingLeavesFieldsEmpty() {
        let output = "@F\n@W\nmWakefulness=Asleep\n@P\n"
        let state = TVCommands.parseState(output)
        XCTAssertNil(state.foreground)
        XCTAssertEqual(state.wakefulness, "Asleep")
        XCTAssertNil(state.playback)
    }

    func testStateDumpMarksAndJoinsTheThreeReadouts() {
        XCTAssertTrue(TVCommands.stateDump.hasPrefix("echo @F; "))
        XCTAssertTrue(TVCommands.stateDump.contains("; echo @W; "))
        XCTAssertTrue(TVCommands.stateDump.contains("; echo @P; "))
        XCTAssertTrue(TVCommands.stateDump.hasSuffix(TVCommands.playbackState))
    }
}
