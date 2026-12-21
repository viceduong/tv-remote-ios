//
//  TVRemoteController.swift
//  TVRemote
//
//  Everything the UI can do to the TV, in one place: connection lifecycle, key presses,
//  app launching, Plex deep links, screenshots and the state readout.
//
//  Two transports, and the split between them is measured rather than assumed:
//
//    * The Google TV remote protocol (port 6466) is the primary session. Keys, volume and
//      power go through it because it is the TV's own remote control channel: a key press is
//      one small write, the TV answers in milliseconds, and nothing on the TV has to be
//      authorised for it.
//    * adb (port 5555) is an auxiliary session, opened only when something needs a shell:
//      launching an app, a Plex deep link, a screenshot, the console, force-stop, and reading
//      the MAC off the interface. It is deliberately not the front door — it needs Developer
//      options and an approval dialog — but this 2015 BRAVIA refuses app links over the remote
//      protocol (every attempt comes back as `remote_error`), so those commands truly have no
//      other route.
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

    /// How far a connection attempt has got. Three waits, in order, and each one has a
    /// different fix if it never ends.
    enum Stage: Equatable {
        case openingSocket
        case handshaking
        case waitingForTV
    }

    enum Status: Equatable {
        case disconnected
        case connecting(Stage)
        /// The TV is up and answering, but does not recognise this iPhone's certificate. Only
        /// pairing fixes it, so it is its own state rather than a failure.
        case needsPairing(String)
        case connected
        case failed(String)
    }

    /// The adb session's state, kept apart from `status` on purpose: the remote session is what
    /// makes the app usable, and an aux session that is slow or refused must not take the keys
    /// down with it.
    enum AuxStatus: Equatable {
        case idle
        case opening
        case ready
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
    @Published private(set) var auxStatus: AuxStatus = .idle
    @Published private(set) var model: String?
    /// What the TV says about its own volume. Arrives unsolicited, so it is always the level the
    /// TV is actually at, not what this app last asked for.
    @Published private(set) var volume: TVVolume?
    /// The foreground app's package, as the TV reports it.
    @Published private(set) var currentApp: String?
    @Published private(set) var isPairing = false
    @Published private(set) var isSubmittingCode = false
    /// True once the TV has been asked for a code and is holding a pairing session open. The
    /// code field is useless before this, because the TV only checks codes for a session it is
    /// already holding.
    @Published private(set) var pairingStarted = false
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
    @Published private(set) var isWaking = false
    /// What the last manual wake achieved, worded as advice.
    @Published private(set) var wakeReport: String?
    /// The full text of the last failure — a connect that never opened, a session that died, a
    /// pairing that could not start: the error, the socket's own notes, and what a follow-up
    /// probe could still see of the TV. The status pill is one short line on purpose, so this is
    /// where a failure is actually read, and every path that sets `.failed` fills it.
    @Published private(set) var connectFailure: String?
    @Published private(set) var activity: [LogEntry] = []

    /// The address last used; persisted so the app reconnects on launch. May carry a remote
    /// port (`tv.2031.lol:16466`), because one text field is all an address bar should be.
    @Published var host: String {
        didSet {
            UserDefaults.standard.set(host, forKey: Self.hostKey)
            syncEndpoint()
        }
    }

    /// Optional overrides for the two doors that cannot be typed into the address field. Empty
    /// means the protocol's own port, which is what a TV on the home network wants.
    @Published var pairPortText: String {
        didSet {
            UserDefaults.standard.set(pairPortText, forKey: Self.pairPortKey)
            syncEndpoint()
        }
    }

    @Published var adbPortText: String {
        didSet {
            UserDefaults.standard.set(adbPortText, forKey: Self.adbPortKey)
            syncEndpoint()
        }
    }

    /// Where the TV is, resolved from the address text and the port overrides. Every socket this
    /// controller opens — the remote session, pairing, the adb shell, probes and scans — reads
    /// its host and port from here, so the same build reaches the TV on the home network and
    /// through a name that only resolves on the internet.
    @Published private(set) var endpoint: TVEndpoint

    /// The TV's MAC address, for waking it over the network before a scan. Persisted,
    /// learned from the TV when the field is empty, and editable in case the wrong one is on file.
    @Published var macAddress: String {
        didSet {
            UserDefaults.standard.set(macAddress, forKey: Self.macKey)
            // The last wake report described a different address, so it no longer applies.
            wakeReport = nil
            // A cleared or unreadable field means "ask the TV again", so the attempt that failed
            // to fill it must not stand in the way of the next connect.
            if WakeOnLan.parse(macAddress) == nil { forgetMACAttempt() }
        }
    }

    /// The address whose MAC this app has already gone to the TV for. Reading the MAC means
    /// opening a shell session, and a TV that has not remembered this iPhone's key answers a
    /// shell session with its "Allow USB debugging?" dialog — so the question is asked once per
    /// address, never on every connect, and only when the address on file is unusable.
    private var macLearnAttemptedFor: String

    private static let hostKey = "dev.pi.tvremote.host"
    private static let pairPortKey = "dev.pi.tvremote.pairPort"
    private static let adbPortKey = "dev.pi.tvremote.adbPort"
    private static let macKey = "dev.pi.tvremote.mac"
    private static let macHostKey = "dev.pi.tvremote.macHost"

    private var remote: GoogleTVRemote?
    private var clientIdentity: ClientIdentity?
    private var adbKey: ADBKey?
    private var device: ADBDevice?
    private var auxTask: Task<ADBDevice, Error>?
    private var queuedKeys: [TVKey] = []
    private var isDrainingKeys = false
    private var connectTask: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    private var didAutoConnect = false
    /// Which connect attempt owns the published state. Cancelling the previous task is not
    /// enough: a task suspended in a socket wait does not notice cancellation, so it can wake up
    /// after a newer attempt has already connected and publish its own obsolete failure over the
    /// live session. Every attempt carries the generation it was started with and drops its
    /// result if a newer one has begun.
    private var connectGeneration: UInt64 = 0
    /// Whether the user wants a connection at all. Distinct from `status`: a session that dies
    /// in the background leaves the status failed, but the user's intent is still "connected",
    /// so returning to the app reopens it. An explicit disconnect clears it, and then returning
    /// to the app must not dial the TV again.
    private var wantsConnection = false
    /// Set when the app enters the background and cleared when it returns. iOS does not keep a
    /// socket alive across suspension, so a session that still reads `.connected` on return is a
    /// claim about the past: it is reopened rather than trusted. Control Centre and notification
    /// shades only go `.inactive`, never `.background`, so they do not disturb a good session.
    private var wasBackgrounded = false

    init() {
        // A fresh install points at the name that works from anywhere. An address already on
        // file is the user's own choice and is left alone — the LAN address stays usable by
        // simply typing it.
        let stored = UserDefaults.standard.string(forKey: Self.hostKey) ?? ""
        let address = stored.isEmpty ? TVEndpoint.defaultHost : stored
        host = address
        pairPortText = UserDefaults.standard.string(forKey: Self.pairPortKey) ?? ""
        adbPortText = UserDefaults.standard.string(forKey: Self.adbPortKey) ?? ""
        endpoint = TVEndpoint(host: address)
        macAddress = UserDefaults.standard.string(forKey: Self.macKey) ?? WakeOnLan.firstRunDefault
        macLearnAttemptedFor = UserDefaults.standard.string(forKey: Self.macHostKey) ?? ""
        syncEndpoint()
    }

    /// Re-resolves the endpoint from the address text and the port overrides. Unparseable text
    /// still yields an endpoint carrying the host as typed, so a readout or a log line never
    /// goes blank while the user is mid-edit; connecting is what rejects it.
    private func syncEndpoint() {
        let overrides = TVEndpoint(host: "",
                                   pairPort: TVEndpoint.port(from: pairPortText)
                                       ?? TVEndpoint.defaultPairPort,
                                   adbPort: TVEndpoint.port(from: adbPortText)
                                       ?? TVEndpoint.defaultADBPort)
        if let parsed = TVEndpoint.parse(host, keeping: overrides) {
            endpoint = parsed
        } else {
            endpoint = TVEndpoint(host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                                  pairPort: overrides.pairPort,
                                  adbPort: overrides.adbPort)
        }
    }

    var isConnected: Bool { status == .connected }

    /// Whether anything at all can accept a command. Keys need only the remote session; apps,
    /// screenshots and the console open adb on demand.
    var canCommand: Bool { isConnected }

    var statusText: String {
        switch status {
        case .disconnected: return "Not connected"
        case .connecting(.openingSocket): return "Opening socket…"
        case .connecting(.handshaking): return "Handshaking…"
        case .connecting(.waitingForTV): return "Waiting for the TV…"
        case .needsPairing: return "Needs pairing"
        case .connected: return model ?? "Connected"
        // The pill is one line with `.truncationMode(.middle)`, so the reason turned into
        // "No answer from…TV did not finish" — a sentence nobody can act on. The pill says that
        // it failed and opens the sheet, whose “Why it failed” card holds the whole text.
        case .failed: return "Connection failed"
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
            failFor("Enter the TV's address, or scan for it")
            return
        }
        // A typo in the port is refused here rather than dialled: `tv.2031.lol:64x6` is not an
        // address, and handing it to a socket would produce a failure that explains nothing.
        guard TVEndpoint.parse(address, keeping: endpoint) != nil else {
            failFor("That address cannot be dialled — check the host and the port.")
            return
        }
        host = address
        // Read after `host` was written, so the endpoint carries the port the text names and
        // the overrides the sheet holds.
        let target = endpoint
        connectTask?.cancel()
        connectGeneration &+= 1
        let generation = connectGeneration
        wantsConnection = true
        connectTask = Task { await self.open(target, generation: generation) }
    }

    /// Called when the app goes to the background, so the return can tell a real resume from a
    /// Control Centre visit.
    func wentToBackground() {
        wasBackgrounded = true
    }

    /// Called when the app comes back to the foreground. iOS drops a socket while the app is
    /// suspended, so a session that was healthy when the user switched away is usually dead on
    /// return — and the honest status then reads "Connection failed" until something dials
    /// again. Nothing else does: `autoConnect` runs once per launch. Reopen instead, unless the
    /// user deliberately disconnected or the TV has to be paired first (a reconnect cannot pair).
    func foregrounded() {
        let returning = wasBackgrounded
        wasBackgrounded = false
        guard wantsConnection else { return }
        guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        // A session that was connected when the app left is a stale socket now: the OS closed it
        // during suspension and the read loop may not have noticed yet. Reopen rather than
        // present a connected remote that cannot send a key.
        if returning, status == .connected {
            record("Reopening the session after returning to the app", kind: .info)
            connect()
            return
        }
        guard Self.shouldReconnectOnForeground(wantsConnection: wantsConnection,
                                                status: status) else { return }
        record("Reopening the session after returning to the app", kind: .info)
        connect()
    }

    /// Whether returning to the foreground should dial the TV again. Pure, so it can be pinned
    /// without a controller and a network.
    nonisolated static func shouldReconnectOnForeground(wantsConnection: Bool,
                                                         status: Status) -> Bool {
        guard wantsConnection else { return false }
        switch status {
        case .disconnected, .failed: return true
        // A live or in-flight attempt needs nothing; pairing needs the user, not another dial.
        case .connected, .connecting, .needsPairing: return false
        }
    }

    private func open(_ endpoint: TVEndpoint, generation: UInt64) async {
        await teardown()
        // A newer attempt started while the previous teardown was finishing; it owns the state.
        guard generation == connectGeneration else { return }
        state = .empty
        model = nil
        volume = nil
        currentApp = nil
        status = .connecting(.openingSocket)
        connectFailure = nil
        record("Connecting to \(endpoint.display)", kind: .info)

        let notes = ConnectNotes()

        do {
            let identity: ClientIdentity
            if let existing = self.clientIdentity {
                identity = existing
            } else {
                let loaded = try ClientIdentity.loadOrCreate(onNote: { note in notes.append(note) })
                self.clientIdentity = loaded.identity
                identity = loaded.identity
                if loaded.wasReplaced {
                    // The TV knows a certificate, not this iPhone, so a fresh one cannot connect:
                    // the only useful next step is pairing, and saying so is better than
                    // spending a handshake to be refused.
                    let detail = "This iPhone has a new pairing certificate, so the TV does not "
                        + "recognise it yet. Press Pair and enter the code the TV shows."
                    status = .needsPairing(detail)
                    connectFailure = ConnectDiagnosis.compose(error: detail,
                                                             notes: notes.all,
                                                             verdict: nil)
                    record(detail, kind: .error)
                    return
                }
            }

            let remote = GoogleTVRemote(endpoint: endpoint, identity: identity, clientName: "TV Remote")
            remote.onUpdate = { [weak self] update in
                Task { @MainActor in
                    guard let self, self.owns(generation) else { return }
                    self.apply(update)
                }
            }
            self.remote = remote
            status = .connecting(.handshaking)

            let info = try await remote.connect(onStage: { [weak self] stage in
                Task { @MainActor in self?.stageChanged(stage, generation: generation) }
            })

            // A newer attempt replaced this one while the handshake was in flight. Its session is
            // the one the UI must describe, so close this one quietly and say nothing.
            guard generation == connectGeneration else {
                remote.onUpdate = nil
                remote.close()
                return
            }

            status = .connected
            model = info.summary.isEmpty ? nil : info.summary
            volume = remote.currentVolume
            currentApp = remote.currentApp
            record(model.map { "Connected to \($0)" } ?? "Connected", kind: .info)
            // Only the remote session is required. The TV already told us what it is; the MAC
            // and the state readout can wait until something actually needs a shell — and a
            // shell is a second, separate authentication with the TV, which asks for approval
            // every time it does not recognise the key. So it is asked once per address.
            if Self.needsMACLearning(macOnFile: macAddress, address: endpoint.host,
                                     attemptedFor: macLearnAttemptedFor) {
                Task { await self.learnMAC() }
            }
        } catch {
            // An attempt that has been superseded by a newer one has no verdict to publish:
            // its failure is an artefact of being cancelled, and publishing it would overwrite
            // the state of the attempt the user actually asked for.
            guard generation == connectGeneration else { return }
            self.remote?.onUpdate = nil
            self.remote = nil
            if case GoogleTVError.needsPairing(let detail) = error {
                status = .needsPairing(detail)
                record(detail, kind: .error)
                connectFailure = detail
                return
            }
            let failure = message(for: error)
            // Composed before the pill is told, so the card that explains the failure and the
            // pill that announces it can never disagree about whether there is an explanation.
            let text = await describeConnectFailure(error, endpoint: endpoint, notes: notes,
                                                    transport: .remote)
            // The probe above is an await, so a newer attempt may have started meanwhile.
            guard generation == connectGeneration else { return }
            connectFailure = text
            status = .failed(failure)
            record(text, kind: .error)
        }
    }

    /// Whether a connect attempt still owns the published state.
    private func owns(_ generation: UInt64) -> Bool {
        generation == connectGeneration
    }

    private func stageChanged(_ stage: ConnectStage, generation: UInt64) {
        guard generation == connectGeneration else { return }
        guard case .connecting = status else { return }
        switch stage {
        case .handshaking: status = .connecting(.handshaking)
        case .waitingForTV: status = .connecting(.waitingForTV)
        }
    }

    /// Everything the TV volunteers. The session hops to the main actor before calling this, so
    /// touching published state here is safe.
    private func apply(_ update: GoogleTVUpdate) {
        switch update {
        case .power(let on):
            state.wakefulness = on ? TVCommands.awake : TVCommands.asleep
            if on, case .failed = status { status = .connected }
        case .volume(let level):
            volume = level
        case .app(let package):
            currentApp = package
            state.foreground = package
        case .note(let text):
            record(text, kind: .error)
        case .closed(let reason):
            guard isConnected else { return }
            queuedKeys.removeAll()
            // A session that dies while in use gets the same treatment as a connect that never
            // opened: the pill says it failed and the card carries the reason in full.
            connectFailure = "Session lost: \(reason)"
            status = .failed(reason)
            record("Session lost: \(reason)", kind: .error)
        }
    }

    /// Builds the failure text, ending with what the phone can still see of the TV.
    ///
    /// That last step is a fresh probe, because "the session failed" and "nothing is reachable"
    /// read exactly the same on screen and want opposite responses: one is a setting on the TV,
    /// the other is the phone's network or a VPN. One probe is cheap next to another round of
    /// guessing.
    private func describeConnectFailure(_ error: Error, endpoint: TVEndpoint,
                                       notes: ConnectNotes,
                                       transport: ConnectDiagnosis.Transport) async -> String {
        var verdict: String?
        if ConnectDiagnosis.wantsProbe(for: error) {
            // A name reached over the internet crosses more hops than the TV next door, so the
            // same probe gets a wider deadline before it is called a timeout.
            let outcome = await TVDiscovery.probe(host: endpoint.host, port: endpoint.adbPort,
                                                  timeout: endpoint.isLocal ? 1.5 : 3)
            verdict = ConnectDiagnosis.verdict(host: endpoint.host, outcome: outcome,
                                               transport: transport,
                                               adbPort: endpoint.adbPort,
                                               remotePort: endpoint.remotePort,
                                               isLocal: endpoint.isLocal)
        }
        return ConnectDiagnosis.compose(error: message(for: error),
                                        notes: notes.all,
                                        verdict: verdict)
    }

    private func connectionDied(_ error: ADBError) {
        guard device != nil else { return }
        device = nil
        auxTask = nil
        auxStatus = .failed(message(for: error))
        record("Shell session lost: \(message(for: error))", kind: .error)
    }

    func disconnect() async {
        wantsConnection = false
        connectTask?.cancel()
        connectTask = nil
        // Anything still in flight is from before the disconnect and must not report back.
        connectGeneration &+= 1
        await teardown()
        status = .disconnected
        state = .empty
        screenshot = nil
        record("Disconnected", kind: .info)
    }

    private func teardown() async {
        remote?.onUpdate = nil
        remote?.close()
        remote = nil
        if let device { await device.close() }
        device = nil
        auxTask = nil
        auxStatus = .idle
        queuedKeys.removeAll()
        pairingStarted = false
    }

    // MARK: - The shell session

    /// Opens the adb session if it is not already open, and returns whatever in-flight attempt is
    /// already under way. Concurrent callers await one connection rather than racing three.
    ///
    /// This exists because the remote protocol cannot launch apps on this TV: measured against
    /// the BRAVIA, every app-link launch comes back as `remote_error`, so app launching is a
    /// shell command and the shell needs adb.
    private func ensureADB() async -> ADBDevice? {
        if let device { return device }
        if let auxTask {
            return (try? await auxTask.value)
        }

        let address = endpoint.host
        guard !address.isEmpty else { return nil }

        // The key is loaded here, on the main actor, so the connecting task captures a value
        // rather than this object.
        let identity: ADBKey
        do {
            if let stored = adbKey {
                identity = stored
            } else {
                identity = try ADBKey.loadOrCreate()
                adbKey = identity
            }
        } catch {
            auxStatus = .failed(message(for: error))
            record("The shell session needs a key: \(message(for: error))", kind: .error)
            return nil
        }

        auxStatus = .opening
        let notes = ConnectNotes()
        let task = Task<ADBDevice, Error> {
            try await ADBDevice.connect(
                host: address,
                port: endpoint.adbPort,
                key: identity,
                onStage: { _ in },
                onNote: { note in notes.append(note) },
                onClose: { [weak self] error in
                    Task { @MainActor in self?.connectionDied(error) }
                })
        }
        auxTask = task

        do {
            let opened = try await task.value
            device = opened
            auxStatus = .ready
            auxTask = nil
            record("Shell session open on \(address):\(endpoint.adbPort)", kind: .info)
            return opened
        } catch {
            auxTask = nil
            auxStatus = .failed(message(for: error))
            let text = await describeConnectFailure(error, endpoint: endpoint, notes: notes,
                                                    transport: .shell)
            record("The shell session could not open. \(text)", kind: .error)
            return nil
        }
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
            guard let remote, isConnected else {
                queuedKeys.removeAll()
                return
            }
            let key = queuedKeys.removeFirst()
            do {
                try await remote.press(key)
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
        guard let device = await ensureADB(), !text.isEmpty else { return }
        do {
            _ = try await device.shell(TVCommands.text(text))
            record("Typed \"\(text)\"", kind: .command)
        } catch {
            fail(error)
        }
    }

    // MARK: - Apps

    /// App launches go over adb, not the remote protocol: this TV answers every app link with
    /// `remote_error` (four forms tried against the 2015 BRAVIA), so the shell is the only route
    /// that actually starts anything.
    func launch(_ app: TVApp) async {
        guard let device = await ensureADB() else { return }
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
        guard let device = await ensureADB() else { return }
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
        guard let device = await ensureADB() else { return }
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
        await sendPanelPower(.wake, label: "Wake")
    }

    /// Wake a sleeping TV over the network, as its own step. Unlike `wake()` this needs
    /// no adb session — it broadcasts a Wake-on-LAN magic packet to the stored MAC
    /// address, so it works while the TV is in standby, provided the TV has Remote
    /// start enabled.
    ///
    /// A successful broadcast proves only that the packet left this phone, so the wake
    /// is not reported as done until the TV answers on the adb port; the polls run
    /// while the button spins, and the report says what was actually observed.
    func wakeTV() async {
        guard !isWaking else { return }
        guard let mac = WakeOnLan.parse(macAddress) else {
            wakeReport = "Enter the TV's MAC address first — it is on the TV's label or the router's device list."
            record("No usable wake-up address — enter the TV's MAC address to wake it over the network", kind: .error)
            return
        }

        let label = WakeOnLan.format(mac)
        let knownHost = endpoint.host
        isWaking = true
        defer { isWaking = false }

        // No packet is needed for a TV that is already up, and saying so is more useful
        // than claiming to have woken something that never slept.
        if await awaitAnswer(at: knownHost, within: 0) {
            report("\(knownHost) is already awake — no wake packet needed.", kind: .info)
            return
        }

        wakeReport = "Waking \(label) — this can take up to ten seconds."
        guard WakeOnLan.send(mac: mac, subnetPrefix: TVDiscovery.localSubnetPrefix()) else {
            report("Could not send the wake-up packet. Is the phone on the TV's network?", kind: .error)
            return
        }
        record("Sent a wake-up packet to \(label)", kind: .info)

        guard !knownHost.isEmpty else {
            // No address to poll, so the packet is the most this phone can observe.
            report("Wake packet sent. Give the TV a few seconds, then scan.", kind: .info)
            return
        }

        if await awaitAnswer(at: knownHost, within: 12) {
            report("\(knownHost) is answering — ready to scan.", kind: .info)
        } else {
            report("No answer from \(knownHost) after 12 s. Check that Remote start is on at the TV, "
                   + "and that \(label) is its MAC address.", kind: .error)
        }
    }

    private func report(_ text: String, kind: LogEntry.Kind) {
        wakeReport = text
        record(text, kind: kind)
    }

    func sleep() async {
        await sendPanelPower(.sleep, label: "Sleep")
    }

    /// Turns the panel off or on over the open session, following `PanelPower`: this BRAVIA
    /// ignores the protocol's dedicated WAKEUP and SLEEP key codes, so the toggling POWER key is
    /// what moves it — and the TV's own power report decides whether pressing it does what the
    /// button promises. When it would not, the reason goes to the console instead of the TV.
    private func sendPanelPower(_ move: PanelPower.Move, label: String) async {
        guard let remote, isConnected else { return }
        guard let key = PanelPower.key(for: move, wakefulness: state.wakefulness) else {
            record(PanelPower.nothingToDo(for: move, wakefulness: state.wakefulness), kind: .info)
            return
        }
        do {
            try await remote.press(key)
            record(label, kind: .command)
        } catch {
            fail(error)
        }
    }

    /// The documented repair for Plex losing HTTPS after a power cut resets the clock.
    func resyncClock() async {
        guard let device = await ensureADB() else { return }
        do {
            _ = try await device.shell(TVCommands.resyncClock)
            record("Re-synced the TV clock", kind: .command)
        } catch {
            fail(error)
        }
    }

    // MARK: - State

    /// Reads what the TV is doing.
    ///
    /// The remote session already knows the two things worth showing — the foreground package and
    /// whether the TV is awake — so the readout fills without a shell. The wider `dumpsys` view
    /// (playback state) exists only in adb's answer, so the shell is opened *after* the readout is
    /// already usable, and a refused shell leaves the remote's answer standing instead of blanking
    /// the card.
    func refreshState() async {
        var fresh = TVCommands.State.empty
        if let remote, isConnected {
            fresh.foreground = remote.currentApp
            // Nil until the TV has said something about its power, so an unanswered question
            // stays unanswered rather than being reported as asleep.
            if let on = remote.isPoweredOn {
                fresh.wakefulness = on ? TVCommands.awake : TVCommands.asleep
            }
        }
        state = fresh

        guard let device = await ensureADB() else { return }
        do {
            let shell = TVCommands.parseState(try await device.shell(TVCommands.stateDump))
            fresh.foreground = shell.foreground ?? fresh.foreground
            fresh.wakefulness = shell.wakefulness ?? fresh.wakefulness
            fresh.playback = shell.playback ?? fresh.playback
            state = fresh
        } catch {
            fail(error)
        }
    }

    /// Whether a connect should go and ask the TV for its MAC.
    ///
    /// Only a field that cannot wake anything needs the answer: a TV with a usable address on
    /// file has nothing to teach, and asking anyway means an adb session, which means the TV's
    /// "Allow USB debugging?" dialog. The attempt is remembered per address, so an unanswered
    /// dialog costs one prompt rather than one per reconnect — switching away from the app and
    /// back must not raise it again.
    nonisolated static func needsMACLearning(macOnFile: String, address: String,
                                             attemptedFor: String) -> Bool {
        guard WakeOnLan.parse(macOnFile) == nil else { return false }
        return attemptedFor != address
    }

    /// Asks the TV for its MAC address on purpose — the explicit path behind the sheet's
    /// button, the one way to open a shell session when a usable address is already on file.
    func askTVForMAC() async {
        await learnMAC()
    }

    /// Remember how to wake this TV. Reads the MAC of the wired (then wireless)
    /// interface from the TV itself once connected, so the field only needs typing when
    /// the TV was never connected to. Best-effort: a failure leaves the stored address be,
    /// and the attempt is recorded either way so the TV is not asked again on every connect.
    private func learnMAC() async {
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { rememberMACAttempt(address) }
        guard let device = await ensureADB() else { return }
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
                rememberMACAttempt(address)
                return
            }
        }
    }

    /// Records that this address has been asked. Persisted so a relaunch — which is what
    /// switching apps turns into on this phone — does not re-open the question.
    private func rememberMACAttempt(_ address: String) {
        guard !address.isEmpty, macLearnAttemptedFor != address else { return }
        macLearnAttemptedFor = address
        UserDefaults.standard.set(address, forKey: Self.macHostKey)
    }

    /// Forgets the attempt, so a cleared MAC field is asked for again on the next connect.
    private func forgetMACAttempt() {
        guard !macLearnAttemptedFor.isEmpty else { return }
        macLearnAttemptedFor = ""
        UserDefaults.standard.removeObject(forKey: Self.macHostKey)
    }

    func refreshScreenshot() async {
        guard !isCapturing else { return }
        isCapturing = true
        defer { isCapturing = false }
        let started = Date()
        do {
            guard let device = await ensureADB() else { return }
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
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        record("$ \(trimmed)", kind: .command)
        guard let device = await ensureADB() else { return nil }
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
            for await event in TVDiscovery.discover(port: endpoint.adbPort) {
                switch event {
                case .note(let text):
                    scanProgress = text
                    record(text, kind: .info)
                case .found(let result):
                    guard !discovered.contains(where: { $0.host == result.host }) else { continue }
                    discovered.append(result)
                    discovered.sort { Self.lastOctet($0.host) < Self.lastOctet($1.host) }
                    let found = "Found \(result.displayName) at \(result.host)"
                    scanProgress = found
                    record(found, kind: .info)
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

    /// Wake first, then look — but only when the TV is actually asleep. A sleeping
    /// BRAVIA answers nothing (not Bonjour, not port 5555), so scanning it cold always
    /// reads as “not found”; an awake one answers at once, and making it wait ten
    /// seconds for a wake it never needed would be worse than not waking at all. One
    /// probe decides which case this is.
    private func wakeBeforeScan() async {
        let knownHost = endpoint.host
        if await awaitAnswer(at: knownHost, within: 0) { return }
        guard let mac = WakeOnLan.parse(macAddress) else {
            // Nothing to wake with; discovery alone has to find it.
            if !knownHost.isEmpty {
                record("Waking is not set up, so this scan cannot rouse a TV in standby. "
                       + "Enter its MAC address to fix that.", kind: .info)
            }
            return
        }
        scanProgress = "Waking the TV…"
        record("Waking the TV (\(WakeOnLan.format(mac)))", kind: .info)
        _ = WakeOnLan.send(mac: mac, subnetPrefix: TVDiscovery.localSubnetPrefix())

        guard !knownHost.isEmpty else {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            return
        }
        if await awaitAnswer(at: knownHost, within: 10) {
            record("\(knownHost) is answering", kind: .info)
        } else {
            record("The TV has not answered yet — scanning anyway", kind: .info)
        }
    }

    /// Poll one address until adbd answers, or false when `seconds` runs out. A budget of
    /// zero means a single immediate probe, which is how the scan asks “is it awake
    /// already?” without paying for a wake it does not need. Shared by the manual wake and
    /// the wake-before-scan path so both agree on what “awake” means: the adb port
    /// answering, not the packet being sent.
    private func awaitAnswer(at knownHost: String, within seconds: Double) async -> Bool {
        guard !knownHost.isEmpty else { return false }
        let deadline = Date().addingTimeInterval(seconds)
        let timeout: TimeInterval = endpoint.isLocal ? 0.8 : 2
        while true {
            if Task.isCancelled { return false }
            if case .found = await TVDiscovery.probe(host: knownHost, port: endpoint.adbPort,
                                                     timeout: timeout) { return true }
            // A cancelled scan and an expired budget both end here; the caller decides
            // whether the miss means “wake it and try again” or “give up”.
            guard Date() < deadline else { return false }
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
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
        // The typed address may carry its own remote port; the port overrides on file still
        // decide where adb is, which is the only door this probe knocks on.
        let target = TVEndpoint.parse(value, keeping: endpoint) ?? endpoint
        let timeout: TimeInterval = target.isLocal ? 3 : 6
        isProbing = true
        probeReport = "Probing \(target.host):\(target.adbPort)…"
        let outcome = await TVDiscovery.probe(host: target.host, port: target.adbPort,
                                              timeout: timeout)
        switch outcome {
        case .found(let result):
            probeReport = result.requiresApproval
                ? "\(result.host) is an adb device. Connecting will ask for approval on the TV."
                : "\(result.displayName) at \(result.host) already trusts this iPhone — tap the arrow."
        case .failed(.refused):
            probeReport = "\(target.host) is reachable but \(target.adbPort) is closed. Turn on Developer options ▸ Network debugging, or wake the TV."
        case .failed(.unroutable):
            probeReport = target.isLocal
                ? "No route to \(target.host). This iPhone is on another network or subnet."
                : "No route to \(target.host). Check this iPhone's internet connection, or that the address is still right."
        case .failed(.denied):
            probeReport = TVDiscoveryBlock.localNetworkDenied.message
        case .failed(.notADB):
            probeReport = "\(target.host) answered, but it does not speak adb."
        case .failed(.timedOut):
            probeReport = target.isLocal
                ? "\(target.host) did not answer in \(Int(timeout)) s. The TV may be in standby with remote start off."
                : "\(target.host) did not answer in \(Int(timeout)) s. The TV may be off, or the port forward to it may be down."
        case .failed(.silent):
            probeReport = "\(target.host) accepted the connection and then said nothing. adbd is listening but not serving: turn Network debugging off and on again."
        }
        isProbing = false
    }

    // MARK: - Pairing

    /// Asks the TV to show a code. The session stays open afterwards — the TV holds it until the
    /// secret arrives, so the code has to be typed on a live connection.
    func startPairing() async {
        guard !isPairing else { return }
        guard !endpoint.host.isEmpty else {
            failFor("Enter the TV's address, or scan for it")
            return
        }

        isPairing = true
        pairingStarted = false
        defer { isPairing = false }

        do {
            let identity: ClientIdentity
            if let existing = clientIdentity {
                identity = existing
            } else {
                let loaded = try ClientIdentity.loadOrCreate()
                clientIdentity = loaded.identity
                identity = loaded.identity
                if loaded.wasReplaced {
                    // Expected here, not worth a warning: pairing is exactly the step that gives
                    // the TV the new certificate.
                    record("This iPhone has a new pairing identity — pairing will authorise it.",
                           kind: .info)
                }
            }
            // A remote built for a different address or port set would pair with the wrong
            // doors, so it is replaced rather than reused.
            let remote: GoogleTVRemote
            if let existing = self.remote, existing.endpoint == endpoint {
                remote = existing
            } else {
                self.remote?.endPairing()
                remote = GoogleTVRemote(endpoint: endpoint, identity: identity,
                                        clientName: "TV Remote")
                self.remote = remote
            }
            try await remote.startPairing()
            pairingStarted = true
            status = .needsPairing("Enter the code the TV is showing.")
            record("The TV is showing a pairing code — type it in", kind: .info)
        } catch {
            // Recorded *and* shown: a pairing attempt that never reached the TV is the same
            // failure as a connect that never did, and the sheet has one place to say so.
            let text = message(for: error)
            record("Pairing could not start: \(text)", kind: .error)
            connectFailure = ConnectDiagnosis.compose(error: text, notes: [], verdict: nil)
        }
    }

    /// Sends the code, and on success reconnects so the remote session is the paired one.
    func submitPairingCode(_ text: String) async {
        guard let remote else { return }
        // The TV shows six hex characters. Anything else is a typo worth naming before the code
        // is turned into a digest, because a failed attempt makes the TV slow the next one down.
        guard let code = PairingCode(text) else {
            record("A pairing code is six characters, like ABC123. The TV is showing one.",
                   kind: .error)
            return
        }
        isSubmittingCode = true
        defer { isSubmittingCode = false }
        do {
            try await remote.finishPairing(code: code)
            pairingStarted = false
            record("Paired with the TV", kind: .info)
            remote.endPairing()
            self.remote = nil
            connect(to: host)
        } catch {
            // The TV delays pairing after repeated wrong codes, so a mismatch is worth naming as
            // a typo rather than as a failure of the TV.
            record(message(for: error), kind: .error)
            connectFailure = message(for: error)
        }
    }

    func cancelPairing() {
        remote?.endPairing()
        isPairing = false
        pairingStarted = false
        if case .needsPairing = status {
            failFor("Pairing was cancelled — the TV will not accept keys from this iPhone "
                    + "until it is paired.")
        }
    }

    // MARK: - Helpers

    /// What the failure card's Copy button puts on the pasteboard.
    ///
    /// The sentence alone says what broke but not what the session was doing when it did, and
    /// "keeps losing connection" has already cost several round trips. The recent activity travels
    /// with it, oldest first, so the paste carries the answer to whatever the sentence asks.
    var failureReport: String {
        let failure = connectFailure ?? status.headline
        let trail = activity.prefix(Self.reportTrail).reversed().map { entry in
            Self.reportClock.string(from: entry.time) + "  " + entry.text
        }
        var parts = [failure]
        if !trail.isEmpty { parts.append(trail.joined(separator: "\n")) }
        parts.append(AppBuild.report)
        return parts.joined(separator: "\n\n")
    }

    /// How many activity lines ride along with a copied failure: enough to show the handshake and
    /// the command that followed it, short enough to paste.
    private static let reportTrail = 12

    private static let reportClock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private func fail(_ error: Error) {
        record(message(for: error), kind: .error)
    }

    /// Fails with nothing to probe and nothing to tear down: the sentence goes into the card and
    /// the pill shows only its short label.
    private func failFor(_ text: String) {
        connectFailure = text
        status = .failed(text)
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
}

extension TVRemoteController.Status {
    var stage: TVRemoteController.Stage? {
        if case .connecting(let stage) = self { return stage }
        return nil
    }

    var wantsPairing: Bool {
        if case .needsPairing = self { return true }
        return false
    }

    /// The sentence the status pill is showing, so a copied report starts with something readable
    /// even when the failure card is empty (a dropped session records its reason, not a failure).
    var headline: String {
        switch self {
        case .disconnected:
            return "Not connected"
        case .connecting:
            return "Connecting"
        case .needsPairing(let text), .failed(let text):
            return text
        case .connected:
            return "Connected"
        }
    }
}
