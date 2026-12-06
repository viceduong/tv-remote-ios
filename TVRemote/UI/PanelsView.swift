//
//  PanelsView.swift
//  TVRemote
//
//  The four panels that live off the D-pad: what to launch, what Plex should open, what the
//  TV is actually showing, and the escape hatch into raw `adb shell`.
//

import SwiftUI
import UIKit

// MARK: - Apps

struct AppsPanel: View {
    @ObservedObject var controller: TVRemoteController

    private let columns = [GridItem(.adaptive(minimum: 104), spacing: 10)]

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 14) {
                nowPlaying
                group("Streaming", TVAppCatalog.streaming)
                group("Live TV", TVAppCatalog.liveTV)
                group("System", [TVAppCatalog.plex, TVAppCatalog.plexShortcut, TVAppCatalog.launcher])
            }
            .padding(.bottom, 16)
        }
    }

    private var nowPlaying: some View {
        SectionCard("On the TV now") {
            VStack(alignment: .leading, spacing: 6) {
                ReadoutRow(label: "App", value: Panels.name(for: controller.state.foreground))
                ReadoutRow(label: "Package", value: controller.state.foreground)
                ReadoutRow(label: "Power", value: controller.state.wakefulness)
                ReadoutRow(label: "Playback", value: controller.state.playback)
                HStack {
                    ActionButton(title: "Refresh", symbol: "arrow.clockwise", tint: Theme.surface) {
                        Task { await controller.refreshState() }
                    }
                    ActionButton(title: "Home", symbol: TVKey.home.systemImage,
                                 tint: Theme.surface) {
                        controller.press(.home)
                    }
                }
                .padding(.top, 4)
            }
        }
    }

    private func group(_ title: String, _ apps: [TVApp]) -> some View {
        SectionCard(title) {
            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(apps) { app in
                    AppTile(app: app, isEnabled: controller.isConnected) {
                        Task { await controller.launch(app) }
                    }
                    .contextMenu {
                        Button {
                            Task { await controller.launch(app) }
                        } label: {
                            Label("Open", systemImage: "play.fill")
                        }
                        Button(role: .destructive) {
                            Task { await controller.forceStop(app) }
                        } label: {
                            Label("Force stop", systemImage: "stop.fill")
                        }
                        Button {
                            UIPasteboard.general.string = app.package
                        } label: {
                            Label("Copy package", systemImage: "doc.on.doc")
                        }
                    }
                }
            }
        }
    }
}

private struct AppTile: View {
    let app: TVApp
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.firm()
            action()
        } label: {
            VStack(spacing: 7) {
                Image(systemName: app.symbol)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white.opacity(isEnabled ? 1 : 0.35))
                    .frame(height: 26)
                Text(app.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(isEnabled ? 0.92 : 0.35))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.key))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.white.opacity(0.07), lineWidth: 1))
        }
        .buttonStyle(PressableStyle())
        .disabled(!isEnabled)
    }
}

// MARK: - Plex

struct PlexPanel: View {
    @ObservedObject var controller: TVRemoteController

    @State private var source: PlexSource = .movies
    @State private var tab: PlexTab = .library

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 14) {
                SectionCard("Open in Plex") {
                    VStack(spacing: 10) {
                        Picker("Library", selection: $source) {
                            ForEach(PlexSource.allCases) { item in
                                Text(item.title).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)

                        Picker("Tab", selection: $tab) {
                            ForEach(PlexTab.allCases) { item in
                                Text(item.title).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)

                        ActionButton(title: "Open \(source.title) › \(tab.title)",
                                     symbol: "play.rectangle.fill",
                                     tint: Theme.accent.opacity(0.26),
                                     isEnabled: controller.isConnected) {
                            Task { await controller.openPlex(source: source, tab: tab) }
                        }

                        Text(PlexLink.uri(source: source, tab: tab))
                            .font(.caption2.monospaced())
                            .foregroundStyle(Theme.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                SectionCard("Plex apps") {
                    HStack(spacing: 10) {
                        ActionButton(title: "Plex", symbol: TVAppCatalog.plex.symbol,
                                     tint: Theme.key, isEnabled: controller.isConnected) {
                            Task { await controller.launch(TVAppCatalog.plex) }
                        }
                        ActionButton(title: "Plex Movies", symbol: TVAppCatalog.plexShortcut.symbol,
                                     tint: Theme.key, isEnabled: controller.isConnected) {
                            Task { await controller.launch(TVAppCatalog.plexShortcut) }
                        }
                    }
                }

                SectionCard("Playback") {
                    HStack(spacing: 8) {
                        KeyButton(symbol: TVKey.rewind.systemImage, title: "Rewind", diameter: 46) {
                            controller.press(.rewind)
                        }
                        KeyButton(symbol: TVKey.playPause.systemImage, title: "Play/Pause",
                                  diameter: 46, tint: Theme.accent.opacity(0.22)) {
                            controller.press(.playPause)
                        }
                        KeyButton(symbol: TVKey.fastForward.systemImage, title: "Forward",
                                  diameter: 46) {
                            controller.press(.fastForward)
                        }
                        KeyButton(symbol: TVKey.stop.systemImage, title: "Stop", diameter: 46) {
                            controller.press(.stop)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }

                SectionCard("Maintenance") {
                    VStack(alignment: .leading, spacing: 8) {
                        ActionButton(title: "Re-sync the TV clock", symbol: "clock.arrow.circlepath",
                                     tint: Theme.surface, isEnabled: controller.isConnected) {
                            Task { await controller.resyncClock() }
                        }
                        Text("Plex loses HTTPS when a power cut resets the TV clock. This re-enables "
                             + "automatic time.")
                            .font(.caption2)
                            .foregroundStyle(Theme.secondaryText)
                    }
                }
            }
            .padding(.bottom, 16)
        }
    }
}

// MARK: - Screen

struct ScreenPanel: View {
    @ObservedObject var controller: TVRemoteController

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 14) {
                SectionCard("Screen") {
                    VStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.black.opacity(0.45))
                                .aspectRatio(16.0 / 9.0, contentMode: .fit)

                            if let shot = controller.screenshot {
                                Image(uiImage: shot)
                                    .resizable()
                                    .scaledToFit()
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            } else if controller.isCapturing {
                                ProgressView().tint(.white)
                            } else {
                                Text("No capture yet")
                                    .font(.caption)
                                    .foregroundStyle(Theme.secondaryText)
                            }
                        }

                        ActionButton(title: controller.isCapturing ? "Capturing…" : "Capture screen",
                                     symbol: "camera.viewfinder",
                                     tint: Theme.accent.opacity(0.22),
                                     isEnabled: controller.isConnected && !controller.isCapturing) {
                            Task { await controller.refreshScreenshot() }
                        }
                    }
                }

                SectionCard("Status") {
                    VStack(alignment: .leading, spacing: 6) {
                        ReadoutRow(label: "TV", value: controller.model)
                        ReadoutRow(label: "Address", value: controller.host)
                        ReadoutRow(label: "Power", value: controller.state.wakefulness)
                        ReadoutRow(label: "App", value: Panels.name(for: controller.state.foreground))
                        ReadoutRow(label: "Playback", value: controller.state.playback)
                        ActionButton(title: "Refresh status", symbol: "arrow.clockwise",
                                     tint: Theme.surface, isEnabled: controller.isConnected) {
                            Task { await controller.refreshState() }
                        }
                        .padding(.top, 4)
                    }
                }

                SectionCard("Power") {
                    HStack(spacing: 10) {
                        ActionButton(title: "Wake", symbol: TVKey.wake.systemImage,
                                     tint: Theme.warning.opacity(0.18),
                                     isEnabled: controller.isConnected) {
                            Task { await controller.wake() }
                        }
                        ActionButton(title: "Sleep", symbol: TVKey.sleep.systemImage,
                                     tint: Theme.surface,
                                     isEnabled: controller.isConnected) {
                            Task { await controller.sleep() }
                        }
                    }
                }
            }
            .padding(.bottom, 16)
        }
    }
}

// MARK: - Console

struct ConsolePanel: View {
    @ObservedObject var controller: TVRemoteController

    @State private var command = ""
    @State private var transcript: [Line] = []
    @FocusState private var isFocused: Bool

    struct Line: Identifiable {
        enum Kind { case command, output }
        let id = UUID()
        let kind: Kind
        let text: String
    }

    private static let presets = [
        "getprop ro.product.model",
        "pm list packages -3",
        "dumpsys power | grep mWakefulness",
    ]

    var body: some View {
        VStack(spacing: 12) {
            SectionCard("adb shell") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text("$")
                            .font(.caption.monospaced().weight(.bold))
                            .foregroundStyle(Theme.accent)
                        TextField("command", text: $command)
                            .textFieldStyle(.plain)
                            .font(.caption.monospaced())
                            .foregroundStyle(.white)
                            .autocapitalization(.none)
                            .autocorrectionDisabled()
                            .focused($isFocused)
                            .onSubmit { run() }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.black.opacity(0.30)))

                    HStack(spacing: 8) {
                        ActionButton(title: "Run", symbol: "play.fill",
                                     tint: Theme.accent.opacity(0.22),
                                     isEnabled: controller.isConnected) {
                            run()
                        }
                        ActionButton(title: "Clear", symbol: "trash", tint: Theme.surface) {
                            transcript.removeAll()
                        }
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Self.presets, id: \.self) { preset in
                                Button {
                                    command = preset
                                    run()
                                } label: {
                                    Text(preset)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(Theme.secondaryText)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 5)
                                        .background(Capsule().fill(Theme.key))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }

            SectionCard("Transcript") {
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 6) {
                        if transcript.isEmpty {
                            Text("Nothing run yet.")
                                .font(.caption)
                                .foregroundStyle(Theme.secondaryText)
                        }
                        ForEach(transcript) { line in
                            Text(line.kind == .command ? "$ \(line.text)" : line.text)
                                .font(.caption2.monospaced())
                                .foregroundStyle(line.kind == .command
                                                 ? Theme.accent
                                                 : Color.white.opacity(0.85))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(maxHeight: 320)
            }

            SectionCard("Activity") {
                ScrollView(showsIndicators: false) {
                    ActivityFeed(entries: controller.activity, limit: 12)
                }
                .frame(maxHeight: 150)
            }

            Spacer(minLength: 0)
        }
    }

    @MainActor
    private func run() {
        let value = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        command = ""
        transcript.append(Line(kind: .command, text: value))
        Task { @MainActor in
            let output = await controller.run(value)
            let text = (output?.isEmpty ?? true) ? "(no output)" : (output ?? "")
            transcript.append(Line(kind: .output, text: text))
        }
    }
}

// MARK: - Shared lookups

enum Panels {
    /// Package name → human name, so the readouts say "Plex" instead of the bundle id.
    static func name(for package: String?) -> String? {
        guard let package, !package.isEmpty else { return nil }
        return TVAppCatalog.all.first { $0.package == package }?.name ?? package
    }
}
