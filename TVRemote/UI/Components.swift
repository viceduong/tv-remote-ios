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
    private static let selection = UISelectionFeedbackGenerator()

    static func tap() {
        light.impactOccurred(intensity: 0.7)
        light.prepare()
    }

    static func firm() {
        rigid.impactOccurred(intensity: 0.9)
        rigid.prepare()
    }

    /// One click per repeated press, in step with the key the TV receives. Softer than a tap on
    /// purpose: it fires about six times a second for as long as a thumb rests, and at tap
    /// strength that stops reading as a key and starts reading as a rattle.
    static func tick() {
        light.impactOccurred(intensity: 0.33)
        light.prepare()
    }

    /// The stick crossing into a new direction — the click a real joystick makes at its gate.
    /// A selection change rather than an impact, so a direction switch is distinguishable from
    /// the presses that follow it without looking at the phone.
    static func engage() {
        selection.selectionChanged()
        selection.prepare()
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

/// The cadence every repeating control shares: one press on touch-down, a deliberate pause so
/// a quick tap stays a single step, then a steady repeat while the thumb rests. The
/// controller's press queue paces the sends on top of this, so the TV's input pipeline keeps
/// up instead of being flooded.
@MainActor
enum KeyRepeat {
    static let initialDelay: UInt64 = 450_000_000
    static let interval: UInt64 = 170_000_000

    /// Sends the first press now and returns the task that sends the rest. `onRepeat` runs with
    /// every *repeated* press — not the first, which the caller has already answered with its
    /// touch-down feedback — so the control can flash and click in step with the TV. Cancelling
    /// the task ends the repeat; the caller owns it.
    static func start(
        _ controller: TVRemoteController,
        key: TVKey,
        onRepeat: @escaping @MainActor () -> Void = {}
    ) -> Task<Void, Never> {
        controller.press(key)
        return Task { @MainActor in
            try? await Task.sleep(nanoseconds: initialDelay)
            while !Task.isCancelled {
                controller.press(key)
                onRepeat()
                try? await Task.sleep(nanoseconds: interval)
            }
        }
    }
}

/// The visual half of one repeated press: a ring that flashes out and fades before the next
/// tick arrives, so a held key reads as ticking rather than as merely lit.
///
/// The fade is started one frame after the flash. A value written to 1 and animated back to 0
/// in the same run-loop turn never reaches the screen — SwiftUI diffs the frame against 0 and
/// sees no change — so the flash needs its own turn to land.
@MainActor
enum PressFlash {
    private static let frame: UInt64 = 16_000_000
    private static let fade: Double = 0.14

    static func fire(_ pulse: Binding<CGFloat>) {
        pulse.wrappedValue = 1
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: frame)
            withAnimation(.easeOut(duration: fade)) { pulse.wrappedValue = 0 }
        }
    }
}

private struct PressRipple: ViewModifier {
    var pulse: CGFloat

    func body(content: Content) -> some View {
        content.overlay(
            Circle()
                .strokeBorder(Color.white.opacity(0.55), lineWidth: 2)
                .scaleEffect(1 + 0.18 * pulse)
                .opacity(Double(pulse))
                .allowsHitTesting(false)
        )
    }
}

extension View {
    /// Flashes a ripple in step with a repeat's `pulse`.
    func pressRipple(_ pulse: CGFloat) -> some View {
        modifier(PressRipple(pulse: pulse))
    }
}

/// A key that fires on touch-down and keeps firing while the thumb rests on it.
///
/// The D-pad arrows and the volume rocker are the controls people hold down, and a single
/// press per touch reads as a stuck button on a TV.
struct HoldKey: View {
    let key: TVKey
    let controller: TVRemoteController
    var diameter: CGFloat = 54
    var tint: Color = Theme.key
    /// Set when the joystick centre is holding this key, so the arrow lights up with the same
    /// feedback a thumb on it would give.
    var isSteered = false

    @State private var repeatTask: Task<Void, Never>?
    @State private var isHeld = false
    @State private var pulse: CGFloat = 0

    private var isLit: Bool { isHeld || isSteered }

    var body: some View {
        KeyGlyph(key: key, size: diameter * 0.36)
            .foregroundStyle(.white.opacity(controller.isConnected ? 1 : 0.3))
            .frame(width: diameter, height: diameter)
            .background(Circle().fill(isLit ? Theme.keyBright : tint))
            .overlay(Circle().strokeBorder(.white.opacity(0.09), lineWidth: 1))
            .pressRipple(pulse)
            .scaleEffect(isLit ? 0.94 : 1)
            .animation(.easeOut(duration: 0.12), value: isLit)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in begin() }
                    .onEnded { _ in end() }
            )
            .onDisappear { end() }
            .accessibilityLabel(key.title)
            .accessibilityAddTraits(.isButton)
    }

    @MainActor
    private func begin() {
        guard !isHeld else { return }
        isHeld = true
        Haptics.tap()
        repeatTask = KeyRepeat.start(controller, key: key) {
            Haptics.tick()
            PressFlash.fire($pulse)
        }
    }

    @MainActor
    private func end() {
        isHeld = false
        pulse = 0
        repeatTask?.cancel()
        repeatTask = nil
    }
}

/// The OK key that also steers: a tap clicks OK, a drag away from it holds whichever arrow the
/// thumb points at, and keeps holding it until the thumb comes back to the middle or lifts.
///
/// This is the shape a hand expects from the ring of arrows around it — you should not have to
/// find a 60pt circle with your thumb to walk down a list. Sliding across a direction switches
/// the held arrow; a drag that never engaged one still clicks OK on release, and one that did
/// does not, so steering never leaves a stray selection behind.
struct JoystickCenter: View {
    let controller: TVRemoteController
    /// The arrow being held by the drag, so the ring can light the same key.
    @Binding var steered: TVKey?
    var diameter: CGFloat = 88

    @State private var repeatTask: Task<Void, Never>?
    @State private var active: TVKey?
    @State private var isDown = false
    @State private var hasSteered = false
    @State private var pulse: CGFloat = 0
    @State private var thumb: CGSize = .zero

    var body: some View {
        Text("OK")
            .font(.system(size: 20, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: diameter, height: diameter)
            .background(Circle().fill(Theme.accent.opacity(isDown ? 0.45 : 0.30)))
            .overlay(Circle().strokeBorder(.white.opacity(0.14), lineWidth: 1))
            .overlay(puck)
            .pressRipple(pulse)
            .scaleEffect(isDown ? 0.94 : 1)
            .animation(.easeOut(duration: 0.12), value: isDown)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        moved(value.translation)
                    }
                    .onEnded { _ in
                        lifted()
                    }
            )
            .onDisappear { finish() }
            .accessibilityLabel("OK")
            .accessibilityHint("Drag in a direction to repeat that arrow")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { controller.press(.center) }
    }

    /// A puck that follows the thumb inside the gate, so how far the stick is pushed is visible
    /// on the control itself and not only on the TV.
    private var puck: some View {
        Circle()
            .fill(Color.white.opacity(isDown ? 0.22 : 0))
            .frame(width: diameter * 0.26, height: diameter * 0.26)
            .offset(x: thumb.width, y: thumb.height)
            .animation(.easeOut(duration: 0.08), value: thumb)
            .allowsHitTesting(false)
    }

    @MainActor
    private func moved(_ translation: CGSize) {
        if !isDown {
            isDown = true
            Haptics.tap()
        }
        thumb = JoystickSteer.deflection(for: translation, diameter: diameter)
        let key = JoystickSteer.key(for: translation, diameter: diameter, isEngaged: active != nil)
        guard key != active else { return }
        repeatTask?.cancel()
        repeatTask = nil
        active = key
        steered = key
        pulse = 0
        if let key {
            hasSteered = true
            Haptics.engage()
            repeatTask = KeyRepeat.start(controller, key: key) {
                Haptics.tick()
                PressFlash.fire($pulse)
            }
        }
    }

    @MainActor
    private func lifted() {
        let clicked = !hasSteered
        finish()
        if clicked {
            Haptics.firm()
            controller.press(.center)
        }
    }

    @MainActor
    private func finish() {
        repeatTask?.cancel()
        repeatTask = nil
        active = nil
        steered = nil
        isDown = false
        hasSteered = false
        pulse = 0
        thumb = .zero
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
