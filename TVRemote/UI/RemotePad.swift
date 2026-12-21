//
//  RemotePad.swift
//  TVRemote
//
//  The D-pad and everything a hand expects around it. Volume and the arrow keys repeat
//  while held, because that is what a physical remote does; the OK key doubles as a joystick,
//  so a thumb can drag from it onto any arrow and keep walking without lifting; the
//  controller's queue then paces the presses so the TV's input pipeline keeps up.
//
//  Skip and volume sit at the top, then play/pause on its own, then the pad — the control a
//  thumb rests on for whole seconds — followed by the navigation keys, with wake and sleep at
//  the very bottom.
//

import SwiftUI

struct RemotePad: View {
    @ObservedObject var controller: TVRemoteController
    @Binding var showsKeyboard: Bool

    private let arrow: CGFloat = 60

    /// The arrow the joystick centre is holding, so the ring lights the same key.
    @State private var steered: TVKey?

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 16) {
                transportRow
                volumeRow
                playRow
                dPad
                systemRow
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
        JoystickCenter(controller: controller, steered: $steered, diameter: 88)
    }

    private func arrowButton(_ key: TVKey) -> some View {
        HoldKey(key: key, controller: controller, diameter: arrow,
                tint: .white.opacity(0.07), isSteered: steered == key)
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
            KeyButton(symbol: TVKey.next.systemImage, title: "Next", diameter: 46) {
                controller.press(.next)
            }
            KeyButton(symbol: TVKey.fastForward.systemImage, title: "Forward", diameter: 46) {
                controller.press(.fastForward)
            }
        }
    }

    /// Play/pause sits on its own between the volume rocker and the pad: it is the one transport
    /// key a thumb finds by position rather than by looking.
    private var playRow: some View {
        Button {
            Haptics.firm()
            controller.press(.playPause)
        } label: {
            Image(systemName: TVKey.playPause.systemImage)
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 72, height: 72)
                .background(Circle().fill(Theme.accent.opacity(0.30)))
                .overlay(Circle().strokeBorder(.white.opacity(0.14), lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(PressableStyle())
        .accessibilityLabel("Play or pause")
    }

    private var volumeRow: some View {
        SectionCard("Volume") {
            VStack(spacing: 6) {
                HStack(spacing: 12) {
                    HoldKey(key: .volumeDown, controller: controller, diameter: 54)
                    HoldKey(key: .volumeMute, controller: controller, diameter: 54)
                    HoldKey(key: .volumeUp, controller: controller, diameter: 54)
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
