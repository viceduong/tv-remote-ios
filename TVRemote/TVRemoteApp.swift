//
//  TVRemoteApp.swift
//  TVRemote
//
//  A remote for the Sony BRAVIA in the living room, driven over the network the way
//  D:/plex-tv/TV-DRIVING.md drives it: adb over TCP. There is no adb server on iOS, so
//  the transport is implemented in this app (see ADB/ADBDevice.swift).
//

import SwiftUI

@main
struct TVRemoteApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}
