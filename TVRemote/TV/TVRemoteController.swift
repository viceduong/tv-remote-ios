//
//  TVRemoteController.swift
//  TVRemote
//
//  Everything the UI can do to the TV, in one place: connection lifecycle, key presses,
//  app launching, Plex deep links, screenshots and the state readout.
//
//  Two behaviours are deliberate rather than incidental:
//
//    * Key presses are queued and paced. The TV is a 1.5 GB 2015 SoC; a finger mashing the
//      D-pad produces key events faster than its input pipeline drains, and dropped events
//      read as "the remote lags". The queue holds at most three presses and sheds the rest.
//    * Every command is fire-and-report. Nothing here retries: if the TV went to sleep, the
//      honest answer is an error in the console, not a silent command lost in a retry loop.
//

import Combine
import Foundation
import UIKit

/// `ObservableObject` rather than `@Observable`: the deployment target is iOS 15 (the phone
/// this runs on is on 15.6.1), and the Observation framework starts at iOS 17.
///
/// Every property the UI reads is `@Published`; the session plumbing is deliberately not, so a
/// reconnecting socket does not redraw five panels per chunk.
@MainActor
final class TVRemoteController: ObservableObject {

    // MARK: - Transport state

    enum Status: Equatable {
        case disconnected
        case connecting(ADBConnectionStage)
        case connected
        case failed(String)
    }

    struct LogEntry: Identifiable, Sendable {
        enum Kind: Sendable {
            case info, command, error
        }

        let id = UUID()
        let time: Date
        let text: String
        let kind: Kind
    }

    @Published private(set) var status: Status = .disconnected
    @Published private(set) var model: String?
    @Published private(set) var state: TVCommands.State = .empty
    @Published private(set) var screenshot: UIImage?
    @Published private(set) var isCapturing = false
    @Published private(set) var isScanning = false
    @Published private(set) var discovered: [TVProbeResult] = []
    /// Live one-line status for the scan button ("Checked 96 of 254…").
    @Published private(set) var scanProgress: String?
    /// Set when discovery cannot proceed; carries the reason and the fix.
    @Published private(set) var scanBlock: TVDiscoveryBlock?
    @Published private(set) var isProbing = false
    /// Result of the last manual address probe, worded as advice.
    @Published private(set) var probeReport: String?
    @Published private(set) var activity: [LogEntry] = []

    /// The address last used; persisted so the app reconnects on launch.
    @Published var host: String {
        didSet { UserDefaults.standard.set(host, forKey: Self.hostKey) }
    }

    /// The TV's MAC address, for waking it over the network before a scan. Persisted,
    /// relearned from the TV on every successful connection, and editable in case the
    /// wrong one is on file.
    @Published var macAddress: String {
        didSet { UserDefaults.standard.set(macAddress, forKey: Self.macKey) }
    }

    private static let hostKey = "dev.pi.tvremote.host"
    private static let macKey = "dev.pi.tvremote.mac"

    private var device: ADBDevice?
    private var identity: ADBKey?
    private var queuedKeys: [TVKey] = []
    private var isDrainingKeys = false
    private var connectTask: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    private var didAutoConnect = false

    init() {
        host = UserDefaults.standard.string(forKey: Self.hostKey) ?? ""
        macAddress = UserDefaults.standard.string(forKey: Self.macKey) ?? WakeOnLan.firstRunDefault
    }

    var isConnected: Bool { status == .connected }

    var statusText: String {
        switch status {
        case .disconnected: return "Not connected"
        case .connecting(.openingSocket): return "Opening socket…"
        case .connecting(.handshaking): return "Handshaking…"
        case .connecting(.awaitingApprovalOnTV): return "Approve on the TV"
        case .connecting(.connected): return "Connected"
        case .connected: return model ?? "Connected"
        case .failed(let reason): return reason
        }
    }

    var isFailing: Bool {
        if case .failed = status { return true }
        return false
    }

    // MARK: - Connection

    /// Called once when the remote screen appears: reuse the stored address silently.
    func autoConnect() {
        guard !didAutoConnect else { return }
        didAutoConnect = true
        guard !host.isEmpty, status == .disconnected else { return }
        connect()
    }

    func connect() {
        connect(to: host)
    }

    func connect(to target: String) {
        let address = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else {
            status = .failed("Enter the TV's address, or scan for it")
            return
        }
        host = address
        connectTask?.cancel()
        connectTask = Task { await self.open(address) }
    }

    private func open(_ address: String) async {
        await teardown()
        state = .empty
        model = nil
        status = .connecting(.openingSocket)
        record("Connecting to \(address):\(TVDiscovery.adbPort)", kind: .info)

        do {
            let identity: ADBKey
            if let existing = self.identity {
                identity = existing
            } else {
                identity = try ADBKey.loadOrCreate()
                self.identity = identity
            }

            let device = try await ADBDevice.connect(
                host: address,
                key: identity,
                onStage: { [weak self] stage in
                    Task { @MainActor in self?.connectionStageChanged(stage) }
                },
                onClose: { [weak self] error in
                    Task { @MainActor in self?.connectionDied(error) }
                })

            self.device = device
            status = .connected
            let banner = await device.banner
            model = Self.model(fromBanner: banner)
            record(model.map { "Connected to \($0)" } ?? "Connected", kind: .info)
            await refreshState()
            await learnMAC()
        } catch {
            status = .failed(message(for: error))
            record(message(for: error), kind: .error)
        }
    }

    private func connectionStageChanged(_ stage: ADBConnectionStage) {
        guard case .connecting = status else { return }
        status = .connecting(stage)
        if stage == .awaitingApprovalOnTV {
            record("Waiting for the TV's approval dialog", kind: .info)
        }
    }

    private func connectionDied(_ error: ADBError) {
        guard device != nil else { return }
        device = nil
        queuedKeys.removeAll()
        status = .failed(message(for: error))
        record("Session lost: \(message(for: error))", kind: .error)
    }

    func disconnect() async {
        connectTask?.cancel()
        connectTask = nil
        await teardown()
        status = .disconnected
        state = .empty
        screenshot = nil
        record("Disconnected", kind: .info)
    }

    private func teardown() async {
        if let device { await device.close() }
        device = nil
        queuedKeys.removeAll()
    }

    // MARK: - Keys

    func press(_ key: TVKey) {
        guard isConnected else { return }
        guard queuedKeys.count < 3 else { return }
        queuedKeys.append(key)
        guard !isDrainingKeys else { return }
        isDrainingKeys = true
        Task { await self.drainKeys() }
    }

    /// Volume is the one control people hold down, so it gets a short repeat burst.
    func pressRepeatedly(_ key: TVKey, times: Int = 3) {
        for _ in 0 ..< max(1, times) { press(key) }
    }

    private func drainKeys() async {
        defer { isDrainingKeys = false }
        while !queuedKeys.isEmpty {
            guard let device, isConnected else {
                queuedKeys.removeAll()
                return
            }
            let key = queuedKeys.removeFirst()
            do {
                _ = try await device.shell(TVCommands.keyEvent(key))
                record(key.title, kind: .command)
            } catch {
                queuedKeys.removeAll()
                fail(error)
                return
            }
            // Let the TV's input pipeline breathe; without this, arrows are swallowed.
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
    }

    // MARK: - Text

    func sendText(_ text: String) async {
        guard let device, isConnected, !text.isEmpty else { return }
        do {
            _ = try await device.shell(TVCommands.text(text))
            record("Typed \"\(text)\"", kind: .command)
        } catch {
            fail(error)
        }
    }

    // MARK: - Apps

    func launch(_ app: TVApp) async {
        guard let device, isConnected else { return }
        do {
            let output = try await device.shell(TVCommands.launch(app.package))
            // `monkey` reports "No activities found" on stdout and still exits 0.
            if output.contains("No activities found") {
                record("\(app.name) is not installed", kind: .error)
            } else {
                record("Opened \(app.name)", kind: .command)
            }
            await refreshState()
        } catch {
            fail(error)
        }
    }

    func openPlex(source: PlexSource, tab: PlexTab) async {
        guard let device, isConnected else { return }
        do {
            _ = try await device.shell(
                TVCommands.open(uri: PlexLink.uri(source: source, tab: tab),
                                package: TVAppCatalog.plex.package))
            record("Plex › \(source.title) › \(tab.title)", kind: .command)
            await refreshState()
        } catch {
            fail(error)
        }
    }

    func forceStop(_ app: TVApp) async {
        guard let device, isConnected else { return }
        do {
            _ = try await device.shell(TVCommands.forceStop(app.package))
            record("Force-stopped \(app.name)", kind: .command)
            await refreshState()
        } catch {
            fail(error)
        }
    }

    // MARK: - Power

    func wake() async {
        await send(TVCommands.keyEvent(.wake), label: "Wake")
    }

    /// Wake a sleeping TV over the network. Unlike `wake()` this needs no adb session —
    /// it broadcasts a Wake-on-LAN magic packet to the stored MAC address, so it works
    /// while the TV is in standby, provided the TV has Remote start enabled.
    func wakeOverNetwork() {
        guard let mac = WakeOnLan.parse(macAddress) else {
            record("No usable wake-up address — enter the TV's MAC address to wake it over the network", kind: .error)
            return
        }
        let sent = WakeOnLan.send(mac: mac, subnetPrefix: TVDiscovery.localSubnetPrefix())
        record(sent
               ? "Sent a wake-up packet to \(WakeOnLan.format(mac))"
               : "Could not send the wake-up packet. Is the phone on the TV's network?",
               kind: sent ? .info : .error)
    }

    func sleep() async {
        await send(TVCommands.keyEvent(.sleep), label: "Sleep")
    }

    /// The documented repair for Plex losing HTTPS after a power cut resets the clock.
    func resyncClock() async {
        await send(TVCommands.resyncClock, label: "Re-synced the TV clock")
    }

    // MARK: - State

    func refreshState() async {
        guard let device, isConnected else { return }
        do {
            let output = try await device.shell(TVCommands.stateDump)
            state = TVCommands.parseState(output)
        } catch {
            fail(error)
        }
    }

    /// Remember how to wake this TV. Reads the MAC of the wired (then wireless)
    /// interface from the TV itself once connected, so the field only needs typing when
    /// the TV was never connected to. Best-effort: a failure leaves the stored address be.
    private func learnMAC() async {
        guard let device, isConnected else { return }
        for interface in ["eth0", "wlan0"] {
            guard let output = try? await device.shell("cat /sys/class/net/\(interface)/address") else { continue }
            let candidates = [output] + output.split(whereSeparator: \.isWhitespace).map(String.init)
            for candidate in candidates {
                guard let mac = WakeOnLan.parse(candidate) else { continue }
                let formatted = WakeOnLan.format(mac)
                if formatted != macAddress {
                    macAddress = formatted
                    record("Wake-up address \(formatted) learned from the TV", kind: .info)
                }
                return
            }
        }
    }

    func refreshScreenshot() async {
        guard let device, isConnected, !isCapturing else { return }
        isCapturing = true
        defer { isCapturing = false }
        let started = Date()
        do {
            let png = try await device.screenshot()
            guard let image = UIImage(data: png) else {
                throw ADBError.deviceError("the TV sent an image the phone could not read")
            }
            screenshot = image
            let elapsed = Date().timeIntervalSince(started)
            record(String(format: "Screenshot %ld KB in %.1f s", png.count / 1024, elapsed),
                   kind: .command)
        } catch {
            fail(error)
        }
    }

    /// Escape hatch: anything not worth a button, typed straight into `adb shell`.
    @discardableResult
    func run(_ command: String) async -> String? {
        guard let device, isConnected else { return nil }
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        record("$ \(trimmed)", kind: .command)
        do {
            return try await device.shell(trimmed, timeout: 60)
        } catch {
            fail(error)
            return nil
        }
    }

    // MARK: - Discovery

    /// Finds the TV. Discovery decides its own strategy (Bonjour, then a /24 sweep) and
    /// reports progress as events, so nothing here has to know how it is done.
    func scan() {
        guard !isScanning else { return }
        discovered.removeAll()
        scanBlock = nil
        probeReport = nil
        scanProgress = "Looking for the TV…"
        isScanning = true
        record("Looking for the TV", kind: .info)
        scanTask = Task {
            await wakeBeforeScan()
            guard !Task.isCancelled else { isScanning = false; return }
            for await event in TVDiscovery.discover() {
                switch event {
                case .note(let text):
                    scanProgress = text
                    record(text, kind: .info)
                case .found(let result):
                    guard !discovered.contains(where: { $0.host == result.host }) else { continue }
                    discovered.append(result)
                    discovered.sort { Self.lastOctet($0.host) < Self.lastOctet($1.host) }
                    scanProgress = "Found \(result.displayName) at \(result.host)"
                    record(scanProgress ?? "", kind: .info)
                case .progress(let checked, let total):
                    scanProgress = "Checked \(checked) of \(total)…"
                case .blocked(let block):
                    scanBlock = block
                    record(block.message, kind: .error)
                case .finished(let summary):
                    let text = summary.describe()
                    scanProgress = nil
                    record(text, kind: summary.found > 0 ? .info : .error)
                }
            }
            isScanning = false
            scanProgress = nil
            // Fill the field so the next launch auto-connects, without connecting behind the
            // user's back.
            if host.trimmingCharacters(in: .whitespaces).isEmpty, let first = discovered.first {
                host = first.host
            }
        }
    }

    /// Wake first, then look. A sleeping BRAVIA answers nothing — not Bonjour, not port
    /// 5555 — so scanning it cold always reads as “not found”. Send the wake packet, then
    /// poll the last known address until adbd answers (a cold TV takes seconds to come
    /// up); with no address on file, wait briefly and let discovery find it awake.
    private func wakeBeforeScan() async {
        guard let mac = WakeOnLan.parse(macAddress) else { return }
        scanProgress = "Waking the TV…"
        record("Waking the TV (\(WakeOnLan.format(mac)))", kind: .info)
        _ = WakeOnLan.send(mac: mac, subnetPrefix: TVDiscovery.localSubnetPrefix())

        let knownHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if knownHost.isEmpty {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            return
        }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if Task.isCancelled { return }
            if case .found = await TVDiscovery.probe(host: knownHost, timeout: 0.8) {
                record("\(knownHost) is answering", kind: .info)
                return
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        record("The TV has not answered yet — scanning anyway", kind: .info)
    }

    func stopScan() {
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
        scanProgress = nil
    }

    /// Probes one address the user typed and explains what came back. Worth its own button
    /// because "not found" and "found but the port is closed" need different fixes.
    func testAddress(_ address: String) async {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            probeReport = "Enter the address the TV reports under Settings ▸ Network."
            return
        }
        isProbing = true
        probeReport = "Probing \(value):\(TVDiscovery.adbPort)…"
        let outcome = await TVDiscovery.probe(host: value, timeout: 3)
        switch outcome {
        case .found(let result):
            probeReport = result.requiresApproval
                ? "\(result.host) is an adb device. Connecting will ask for approval on the TV."
                : "\(result.displayName) at \(result.host) already trusts this iPhone — tap the arrow."
        case .failed(.refused):
            probeReport = "\(value) is reachable but \(TVDiscovery.adbPort) is closed. Turn on Developer options ▸ Network debugging, or wake the TV."
        case .failed(.unroutable):
            probeReport = "No route to \(value). This iPhone is on another network or subnet."
        case .failed(.denied):
            probeReport = TVDiscoveryBlock.localNetworkDenied.message
        case .failed(.notADB):
            probeReport = "\(value) answered, but it does not speak adb."
        case .failed(.timedOut):
            probeReport = "\(value) did not answer in 3 s. The TV may be in standby with remote start off."
        }
        isProbing = false
    }

    // MARK: - Helpers

    private func send(_ command: String, label: String) async {
        guard let device, isConnected else { return }
        do {
            _ = try await device.shell(command)
            record(label, kind: .command)
            await refreshState()
        } catch {
            fail(error)
        }
    }

    private func fail(_ error: Error) {
        record(message(for: error), kind: .error)
    }

    private func message(for error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    private func record(_ text: String, kind: LogEntry.Kind) {
        activity.insert(LogEntry(time: Date(), text: text, kind: kind), at: 0)
        if activity.count > 120 { activity.removeLast(activity.count - 120) }
    }

    private static func lastOctet(_ host: String) -> Int {
        Int(host.split(separator: ".").last ?? "0") ?? 0
    }

    private static func model(fromBanner banner: String) -> String? {
        guard let range = banner.range(of: "ro.product.model=") else { return nil }
        let value = banner[range.upperBound...].prefix { $0 != ";" && $0 != "\0" }
        return value.isEmpty ? nil : String(value)
    }
}

extension TVRemoteController.Status {
    var stage: ADBConnectionStage? {
        if case .connecting(let stage) = self { return stage }
        return nil
    }
}
