//
//  RootView.swift
//  TVRemote
//
//  One screen, five panels, no navigation stack. A remote is used with one thumb while
//  looking at the TV, so the layout keeps every control within reach of the bottom half
//  and never hides the connection state.
//

import SwiftUI

/// The five surfaces of the remote. Ordered by how often they are used.
enum RemotePanel: String, CaseIterable, Identifiable {
    case remote, apps, plex, screen, console

    var id: String { rawValue }

    var title: String {
        switch self {
        case .remote: return "Remote"
        case .apps: return "Apps"
        case .plex: return "Plex"
        case .screen: return "Screen"
        case .console: return "Console"
        }
    }

    var symbol: String {
        switch self {
        // "av.remote" is SF Symbols 4 (iOS 16); circle.grid.cross is the D-pad it draws.
        case .remote: return "circle.grid.cross"
        case .apps: return "square.grid.2x2"
        case .plex: return "play.rectangle"
        case .screen: return "photo"
        case .console: return "terminal"
        }
    }
}

struct RootView: View {
    @StateObject private var controller = TVRemoteController()
    @Environment(\.scenePhase) private var scenePhase
    @State private var panel: RemotePanel = .remote
    @State private var showsConnect = false
    @State private var showsKeyboard = false

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()

            VStack(spacing: 12) {
                header
                PanelBar(selection: $panel)
                panelContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 4)
        }
        .preferredColorScheme(.dark)
        // No presentationDetents: detents are iOS 16, and this ships to an iOS 15 phone.
        .sheet(isPresented: $showsConnect) {
            ConnectSheet(controller: controller)
        }
        .sheet(isPresented: $showsKeyboard) {
            TextEntrySheet(controller: controller)
        }
        // Runs once per launch: this is also the moment iOS asks for local-network access.
        // onAppear rather than .task: .task takes a @Sendable closure, which cannot call the
        // main-actor controller synchronously, and there is no async work to await.
        .onAppear { controller.autoConnect() }
        // A socket does not survive suspension: returning to the app reopens the session instead
        // of leaving a dead one on screen as "Connection failed" until the user taps Connect.
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .background: controller.wentToBackground()
            case .active: controller.foregrounded()
            default: break
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("TV Remote")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                Text(controller.host.isEmpty ? "No address yet" : controller.host)
                    .font(.caption2.monospaced())
                    .foregroundStyle(Theme.secondaryText)
            }
            Spacer(minLength: 6)
            Button {
                showsConnect = true
            } label: {
                StatusPill(status: controller.status, text: controller.statusText)
            }
            .buttonStyle(PressableStyle())
        }
    }

    @ViewBuilder
    private var panelContent: some View {
        switch panel {
        case .remote:
            RemotePad(controller: controller, showsKeyboard: $showsKeyboard)
        case .apps:
            AppsPanel(controller: controller)
        case .plex:
            PlexPanel(controller: controller)
        case .screen:
            ScreenPanel(controller: controller)
        case .console:
            ConsolePanel(controller: controller)
        }
    }
}

/// Icon row rather than a segmented control: five labels do not fit, five symbols do.
struct PanelBar: View {
    @Binding var selection: RemotePanel

    var body: some View {
        HStack(spacing: 4) {
            ForEach(RemotePanel.allCases) { panel in
                let isSelected = panel == selection
                Button {
                    Haptics.tap()
                    withAnimation(.easeOut(duration: 0.16)) { selection = panel }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: panel.symbol)
                            .font(.system(size: 15, weight: .semibold))
                        Text(panel.title)
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(isSelected ? Color.white : Theme.secondaryText)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(isSelected ? Theme.accent.opacity(0.26) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(panel.title)
            }
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.surface))
    }
}

struct RootView_Previews: PreviewProvider {
    static var previews: some View {
        RootView()
    }
}
