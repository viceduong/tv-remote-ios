//
//  ConnectSheet.swift
//  TVRemote
//
//  Where the TV is chosen. The address is DHCP, so there are three ways in: type what the TV
//  reports under Settings ▸ Device ▸ Network, probe one address to find out exactly what is
//  wrong with it, or let discovery find it (Bonjour first, then a /24 sweep).
//
//  Two things here touch the TV and both are explicit presses: waking sends a magic packet, and
//  pairing asks the TV to put six characters on screen. A connect asks for nothing — the remote
//  session either handshakes with the stored identity or it does not.
//

import SwiftUI
import UIKit

struct ConnectSheet: View {
    @ObservedObject var controller: TVRemoteController

    @State private var address = ""
    @State private var code = ""
    @FocusState private var isEditing: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        // NavigationStack and .topBarTrailing are iOS 16/17; NavigationView with
        // .navigationBarTrailing behaves identically for a single-page sheet on iOS 15.
        NavigationView {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 14) {
                    addressCard
                    if controller.status.wantsPairing || controller.pairingStarted { pairingCard }
                    wakeCard
                    if let block = controller.scanBlock { permissionCard(block) }
                    scanCard
                    if !controller.discovered.isEmpty { resultsCard }
                    failureCard
                    hintCard
                }
                .padding(16)
            }
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("Connect")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(Theme.accent)
                }
            }
        }
        // Configures the NavigationView, so it has to sit on the container, not inside it.
        .navigationViewStyle(.stack)
        .preferredColorScheme(.dark)
        .onAppear {
            address = controller.host
            if address.isEmpty { controller.scan() }
        }
    }

    // MARK: - Cards

    private var addressCard: some View {
        SectionCard("TV address") {
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    TextField("192.168.1.25", text: $address)
                        .textFieldStyle(.plain)
                        .font(.body.monospaced())
                        .foregroundStyle(.white)
                        .keyboardType(.numbersAndPunctuation)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                        .focused($isEditing)
                        .onSubmit { connect() }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.black.opacity(0.30)))

                    Button {
                        Haptics.tap()
                        Task { await controller.testAddress(address) }
                    } label: {
                        Group {
                            if controller.isProbing {
                                ProgressView().controlSize(.small).tint(.white)
                            } else {
                                Image(systemName: "stethoscope")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                        }
                        .frame(width: 46, height: 46)
                        .background(Circle().fill(Theme.surface))
                        .overlay(Circle().strokeBorder(.white.opacity(0.12), lineWidth: 1))
                    }
                    .buttonStyle(PressableStyle())
                    .disabled(controller.isProbing)
                    .accessibilityLabel("Test address")

                    Button {
                        Haptics.firm()
                        connect()
                    } label: {
                        Image(systemName: "arrow.right")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 46, height: 46)
                            .background(Circle().fill(Theme.accent.opacity(0.30)))
                            .overlay(Circle().strokeBorder(.white.opacity(0.12), lineWidth: 1))
                    }
                    .buttonStyle(PressableStyle())
                    .accessibilityLabel("Connect")
                }

                if let report = controller.probeReport {
                    Text(report)
                        .font(.caption2)
                        .foregroundStyle(Theme.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }

                presetRow
                portsRow

                if controller.isConnected {
                    ActionButton(title: "Disconnect", symbol: "wifi.slash", tint: Theme.surface) {
                        Task { @MainActor in
                            await controller.disconnect()
                            dismiss()
                        }
                    }
                }
            }
        }
    }

    /// One tap fills the address that works from anywhere. The home network's DHCP address
    /// is still what Scan finds, and typing it is still allowed — this is only a shortcut.
    private var presetRow: some View {
        Button {
            Haptics.tap()
            isEditing = false
            address = TVEndpoint.defaultHost
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "globe")
                    .font(.caption.weight(.semibold))
                Text("Internet · \(TVEndpoint.defaultHost)")
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Capsule().fill(Theme.key))
            .overlay(Capsule().strokeBorder(.white.opacity(0.08), lineWidth: 1))
        }
        .buttonStyle(PressableStyle())
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The two doors that cannot be typed into one address field. Empty means the protocol's
    /// own port; a tunnel that forwards elsewhere can say so here.
    private var portsRow: some View {
        HStack(spacing: 8) {
            portField("Pair port", placeholder: "6467", text: $controller.pairPortText)
            portField("ADB port", placeholder: "5555", text: $controller.adbPortText)
        }
    }

    private func portField(_ label: String, placeholder: String,
                           text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(Theme.secondaryText)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(.body.monospaced())
                .foregroundStyle(.white)
                .keyboardType(.numberPad)
                .autocapitalization(.none)
                .autocorrectionDisabled()
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.black.opacity(0.30)))
        }
    }

    /// Pairing is the one step the TV has to witness: it holds a session open, puts six
    /// characters on screen, and accepts them once. Shown whenever the TV has refused this
    /// iPhone, so the fix sits where the refusal is read.
    ///
    /// Two presses rather than one because they answer different questions — "ask the TV" and
    /// "send what it showed" — and the TV only checks a code against a session it is already
    /// holding, so sending one first would be silently wrong.
    private var pairingCard: some View {
        SectionCard("Pair with the TV") {
            VStack(alignment: .leading, spacing: 10) {
                Text("Press Pair and the TV shows six characters. Type them here within a minute "
                     + "or so, before the TV gives up on the code.")
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)

                TextField("ABC123", text: $code)
                    .textFieldStyle(.plain)
                    .font(.system(.title3, design: .monospaced).weight(.semibold))
                    .foregroundStyle(.white)
                    .keyboardType(.asciiCapable)
                    .autocapitalization(.allCharacters)
                    .autocorrectionDisabled()
                    .onSubmit { submitCode() }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.black.opacity(0.30)))

                HStack(spacing: 10) {
                    ActionButton(title: controller.pairingStarted ? "Pair again" : "Pair",
                                 symbol: "number",
                                 tint: Theme.surface,
                                 isEnabled: !controller.isPairing,
                                 isBusy: controller.isPairing) {
                        isEditing = false
                        Task { await controller.startPairing() }
                    }
                    ActionButton(title: controller.isSubmittingCode ? "Sending…" : "Send the code",
                                 symbol: "checkmark",
                                 isEnabled: controller.pairingStarted && !controller.isSubmittingCode,
                                 isBusy: controller.isSubmittingCode) {
                        submitCode()
                    }
                }

                ActionButton(title: "Cancel pairing", symbol: "xmark", tint: Theme.surface) {
                    isEditing = false
                    controller.cancelPairing()
                }
            }
        }
    }

    private func submitCode() {
        let value = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        isEditing = false
        Task { await controller.submitPairingCode(value) }
        code = ""
    }

    /// Waking is its own step rather than a side effect of scanning. A TV in standby
    /// answers nothing, so the useful thing to show is whether the packet went out and
    /// whether the TV came back — the user then decides to scan.
    private var wakeCard: some View {
        SectionCard("Wake the TV") {
            VStack(alignment: .leading, spacing: 10) {
                TextField("Wake-up address (MAC)", text: $controller.macAddress)
                    .textFieldStyle(.plain)
                    .font(.body.monospaced())
                    .foregroundStyle(.white)
                    .keyboardType(.asciiCapable)
                    .autocapitalization(.none)
                    .autocorrectionDisabled()
                    .onSubmit { wake() }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.black.opacity(0.30)))

                ActionButton(title: "Ask the TV for its MAC",
                             symbol: "arrow.down.doc",
                             tint: Theme.surface,
                             isEnabled: controller.isConnected) {
                    isEditing = false
                    Task { await controller.askTVForMAC() }
                }

                ActionButton(title: controller.isWaking ? "Waking the TV…" : "Wake it now",
                             symbol: "sun.max",
                             tint: Theme.surface,
                             isEnabled: !controller.isWaking && canWake,
                             isBusy: controller.isWaking) {
                    wake()
                }

                if let report = controller.wakeReport {
                    Text(report)
                        .font(.caption2)
                        .foregroundStyle(Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text("A TV in standby answers nothing until it wakes, so wake it first, then scan. "
                     + "An empty address is learned from the TV on connect; asking for it yourself "
                     + "opens a shell session, which the TV may want you to approve. Remote start "
                     + "must be on at the TV for this to reach it.")
                    .font(.caption2)
                    .foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var canWake: Bool { WakeOnLan.parse(controller.macAddress) != nil }

    private func wake() {
        isEditing = false
        Task { await controller.wakeTV() }
    }

    /// Shown only when discovery gave up for a reason the user has to fix. iOS never tells an
    /// app that its local-network access was refused, so the app has to say it for it.
    private func permissionCard(_ block: TVDiscoveryBlock) -> some View {
        SectionCard("Blocked") {
            VStack(alignment: .leading, spacing: 10) {
                Text(block.message)
                    .font(.caption)
                    .foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                if block == .localNetworkDenied {
                    ActionButton(title: "Open Settings", symbol: "gearshape", tint: Theme.surface) {
                        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                        UIApplication.shared.open(url)
                    }
                }
            }
        }
    }

    private var scanCard: some View {
        SectionCard("Scan this network") {
            VStack(alignment: .leading, spacing: 10) {
                Button {
                    if controller.isScanning {
                        controller.stopScan()
                    } else {
                        Haptics.tap()
                        controller.scan()
                    }
                    isEditing = false
                } label: {
                    HStack(spacing: 8) {
                        if controller.isScanning {
                            ProgressView().controlSize(.small).tint(.white)
                        } else {
                            Image(systemName: "wifi")
                                .font(.footnote.weight(.semibold))
                        }
                        Text(controller.isScanning ? "Scanning…" : "Search for the TV")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Theme.accent.opacity(0.20)))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(.white.opacity(0.08), lineWidth: 1))
                }
                .buttonStyle(PressableStyle())

                if let progress = controller.scanProgress {
                    Text(progress)
                        .font(.caption2)
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("If the TV is asleep, wake it first — a scan will also try to wake it, "
                         + "then probe 254 addresses on port "
                         + "\(String(controller.endpoint.adbPort))."
                         + (controller.endpoint.isLocal ? ""
                            : " A scan only sees this phone's own network, so an internet "
                              + "address is reached by typing it above instead."))
                        .font(.caption2)
                        .foregroundStyle(Theme.secondaryText)
                }
            }
        }
    }

    private var resultsCard: some View {
        SectionCard("Found") {
            VStack(spacing: 8) {
                ForEach(controller.discovered) { result in
                    Button {
                        Haptics.firm()
                        address = result.host
                        controller.connect(to: result.host)
                        dismiss()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: result.requiresApproval
                                  ? "exclamationmark.shield" : "tv")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(result.requiresApproval
                                                 ? Theme.warning : Theme.success)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(result.displayName)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                Text("\(result.host):\(String(result.port))"
                                     + (result.requiresApproval ? " · needs approval" : " · paired"))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(Theme.secondaryText)
                            }
                            Spacer(minLength: 6)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(Theme.secondaryText)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Theme.key))
                    }
                    .buttonStyle(PressableStyle())
                }
            }
        }
    }

    /// Where a failed connection can actually be read.
    ///
    /// The status pill is one line with `.truncationMode(.middle)`, which is how a four-line
    /// explanation became "The TV stopped connection request..". The full text, the socket's own
    /// account of its route and the follow-up probe all live here instead — and it copies, so the
    /// answer can leave the phone.
    @ViewBuilder
    private var failureCard: some View {
        if let failure = controller.connectFailure {
            SectionCard("Why it failed") {
                VStack(alignment: .leading, spacing: 10) {
                    Text(failure)
                        .font(.caption.monospaced())
                        .foregroundStyle(Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    HStack(spacing: 10) {
                        ActionButton(title: "Copy", symbol: "doc.on.doc", tint: Theme.surface) {
                            UIPasteboard.general.string = controller.failureReport
                            Haptics.tap()
                        }
                        Text(AppBuild.stamp)
                            .font(.caption2.monospaced())
                            .foregroundStyle(Theme.secondaryText)
                    }
                }
            }
        }
    }

    private var hintCard: some View {
        SectionCard("First time") {
            VStack(alignment: .leading, spacing: 6) {
                Text("The TV shows an “Allow USB debugging” dialog the first time. Accept it with "
                     + "the Sony remote and tick “Always allow” — the key is remembered.")
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
                Text("If the TV says it does not recognise this iPhone, use Pair above: the code "
                     + "the TV puts on screen is what authorises this app for keys and volume.")
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
                Text("Enable it on the TV first: Settings ▸ Device ▸ About ▸ tap Build five times, "
                     + "then Developer options ▸ Network debugging.")
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
                Text("To wake a sleeping TV before scanning, turn on Settings ▸ Network ▸ "
                     + "Remote start on the TV and set its MAC address above.")
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
                // Always visible, not only after a failure: "am I running the build I was just
                // sent?" is a question this app asked the hard way, and a commit stamp answers it
                // at a glance.
                Text(AppBuild.stamp)
                    .font(.caption2.monospaced())
                    .foregroundStyle(Theme.secondaryText.opacity(0.7))
                    .padding(.top, 2)
            }
        }
    }

    // MARK: - Actions

    @MainActor
    private func connect() {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            isEditing = true
            return
        }
        Haptics.firm()
        controller.connect(to: value)
        dismiss()
    }
}
