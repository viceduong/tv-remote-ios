//
//  RemotePad.swift
//  TVRemote
//
//  The D-pad and everything a hand expects around it. Volume and the arrow keys repeat
//  while held, because that is what a physical remote does; the controller's queue then
//  paces the presses so the TV's input pipeline keeps up.
//

import SwiftUI

struct RemotePad: View {
    @ObservedObject var controller: TVRemoteController
    @Binding var showsKeyboard: Bool

    private let arrow: CGFloat = 60

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 16) {
                dPad
                systemRow
                transportRow
                volumeRow
                powerRow
            }
            .padding(.bottom, 16)
        }
        .opacity(controller.isConnected ? 1 : 0.45)
        .overlay(alignment: .top) {
            if !controller.isConnected {
                Text("Connect to the TV to send keys")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.secondaryText)
                    .padding(.top, 4)
            }
        }
    }

    // MARK: - D-pad

    private var dPad: some View {
        ZStack {
            Circle()
                .fill(Theme.key.opacity(0.45))
                .frame(width: 252, height: 252)
                .overlay(Circle().strokeBorder(.white.opacity(0.07), lineWidth: 1))

            VStack(spacing: 4) {
                HStack(spacing: 4) {
                    spacer
                    arrowButton(.up)
                    spacer
                }
                HStack(spacing: 4) {
                    arrowButton(.left)
                    centerButton
                    arrowButton(.right)
                }
                HStack(spacing: 4) {
                    spacer
                    arrowButton(.down)
                    spacer
                }
            }
        }
        .frame(height: 268)
    }

    private var spacer: some View {
        Color.clear.frame(width: arrow, height: arrow)
    }

    private var centerButton: some View {
        Button {
            Haptics.firm()
            controller.press(.center)
        } label: {
            Text("OK")
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 88, height: 88)
                .background(Circle().fill(Theme.accent.opacity(0.30)))
                .overlay(Circle().strokeBorder(.white.opacity(0.14), lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(PressableStyle())
        .accessibilityLabel("OK")
    }

    private func arrowButton(_ key: TVKey) -> some View {
        KeyButton(symbol: key.systemImage, title: key.title, diameter: arrow,
                  tint: .white.opacity(0.07)) {
            controller.press(key)
        }
    }

    // MARK: - Rows

    private var systemRow: some View {
        HStack(spacing: 10) {
            KeyButton(symbol: TVKey.back.systemImage, title: "Back", diameter: 52) {
                controller.press(.back)
            }
            KeyButton(symbol: TVKey.home.systemImage, title: "Home", diameter: 52) {
                controller.press(.home)
            }
            KeyButton(symbol: TVKey.menu.systemImage, title: "Menu", diameter: 52) {
                controller.press(.menu)
            }
            KeyButton(symbol: TVKey.info.systemImage, title: "Info", diameter: 52) {
                controller.press(.info)
            }
        }
    }

    private var transportRow: some View {
        HStack(spacing: 8) {
            KeyButton(symbol: TVKey.rewind.systemImage, title: "Rewind", diameter: 46) {
                controller.press(.rewind)
            }
            KeyButton(symbol: TVKey.previous.systemImage, title: "Previous", diameter: 46) {
                controller.press(.previous)
            }
            Button {
                Haptics.firm()
                controller.press(.playPause)
            } label: {
                Image(systemName: TVKey.playPause.systemImage)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 66, height: 66)
                    .background(Circle().fill(Theme.accent.opacity(0.30)))
                    .overlay(Circle().strokeBorder(.white.opacity(0.14), lineWidth: 1))
                    .contentShape(Circle())
            }
            .buttonStyle(PressableStyle())
            .accessibilityLabel("Play or pause")
            KeyButton(symbol: TVKey.next.systemImage, title: "Next", diameter: 46) {
                controller.press(.next)
            }
            KeyButton(symbol: TVKey.fastForward.systemImage, title: "Forward", diameter: 46) {
                controller.press(.fastForward)
            }
        }
    }

    private var volumeRow: some View {
        SectionCard("Volume") {
            VStack(spacing: 6) {
                HStack(spacing: 12) {
                    HoldKey(.volumeDown, controller: controller, diameter: 54)
                    HoldKey(.volumeMute, controller: controller, diameter: 54)
                    HoldKey(.volumeUp, controller: controller, diameter: 54)
                }
                // The level is the TV's own report, not a local guess: the keys carry no value, so
                // the only trustworthy number is the one that arrives unsolicited afterwards.
                Text(volumeLabel)
                    .font(.caption2.monospaced())
                    .foregroundStyle(Theme.secondaryText)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var volumeLabel: String {
        guard let volume = controller.volume else { return "Level reported by the TV" }
        return volume.muted ? "Muted · \(volume.level)/\(volume.max)"
                            : "Volume \(volume.level)/\(volume.max)"
    }

    private var powerRow: some View {
        HStack(spacing: 10) {
            ActionButton(title: "Wake", symbol: TVKey.wake.systemImage,
                         tint: Theme.warning.opacity(0.18)) {
                Task { await controller.wake() }
            }
            ActionButton(title: "Sleep", symbol: TVKey.sleep.systemImage,
                         tint: Theme.surface) {
                Task { await controller.sleep() }
            }
            ActionButton(title: "Keyboard", symbol: "keyboard", tint: Theme.accent.opacity(0.18)) {
                showsKeyboard = true
            }
        }
    }
}

/// A key that keeps firing while a thumb rests on it — volume is the one control people
/// hold down, and a single tap per press feels broken on a TV.
private struct HoldKey: View {
    let key: TVKey
    let controller: TVRemoteController
    let diameter: CGFloat

    @State private var repeatTask: Task<Void, Never>?
    @State private var isHeld = false

    init(_ key: TVKey, controller: TVRemoteController, diameter: CGFloat = 54) {
        self.key = key
        self.controller = controller
        self.diameter = diameter
    }

    var body: some View {
        Image(systemName: key.systemImage)
            .font(.system(size: diameter * 0.36, weight: .semibold))
            .foregroundStyle(.white.opacity(controller.isConnected ? 1 : 0.3))
            .frame(width: diameter, height: diameter)
            .background(Circle().fill(isHeld ? Theme.keyBright : Theme.key))
            .overlay(Circle().strokeBorder(.white.opacity(0.09), lineWidth: 1))
            .scaleEffect(isHeld ? 0.94 : 1)
            .animation(.easeOut(duration: 0.12), value: isHeld)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in begin() }
                    .onEnded { _ in end() }
            )
            .accessibilityLabel(key.title)
            .accessibilityAddTraits(.isButton)
    }

    @MainActor
    private func begin() {
        guard !isHeld else { return }
        isHeld = true
        Haptics.tap()
        controller.press(key)
        repeatTask = Task { @MainActor in
            // A short pause keeps a deliberate tap from becoming a double step.
            try? await Task.sleep(nanoseconds: 450_000_000)
            while !Task.isCancelled {
                controller.press(key)
                try? await Task.sleep(nanoseconds: 170_000_000)
            }
        }
    }

    @MainActor
    private func end() {
        isHeld = false
        repeatTask?.cancel()
        repeatTask = nil
    }
}

/// `input text` through the TV's own IME — the only way to search a library without
/// hunting letters on a D-pad.
struct TextEntrySheet: View {
    @ObservedObject var controller: TVRemoteController

    @State private var text = ""
    @State private var isSending = false
    @FocusState private var isFocused: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Type on the TV")
                .font(.headline)
                .foregroundStyle(.white)

            TextField("Search or text field", text: $text)
                .textFieldStyle(.plain)
                .font(.body)
                .foregroundStyle(.white)
                .submitLabel(.send)
                .focused($isFocused)
                .autocorrectionDisabled(false)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Theme.surface))
                .onSubmit { send() }

            HStack(spacing: 10) {
                ActionButton(title: "Send", symbol: "return", tint: Theme.accent.opacity(0.26)) {
                    send()
                }
                ActionButton(title: "Enter key", symbol: "arrow.turn.down.left",
                             tint: Theme.surface) {
                    controller.press(.center)
                    dismiss()
                }
            }

            Text("Spaces are escaped for adb; the text lands in whatever field has focus on the TV.")
                .font(.caption2)
                .foregroundStyle(Theme.secondaryText)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Theme.deep)
        .onAppear { isFocused = true }
    }

    @MainActor
    private func send() {
        let value = text
        guard !value.isEmpty, !isSending else { return }
        isSending = true
        Task { @MainActor in
            await controller.sendText(value)
            isSending = false
            text = ""
        }
    }
}
