//
//  Components.swift
//  TVRemote
//
//  The small visual vocabulary the panels are built from: one button shape, one card,
//  one status pill, one activity feed. Everything else is layout.
//

import SwiftUI
import UIKit

// MARK: - Theme

enum Theme {
    static let deep = Color(red: 0.043, green: 0.051, blue: 0.075)
    static let mid = Color(red: 0.078, green: 0.090, blue: 0.129)

    static let background = LinearGradient(
        colors: [mid, deep, Color.black],
        startPoint: .top, endPoint: .bottom)

    static let surface = Color.white.opacity(0.055)
    static let key = Color.white.opacity(0.10)
    static let keyBright = Color.white.opacity(0.16)

    static let accent = Color(red: 0.42, green: 0.56, blue: 1.00)
    static let danger = Color(red: 0.96, green: 0.42, blue: 0.38)
    static let success = Color(red: 0.36, green: 0.84, blue: 0.58)
    static let warning = Color(red: 0.98, green: 0.76, blue: 0.34)

    static let secondaryText = Color.white.opacity(0.60)
}

// MARK: - Haptics

/// A remote without a click feels broken. One generator per style, reused.
@MainActor
enum Haptics {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let rigid = UIImpactFeedbackGenerator(style: .rigid)

    static func tap() {
        light.impactOccurred(intensity: 0.7)
        light.prepare()
    }

    static func firm() {
        rigid.impactOccurred(intensity: 0.9)
        rigid.prepare()
    }
}

// MARK: - Buttons

/// Which build is on the phone.
///
/// The workflow stamps `CFBundleVersion` with the commit it built, so a screen can answer the one
/// question that otherwise costs a round trip: is this the build I was just sent? Every install is
/// sideloaded and unsigned, and re-signing an unchanged bundle looks like an update.
enum AppBuild {
    static var stamp: String {
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
        guard let build, !build.isEmpty, build != "1" else { return "local build" }
        return "commit \(build)"
    }

    /// What a report ends with, so a pasted failure can never again be ambiguous about which
    /// build produced it. The Copy button used to carry the failure alone, and a report quoting
    /// wording from a build two commits old reads exactly like a fresh one — which turns a fixed
    /// bug into an apparently live one.
    static var report: String {
        let system = UIDevice.current.systemName + " " + UIDevice.current.systemVersion
        return "\(stamp) · \(system)"
    }
}

struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.91 : 1)
            .opacity(configuration.isPressed ? 0.65 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// The drawn mark for a key: its symbol, plus the small badge the symbol cannot carry.
///
/// SF Symbols are versioned with iOS and a name the running system does not have draws nothing
/// at all — an empty circle, indistinguishable from a dead key. `KeyGlyph` keeps every key
/// inside symbols that shipped no later than iOS 14, comfortably under the 15.0 deployment
/// target, and puts the direction on the badge instead.
///
/// The badge sits *beside* the glyph rather than on it: a plus nudged over the speaker's cone
/// reads as a smudge on the cone, and an offset tuned by eye only holds for one font size. A row
/// makes the gap real spacing, so the two marks stay apart at any `size`.
struct KeyGlyph: View {
    let key: TVKey
    var size: CGFloat

    var body: some View {
        if let badge = key.systemImageBadge {
            HStack(spacing: size * 0.14) {
                Image(systemName: key.systemImage)
                    .font(.system(size: size, weight: .semibold))
                Image(systemName: badge)
                    .font(.system(size: size * 0.46, weight: .heavy))
            }
        } else {
            Image(systemName: key.systemImage)
                .font(.system(size: size, weight: .semibold))
        }
    }
}

struct KeyButton: View {
    let symbol: String
    var title: String?
    var diameter: CGFloat = 54
    var tint: Color = Theme.key
    var foreground: Color = .white
    var isEnabled = true
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: diameter * 0.36, weight: .semibold))
                .foregroundStyle(foreground.opacity(isEnabled ? 1 : 0.30))
                .frame(width: diameter, height: diameter)
                .background(Circle().fill(tint))
                .overlay(Circle().strokeBorder(.white.opacity(0.09), lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(PressableStyle())
        .disabled(!isEnabled)
        .accessibilityLabel(title ?? symbol)
    }
}

/// A wide, labelled action — used where a circle would waste the row.
struct ActionButton: View {
    let title: String
    var symbol: String?
    var tint: Color = Theme.accent.opacity(0.18)
    var foreground: Color = .white
    var isEnabled = true
    /// Swaps the symbol for a spinner while the action is in flight, so a button that
    /// waits on the network says so instead of looking dead.
    var isBusy = false
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.firm()
            action()
        } label: {
            HStack(spacing: 7) {
                if isBusy {
                    ProgressView().controlSize(.small).tint(foreground)
                } else if let symbol {
                    Image(systemName: symbol).font(.footnote.weight(.semibold))
                }
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
            }
            .foregroundStyle(foreground.opacity(isEnabled || isBusy ? 1 : 0.35))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(tint))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.white.opacity(0.08), lineWidth: 1))
        }
        .buttonStyle(PressableStyle())
        .disabled(!isEnabled)
    }
}

// MARK: - Containers

struct SectionCard<Content: View>: View {
    let title: String?
    let content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                Text(title.uppercased())
                    .font(.caption2.weight(.bold))
                    .tracking(1.1)
                    .foregroundStyle(Theme.secondaryText)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(.white.opacity(0.06), lineWidth: 1))
    }
}

struct StatusPill: View {
    let status: TVRemoteController.Status
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            if isBusy {
                ProgressView().controlSize(.mini).tint(color)
            } else {
                Circle().fill(color).frame(width: 8, height: 8)
            }
            Text(text)
                .font(.footnote.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .foregroundStyle(color == Theme.secondaryText ? Color.white : color)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Capsule().fill(Theme.surface))
        .overlay(Capsule().strokeBorder(color.opacity(0.35), lineWidth: 1))
    }

    private var isBusy: Bool { status.stage != nil }

    private var color: Color {
        switch status {
        case .connected: return Theme.success
        case .needsPairing: return Theme.warning
        case .connecting(_): return Theme.warning
        case .failed: return Theme.danger
        case .disconnected: return Theme.secondaryText
        }
    }
}

// MARK: - Reads

struct ReadoutRow: View {
    let label: String
    let value: String?
    var tint: Color = .white

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.caption)
                .foregroundStyle(Theme.secondaryText)
            Spacer(minLength: 12)
            Text(value ?? "—")
                .font(.caption.monospaced())
                .foregroundStyle(value == nil ? Theme.secondaryText : tint)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

struct ActivityFeed: View {
    let entries: [TVRemoteController.LogEntry]
    var limit = 40

    var body: some View {
        if entries.isEmpty {
            Text("Nothing sent yet.")
                .font(.caption)
                .foregroundStyle(Theme.secondaryText)
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(entries.prefix(limit))) { entry in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(entry.time, format: .dateTime.hour().minute().second())
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Theme.secondaryText.opacity(0.7))
                        Text(entry.text)
                            .font(.caption)
                            .foregroundStyle(tint(entry.kind))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    private func tint(_ kind: TVRemoteController.LogEntry.Kind) -> Color {
        switch kind {
        case .info: return .white.opacity(0.85)
        case .command: return Theme.accent
        case .error: return Theme.danger
        }
    }
}
