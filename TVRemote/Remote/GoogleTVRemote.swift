//
//  GoogleTVRemote.swift
//  TVRemote
//
//  The remote session: pair, connect, press, volume, power, launch.
//
//  One connection carries everything. The TV opens it by sending `remote_configure`, expects a
//  matching answer, then sends `remote_start` — that is the moment the remote can accept input,
//  and the point this class reports as ready. After that the connection is quiet except for a
//  ping every five seconds and a report whenever volume, power or the foreground app changes, so
//  a read loop runs for as long as the session lives and answers pings inline. Nothing else may
//  read from the socket: pings and events are interleaved with no correlation between request
//  and reply, so a second reader would swallow answers meant for the first.
//
//  Pairing is two calls and not one, because the TV splits it there on purpose: it prints the
//  code after `configuration_ack` and then waits for the secret. A single call taking the code
//  as an argument would have to show the code to the user *before* it had it, which is exactly
//  the ordering that makes a pairing sheet awkward to write.
//
//  Two things are deliberately not here: text input and screenshots. Both exist in this protocol
//  (IME and none respectively), but text goes over adb in this app because the TV's IME bridge
//  stays claimed while a client holds the feature, and a remote that silently reconfigures the
//  TV's keyboard is a worse neighbour than one that asks adb for it.
//

import Foundation

// MARK: - Errors

enum GoogleTVError: LocalizedError, Equatable {
    case unreachable(String)
    case needsPairing(String)
    case unusableIdentity(String)
    case timeout(String)
    case closed(String)
    case refused(String)
    case unmappedKey(String)
    /// This iPhone is what stopped the connection — iOS's Local Network permission, or no Wi-Fi
    /// at all. Nothing was asked of the TV, so the sentence must not blame it for silence.
    case blocked(String)

    var errorDescription: String? {
        switch self {
        case .unreachable(let detail):
            return "No answer from the TV: \(detail)"
        case .needsPairing(let detail):
            return detail
        case .unusableIdentity(let detail):
            return "This iPhone cannot present its pairing identity: \(detail)"
        case .timeout(let detail):
            return detail
        case .closed(let detail):
            return detail
        case .refused(let detail):
            return "The TV refused the connection: \(detail)"
        case .unmappedKey(let title):
            return "The TV remote protocol has no code for \(title)"
        case .blocked(let detail):
            return detail
        }
    }

    /// Whether the fix is to pair, rather than to check the network.
    var wantsPairing: Bool {
        if case .needsPairing = self { return true }
        return false
    }
}

// MARK: - Updates

/// What the session reports while it is open. Every case originates in a message from the TV,
/// so nothing here can disagree with what is actually on the screen.
enum GoogleTVUpdate: Equatable {
    case power(Bool)
    case volume(TVVolume)
    case app(String)
    case closed(String)
    /// The TV refused one message but the session is still open. It goes to the log and
    /// nowhere else: nothing about the remote's state changed.
    case note(String)
}

/// The volume moves the app can ask for.
///
/// These are key presses, not the protocol's `remote_set_volume_level` / `remote_adjust_volume_level`
/// messages: this TV ignores both. Writing an absolute level is accepted without complaint and
/// changes nothing (measured on the BRAVIA: level stayed at 5 after asking for 9 and for 8, with
/// and without `volume_max`), and `RemoteAdjustVolumeLevel` has no fields at all in the service's
/// own descriptor, so there is nothing to send. `VOLUME_UP`/`VOLUME_DOWN`/`VOLUME_MUTE` do work —
/// 5→6, 6→5, and mute both ways — and are what the TV's own remote sends.
enum VolumeAdjustment {
    case raise
    case lower
    case mute

    var keyCode: Int32 {
        switch self {
        case .raise: return AndroidKeyCode.number(for: "VOLUME_UP") ?? 24
        case .lower: return AndroidKeyCode.number(for: "VOLUME_DOWN") ?? 25
        case .mute: return AndroidKeyCode.number(for: "VOLUME_MUTE") ?? 164
        }
    }
}

// MARK: - Session

/// The two waits `connect` can be sitting in when it is slow, so a screen can say which one.
/// The TLS handshake proves the TV answered; the second wait is the TV saying it will take keys.
enum ConnectStage: Sendable, Equatable {
    case handshaking
    case waitingForTV
}

final class GoogleTVRemote: @unchecked Sendable {
    /// Where the TV is and which doors lead to it. A bare address carries the protocol's own
    /// ports (6466 remote, 6467 pairing); a host reached through a tunnel or port forward can
    /// name different ones, and every socket this class opens reads them from here rather than
    /// from a constant, so the same session works on the home network and over the internet.
    let endpoint: TVEndpoint
    let identity: ClientIdentity
    /// The name the TV shows in its pairing dialog.
    let clientName: String

    var host: String { endpoint.host }

    private let lock = NSLock()
    private var link: GoogleTVLink?
    private var pairingLink: GoogleTVLink?
    private var pump: Task<Void, Never>?

    private var features = RemoteFeature.requested
    private var device: TVRemoteDevice?
    private var volume: TVVolume?
    private var app: String?
    private var powered: Bool?

    init(endpoint: TVEndpoint, identity: ClientIdentity, clientName: String = "TV Remote") {
        self.endpoint = endpoint
        self.identity = identity
        self.clientName = clientName
    }

    // MARK: - Reported state

    /// Called for everything the TV volunteers. Hop to the main actor here, not in the caller:
    /// this arrives on the socket's queue.
    var onUpdate: (@Sendable (GoogleTVUpdate) -> Void)?

    var deviceInfo: TVRemoteDevice? {
        lock.lock()
        defer { lock.unlock() }
        return device
    }

    var currentVolume: TVVolume? {
        lock.lock()
        defer { lock.unlock() }
        return volume
    }

    var currentApp: String? {
        lock.lock()
        defer { lock.unlock() }
        return app
    }

    /// Whether the TV says it is on. Nil until it has said anything.
    var isPoweredOn: Bool? {
        lock.lock()
        defer { lock.unlock() }
        return powered
    }

    var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return link?.isOpen ?? false
    }

    // MARK: - Connecting

    /// Opens the session and waits until the TV will accept keys.
    ///
    /// The wait ends on `remote_start`, not on the connection: a TLS handshake proves the TV
    /// answered, and nothing more. Keys sent before that point are accepted by the socket and
    /// ignored by the TV.
    @discardableResult
    func connect(timeout: TimeInterval = 10,
                 onStage: (@Sendable (ConnectStage) -> Void)? = nil) async throws -> TVRemoteDevice {
        close()
        guard let tls = identity.tlsIdentity else {
            throw GoogleTVError.unusableIdentity("the stored key and certificate could not be presented together")
        }

        let ready = Promise<TVRemoteDevice>()
        let link = GoogleTVLink(host: endpoint.host, port: endpoint.remotePort, identity: tls)
        link.onClose = { [weak self, weak link] error in
            guard let self, let link else { return }
            let outcome = error.map { Self.failure(for: $0) }
                ?? GoogleTVError.closed("the TV closed the session")
            ready.settle(.failure(outcome))
            self.sessionEnded(outcome.localizedDescription, from: link)        }

        lock.lock()
        self.link = link
        lock.unlock()

        do {
            try await link.open(timeout: timeout)
        } catch {
            // Read before `close()`, which is what forgets the link.
            let withheld = link.permissionRefused
            let cancelled = link.closedByApp
            link.close()
            forget(link)
            // The app itself ended this attempt (a newer connect replaced it). Nothing was asked
            // of the TV, so there is no verdict to reach and no pair-port probe worth spending
            // four seconds on — the caller only needs to know the attempt is over.
            if cancelled { throw GoogleTVError.closed("the app closed the attempt") }
            throw await classify(error, localNetworkWithheld: withheld)
        }

        onStage?(.waitingForTV)
        startPump(link, ready: ready)
        return try await ready.await(timeout: timeout,
                                     or: GoogleTVError.timeout("The TV opened the session but never reported that it was ready."))
    }

    /// Whether the TV was unreachable, or simply does not recognise this iPhone.
    ///
    /// An unpaired client is turned away inside the TLS handshake, and what arrives at the socket
    /// afterwards reads exactly like a dead host. Two things tell them apart, and the verdict is
    /// the same either way: a TLS alert, which is the TV itself refusing, and — when the failure
    /// was quiet — a second handshake on the pair port, which the TV has to allow an unpaired
    /// client or nobody could ever pair. The alert is asked first, because it costs nothing and
    /// the TV said it itself.
    private func classify(_ error: Error, localNetworkWithheld: Bool = false) async -> GoogleTVError {
        // iOS parked the socket for a permission answer, so nothing was ever sent and the pair
        // port probe would park in exactly the same way. Say what the switch is instead.
        if localNetworkWithheld { return Self.localNetworkBlocked }
        guard !Self.isTLSRefusal(error), let tls = identity.tlsIdentity else {
            return Self.verdict(after: error, pairPortAnswers: false)
        }
        let probe = GoogleTVLink(host: endpoint.host, port: endpoint.pairPort, identity: tls)
        let answers: Bool
        do {
            try await probe.open(timeout: 4)
            answers = true
        } catch {
            answers = false
        }
        probe.close()
        return Self.verdict(after: error, pairPortAnswers: answers)
    }

    /// The verdict when iOS is the one holding the connection: the switch in Settings, not the TV.
    static let localNetworkBlocked = GoogleTVError.blocked(
        "iOS has not let TV Remote onto the local network, so the connection never left this "
            + "iPhone. Turn TV Remote on in Settings \u{25B8} Privacy & Security \u{25B8} Local "
            + "Network, then connect again.")

    /// Whether the failure was the TV refusing the handshake rather than nothing answering.
    static func isTLSRefusal(_ error: Error) -> Bool {
        guard let link = error as? LinkError, case .tls = link else { return false }
        return true
    }

    /// The verdict for a failed connect, from what the link reported and whether the pair port
    /// answered. Pure, and separate from the probe that answers the second question, so the
    /// choice of sentence can be pinned without a TV on the network.
    static func verdict(after error: Error, pairPortAnswers: Bool) -> GoogleTVError {
        if isTLSRefusal(error) {
            // The TV answered and then said no. Nothing about the network is in doubt.
            return .needsPairing("The TV answered, then refused the secure session — which is what it does when it does not recognise this iPhone. Start pairing and enter the code the TV shows.")
        }
        if pairPortAnswers {
            return .needsPairing("The TV is up but does not recognise this iPhone, so it needs to be paired: start pairing and enter the code the TV shows.")
        }
        return failure(for: error)
    }

    // MARK: - Reading

    private func startPump(_ link: GoogleTVLink, ready: Promise<TVRemoteDevice>) {
        let task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    // No deadline on a session read: the TV stops pinging when it is powering
                    // down or its panel is off, and that silence says nothing about whether the
                    // socket is still there. Losing the session is the socket's call (keepalive
                    // or an error), not a stopwatch's.
                    let body = try await link.receive(timeout: nil)
                    try await self.handle(try RemoteMessage.parse(body), on: link, ready: ready)
                } catch {
                    let outcome = Self.failure(for: error)
                    ready.settle(.failure(outcome))
                    self.sessionEnded(outcome.localizedDescription, from: link)
                    return
                }
            }
        }
        lock.lock()
        pump = task
        lock.unlock()
    }

    /// One message from the TV: answered where it needs an answer, reported where the app cares.
    private func handle(_ event: RemoteEvent,
                        on link: GoogleTVLink,
                        ready: Promise<TVRemoteDevice>) async throws {
        switch event {
        case .configure(let supported, let device):
            // The TV decides what this app may do; asking for more than it offers gets the
            // whole handshake refused, so the answer is the intersection.
            let granted = RemoteFeature(rawValue: supported.rawValue & RemoteFeature.requested.rawValue)
            lock.lock()
            features = granted
            self.device = device
            lock.unlock()
            try await link.send(RemoteMessage.configure(granted))

        case .setActive:
            try await link.send(RemoteMessage.setActive(features))

        case .pingRequest(let value):
            try await link.send(RemoteMessage.pingResponse(val1: value))

        case .volume(let level):
            lock.lock()
            volume = level
            lock.unlock()
            onUpdate?(.volume(level))

        case .currentApp(let package, _, _):
            lock.lock()
            app = package
            lock.unlock()
            onUpdate?(.app(package))

        case .start(let started):
            lock.lock()
            powered = started
            let device = self.device
            lock.unlock()
            onUpdate?(.power(started))
            if let device {
                ready.settle(.success(device))
            } else {
                ready.settle(.failure(GoogleTVError.closed("the TV started the session without introducing itself")))
            }

        case .refused(let reason):
            // A refusal names one message the TV would not take; it is not the TV hanging up.
            // The reference client logs it and keeps reading, and the connection is still the
            // TV's to close — so ending the pump here turned one rejected message into
            // "Connection failed" over a session the TV was still holding open.
            onUpdate?(.note(reason))

        case .unhandled:
            break
        }
    }

    /// Tears down once, whoever noticed first, and only if it is still the session in use.
    ///
    /// The link reports its own death and the read loop sees the same error a moment later;
    /// without this check the app would show two failures for one disconnect.
    private func sessionEnded(_ reason: String, from link: GoogleTVLink) {
        lock.lock()
        guard self.link === link else { lock.unlock(); return }
        self.link = nil
        let task = pump
        pump = nil
        lock.unlock()

        task?.cancel()
        link.close()
        onUpdate?(.closed(reason))
    }

    private func forget(_ link: GoogleTVLink) {
        lock.lock()
        if self.link === link { self.link = nil }
        lock.unlock()
    }

    // MARK: - Keys

    func press(_ key: TVKey) async throws {
        guard let code = key.remoteKeyCode else {
            throw GoogleTVError.unmappedKey(key.title)
        }
        try await press(code: code)
    }

    func press(code: Int32, direction: RemoteDirection = .short) async throws {
        try await send(RemoteMessage.key(code, direction: direction))
    }

    /// One step of volume, as a key press. The TV ignores the protocol's absolute set, so a step
    /// is the only thing that actually moves the level — see `VolumeAdjustment`.
    func adjustVolume(_ adjustment: VolumeAdjustment) async throws {
        try await press(code: adjustment.keyCode)
    }

    // MARK: - Apps and power

    /// Launches by application id, which the remote service reaches through the store's own
    /// launch URL — the only form it accepts for a package it does not have a deep link for.
    func launch(appID: String) async throws {
        try await send(RemoteMessage.launch(appID: appID))
    }

    /// Launches an app's own deep link, e.g. `https://watch.plex.tv/...`.
    func launch(link: String, package: String? = nil) async throws {
        try await send(RemoteMessage.appLink(link, package: package))
    }

    /// The power key toggles, which is all the protocol offers — there is no "on" field.
    func togglePower() async throws {
        try await press(code: AndroidKeyCode.number(for: "POWER") ?? 26)
    }

    // MARK: - Sending

    private func send(_ body: Data) async throws {
        guard let link = currentLink else {
            throw GoogleTVError.closed("The session is not open.")
        }
        do {
            try await link.send(body)
        } catch {
            let outcome = Self.failure(for: error)
            sessionEnded(outcome.localizedDescription, from: link)
            throw outcome
        }
    }

    private var currentLink: GoogleTVLink? {
        lock.lock()
        defer { lock.unlock() }
        return link
    }

    // MARK: - Pairing

    /// Starts pairing and returns once the TV is showing a code.
    ///
    /// The session stays open afterwards: the TV holds it until the secret arrives, and closes
    /// it if that takes longer than it is prepared to wait, so the code has to be entered on a
    /// live connection rather than a new one.
    func startPairing(timeout: TimeInterval? = nil) async throws {
        let timeout = timeout ?? stepTimeout
        endPairing()
        guard let tls = identity.tlsIdentity else {
            throw GoogleTVError.unusableIdentity("the stored key and certificate could not be presented together")
        }

        let link = GoogleTVLink(host: endpoint.host, port: endpoint.pairPort, identity: tls)
        lock.lock()
        pairingLink = link
        lock.unlock()

        do {
            try await link.open(timeout: timeout)
            try await link.send(PairingMessage.request(serviceName: "atvremote",
                                                      clientName: clientName))
            guard case .requestAck = try await exchange(link, timeout: timeout) else {
                throw PairingError.unexpected("expected the TV to acknowledge the pairing request")
            }
            try await link.send(PairingMessage.options())
            guard case .options = try await exchange(link, timeout: timeout) else {
                throw PairingError.unexpected("expected the TV's encodings")
            }
            try await link.send(PairingMessage.configuration())
            guard case .configurationAck = try await exchange(link, timeout: timeout) else {
                throw PairingError.unexpected("expected the TV to accept the configuration")
            }
        } catch {
            endPairing()
            throw error
        }
    }

    /// Proves the code and, on success, leaves the iPhone recognised by the TV.
    ///
    /// The digest is checked here before it is sent: the TV's proof is the same check in reverse,
    /// and a code that fails it is a typo the TV would otherwise log as a failed attempt.
    func finishPairing(code: PairingCode, timeout: TimeInterval? = nil) async throws {
        let timeout = timeout ?? stepTimeout
        guard let link = currentPairingLink else {
            throw GoogleTVError.closed("Pairing is not in progress, so there is no code to prove.")
        }
        guard let certificate = link.peerCertificateDER else {
            // The session is up and carrying pairing messages at this point, so silence here is a
            // capture failure, not a connection one — say which, and say what the handshake did
            // offer, or the next reader goes hunting the network.
            throw GoogleTVError.closed("The session with the TV is open, but its certificate could not be read from the handshake (\(link.peerCertificateAccount)), so its key cannot be checked against the code.")
        }

        let digest: Data
        do {
            let server = try X509Certificate.rsaNumbers(fromCertificateDER: certificate)
            digest = try PairingSecret.verifiedDigest(code: code,
                                                      client: identity.numbers,
                                                      server: server)
        } catch {
            endPairing()
            throw error
        }

        do {
            try await link.send(PairingMessage.secret(digest))
            guard case .secretAck = try await exchange(link, timeout: timeout) else {
                throw PairingError.unexpected("the TV did not confirm the code")
            }
        } catch {
            endPairing()
            throw error
        }
        endPairing()
    }

    /// Abandons pairing, closing the connection the TV is waiting on. Safe to call always.
    func endPairing() {
        lock.lock()
        let link = pairingLink
        pairingLink = nil
        lock.unlock()
        link?.close()
    }

    var isPairing: Bool { currentPairingLink != nil }

    private var currentPairingLink: GoogleTVLink? {
        lock.lock()
        defer { lock.unlock() }
        return pairingLink
    }

    private func exchange(_ link: GoogleTVLink, timeout: TimeInterval) async throws -> PairingEvent {
        // A pairing step is answered by the TV itself, never by a person, so silence here is a
        // broken session rather than a slow user.
        try PairingMessage.parse(try await link.receive(timeout: timeout))
    }

    /// How long one pairing step may take before it counts as silence.
    ///
    /// Pairing is three round trips — request, encodings, configuration — before the TV paints
    /// the code, and each one also waits on the TV drawing its own prompt. Ten seconds is
    /// generous across a home network and thin over a forwarded port, where the same step pays
    /// the internet's round trip as well; a code that never appeared because a step timed out
    /// reads exactly like a TV that ignored the request.
    private var stepTimeout: TimeInterval { endpoint.isLocal ? 10 : 20 }

    // MARK: - Closing

    /// Closes the session. Deliberate, so nothing is reported as a failure.
    func close() {
        lock.lock()
        let link = self.link
        let task = pump
        self.link = nil
        pump = nil
        device = nil
        volume = nil
        app = nil
        powered = nil
        features = RemoteFeature.requested
        lock.unlock()

        task?.cancel()
        link?.close()
        endPairing()
    }

    /// The app-facing error for whatever the link reported.
    ///
    /// The link knows which bytes moved and says so in a bare clause; this is where that becomes
    /// a sentence, once. Anything already carrying its own wording passes through untouched, so
    /// no message can be prefixed twice.
    static func failure(for error: Error) -> GoogleTVError {
        if let error = error as? GoogleTVError { return error }
        guard let link = error as? LinkError else {
            return .closed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
        switch link {
        case .timeout(let detail):
            return .unreachable(detail)
        case .refused(let detail):
            return .refused(detail)
        case .tls, .closed, .unusable:
            return .closed(link.errorDescription ?? "the connection to the TV failed")
        }
    }
}

// MARK: - Promise

/// A one-shot answer, from whoever sees it first to whoever is waiting.
///
/// `connect` waits for `remote_start` while the read loop is already running, so both sides can
/// reach the same moment — the TV answers, or the socket dies, or the deadline passes. Whichever
/// happens first wins; the rest are dropped instead of resuming the same continuation twice.
private final class Promise<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var settled: Result<Value, Error>?
    private var continuation: CheckedContinuation<Value, Error>?

    func settle(_ result: Result<Value, Error>) {
        lock.lock()
        guard settled == nil else { lock.unlock(); return }
        settled = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    func await(timeout: TimeInterval, or error: Error) async throws -> Value {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, Error>) in
            lock.lock()
            if let settled {
                lock.unlock()
                continuation.resume(with: settled)
                return
            }
            self.continuation = continuation
            lock.unlock()
            _ = after(timeout) { [weak self] in
                self?.settle(.failure(error))
            }
        }
    }
}
