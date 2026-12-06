//
//  TVApps.swift
//  TVRemote
//
//  The app catalogue and Plex deep links, transcribed from D:/plex-tv/TV-DRIVING.md.
//  Packages are the ones actually installed on the KD-49X8000C — launching a missing
//  package makes `monkey` print an error and exit non-zero, which the console surfaces.
//

import Foundation

struct TVApp: Identifiable, Hashable, Sendable {
    let name: String
    let package: String
    /// SF Symbol used in the launcher grid.
    let symbol: String
    /// Extra context shown under the name ("shortcut", "IPTV", …).
    let note: String?

    var id: String { package }

    init(_ name: String, _ package: String, symbol: String, note: String? = nil) {
        self.name = name
        self.package = package
        self.symbol = symbol
        self.note = note
    }
}

enum TVAppCatalog {
    /// Plex server library id — the same for every install of this account.
    static let plexLibraryID = "9104ee19a65e6e980d479a46868d5641a8c214aa"

    static let plex = TVApp("Plex", "com.plexapp.android", symbol: "play.rectangle.fill")
    static let plexShortcut = TVApp("Plex Movies", "tv.local.plexmovies",
                                    symbol: "film.fill", note: "shortcut")
    static let launcher = TVApp("FLauncher", "me.efesser.flauncher",
                                symbol: "square.grid.2x2", note: "launcher")

    static let streaming: [TVApp] = [
        plexShortcut,
        TVApp("Netflix", "com.netflix.ninja", symbol: "n.square.fill"),
        TVApp("FPT Play", "net.fptplay.ottbox", symbol: "tv.fill"),
        TVApp("MyTV", "vn.mytvnet.b2cott", symbol: "tv.and.mediabox"),
        TVApp("VieON", "com.vieon.tv", symbol: "play.tv.fill"),
    ]

    static let liveTV: [TVApp] = [
        TVApp("IPTV Pro", "ru.iptvremote.android.iptv.pro", symbol: "antenna.radiowaves.left.and.right"),
        TVApp("K+", "com.irdeto.kplus", symbol: "k.square.fill"),
        TVApp("VTVcab ON", "com.vtvcab.onTV", symbol: "v.square.fill"),
        TVApp("VTVgo", "vn.vtv.vtvgotv", symbol: "dot.radiowaves.left.and.right"),
        TVApp("TiviMate", "ar.tvplayer.tv", symbol: "list.bullet.rectangle"),
        TVApp("VLC", "org.videolan.vlc", symbol: "play.circle.fill"),
    ]

    static let all: [TVApp] = [plex, launcher] + streaming + liveTV
}

/// `plex://libraries/<id>/source/<n>/<tab>` — the only deep link this Plex build honours.
enum PlexSource: Int, CaseIterable, Identifiable, Sendable {
    case movies = 1
    case tv = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .movies: return "Movies"
        case .tv: return "TV Shows"
        }
    }
}

enum PlexTab: String, CaseIterable, Identifiable, Sendable {
    case library
    case recommended

    var id: String { rawValue }

    var title: String {
        switch self {
        case .library: return "Browse"
        case .recommended: return "Recommended"
        }
    }
}

enum PlexLink {
    static func uri(source: PlexSource, tab: PlexTab) -> String {
        "plex://libraries/\(TVAppCatalog.plexLibraryID)/source/\(source.rawValue)/\(tab.rawValue)"
    }
}
