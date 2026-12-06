//
//  ConnectSheet.swift
//  TVRemote
//
//  Where the TV is chosen. The address is DHCP, so there are two ways in: type what the TV
//  reports under Settings ▸ Device ▸ Network, or sweep the /24 for anything that answers
//  like adb. The sweep never prompts the TV — the approval dialog only appears once a public
//  key has been sent, which only a real connect does.
//

import SwiftUI

struct ConnectSheet: View {
    @ObservedObject var controller: TVRemoteController

    @State private var address = ""
    @FocusState private var isEditing: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        // NavigationStack and .topBarTrailing are iOS 16/17; NavigationView with
        // .navigationBarTrailing behaves identically for a single-page sheet on iOS 15.
        NavigationView {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 14) {
                    addressCard
                    scanCard
                    if !controller.discovered.isEmpty { resultsCard }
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

                Text("Probes 254 addresses on port \(String(TVDiscovery.adbPort)) — about ten seconds.")
                    .font(.caption2)
                    .foregroundStyle(Theme.secondaryText)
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

    private var hintCard: some View {
        SectionCard("First time") {
            VStack(alignment: .leading, spacing: 6) {
                Text("The TV shows an “Allow USB debugging” dialog the first time. Accept it with "
                     + "the Sony remote and tick “Always allow” — the key is remembered.")
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
                Text("Enable it on the TV first: Settings ▸ Device ▸ About ▸ tap Build five times, "
                     + "then Developer options ▸ Network debugging.")
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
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
