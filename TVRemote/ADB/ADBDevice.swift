//
//  ADBDevice.swift
//  TVRemote
//
//  A single adb-over-TCP session with the TV. This is the piece that does not exist on
//  iOS, so it is implemented from the wire up:
//
//      NWConnection ──► frame decoder ──► session state
//      AUTH (RSA)   ──► shell:<cmd>   ──► sync: (file pull)
//
//  Note the one behavioural difference from `adb` on a PC: there is no shared adb server
//  here, so a command can never leak to another device on the LAN — the connection *is*
//  the selector.
//

import Foundation
import Network

/// Reported while the session is being established, so the UI can say what it is waiting for.
enum ADBConnectionStage: Sendable, Equatable {
    case openingSocket
    case handshaking
    case awaitingApprovalOnTV
    case connected
}

actor ADBDevice {
    let host: String
    private let connection: NWConnection
    private let key: ADBKey
    /// Called once if the session dies on its own (TV sleeps, Wi-Fi drops, adbd restarts),
    /// so the UI can stop pretending it is still connected.
    private let onClose: (@Sendable (ADBError) -> Void)?
    /// Facts about the socket worth showing a human when connecting fails. The status pill has
    /// room for one truncated line, and "the TV did not answer" is indistinguishable from "these
    /// packets never reached the TV" without knowing which interface they left on.
    private let onNote: (@Sendable (String) -> Void)?

    private var buffer = Data()
    private var nextLocalID: UInt32 = 1
    private var requests: [UInt32: ServiceRequest] = [:]
    private var readTask: Task<Void, Never>?
    private var isClosed = false

    /// `device::ro.product.model=…;ro.product.name=…;` — as sent by adbd in CNXN.
    private(set) var banner = ""

    private init(connection: NWConnection, key: ADBKey, host: String,
                 onNote: (@Sendable (String) -> Void)?,
                 onClose: (@Sendable (ADBError) -> Void)?) {
        self.connection = connection
        self.key = key
        self.host = host
        self.onNote = onNote
        self.onClose = onClose
    }

    // MARK: - Establishing a session

    static func connect(
        host: String,
        port: UInt16 = 5555,
        key: ADBKey,
        onStage: @escaping @Sendable (ADBConnectionStage) -> Void = { _ in },
        onNote: (@Sendable (String) -> Void)? = nil,
        onClose: (@Sendable (ADBError) -> Void)? = nil
    ) async throws -> ADBDevice {
        onStage(.openingSocket)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true          // key presses are tiny frames; Nagle would add ~40 ms each
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        let parameters = NWParameters(tls: nil, tcp: tcp)
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            throw ADBError.connectFailed("invalid port \(port)")
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: parameters)

        let killer = after(8) { connection.cancel() }
        do {
            try await waitForReady(connection)
        } catch {
            killer.cancel()
            // This is the failure where the route matters most: a VPN blackhole parks the socket
            // in `.waiting` until the killer fires, and then the only evidence left is where the
            // packets were aimed.
            onNote?("Socket to \(host):\(port) went \(SocketRoute.describe(interfaces: route(of: connection)))")
            throw error
        }
        killer.cancel()

        // Recorded before the handshake so that, if it fails, the route is already on the record
        // and reads as context rather than as another complaint.
        onNote?("Socket opened to \(host):\(port) \(SocketRoute.describe(interfaces: route(of: connection)))")

        let device = ADBDevice(connection: connection, key: key, host: host,
                               onNote: onNote, onClose: onClose)
        do {
            try await device.handshake(onStage: onStage)
        } catch {
            // A half-open socket to 5555 outlives the failed handshake otherwise, and on an old
            // adbd that can make the follow-up probe look like a dead TV.
            await device.close()
            throw error
        }
        return device
    }

    /// The interface names the socket is bound to, for `SocketRoute` to interpret.
    ///
    /// Asked of the path rather than of `localEndpoint`: the endpoint hides which interface the
    /// packets leave by, and a tunnel *is* an interface name here.
    private static func route(of connection: NWConnection) -> [String] {
        connection.currentPath?.availableInterfaces.map(\.name) ?? []
    }

    /// The `AUTH arg0=3` payload: the key field `adb` sends, plus the NUL adbd requires.
    ///
    /// The NUL is not decoration. adbd's `adb_auth_confirm_key` opens with
    ///
    ///     if (key[len - 1] != '\0') { D("Key must be a null-terminated string"); return; }
    ///
    /// and that `return` is the whole failure mode: the key never reaches the framework socket,
    /// so SystemServer never raises *"Allow USB debugging?"*, adbd sends nothing back, and the
    /// client waits out its grace period against a TV that looks asleep. No error, no dialog,
    /// no trace. `adb` on a PC sends `size + 1` bytes from `adb_auth_get_userkey`, `.pub` file
    /// included, for exactly this reason.
    static func authPublicKeyPayload(_ field: String) -> Data {
        Data.adbString(field)
    }

    private func handshake(onStage: @escaping @Sendable (ADBConnectionStage) -> Void) async throws {
        onStage(.handshaking)

        // If adbd swallows the key there is no error to report and the read below simply waits.
        // Saying so at 20 s — while the user is still looking at a TV with no dialog on it — is
        // the difference between a dead end and an instruction.
        var silentDialog: Task<Void, Never>?
        defer { silentDialog?.cancel() }
        let note = onNote

        try await send(ADBMessage(command: .connect,
                                  arg0: ADBMessage.version,
                                  arg1: ADBMessage.maxPayload,
                                  payload: .adbString("host::")))

        var signed = false
        var publicKeyAttempts = 0
        while true {
            // After the public key is sent the TV shows a dialog and waits for a human, so the
            // second read needs a much longer grace period. Only the read *deadline* becomes a
            // timeout: rewriting every failure here as one is what let a cancelled socket report
            // itself as a slow TV and hide the real cause.
            let firstAnswer = publicKeyAttempts == 0
            // Once the key is on the wire the only thing left is a human reading a dialog, so
            // narrate the wait: if adbd swallowed the key there is no error to report and this
            // read simply runs out of time against a TV that looks asleep.
            if !firstAnswer && silentDialog == nil {
                silentDialog = after(20) {
                    if let note { note(ConnectDiagnosis.noDialogHint) }
                }
            }
            let message = try await readMessage(
                timeout: firstAnswer ? 10 : 90,
                stage: firstAnswer ? "the TV did not answer the connection request"
                                   : "waiting for approval on the TV")

            switch message.command {
            case .connect:
                banner = String(decoding: message.payload, as: UTF8.self)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
                onStage(.connected)
                readTask = Task { await self.readLoop() }
                return

            case .auth where message.arg0 == ADBAuthType.token.rawValue:
                if !signed {
                    // First challenge: prove we hold a key. If the TV already knows this key
                    // the next message is CNXN.
                    try await send(ADBMessage(command: .auth,
                                              arg0: ADBAuthType.signature.rawValue,
                                              payload: try key.sign(message.payload)))
                    signed = true
                } else {
                    // Unknown key: hand over the public key and let the TV prompt.
                    guard publicKeyAttempts < 3 else { throw ADBError.authenticationRejected }
                    publicKeyAttempts += 1
                    onStage(.awaitingApprovalOnTV)
                    try await send(ADBMessage(
                        command: .auth,
                        arg0: ADBAuthType.rsaPublicKey.rawValue,
                        payload: ADBDevice.authPublicKeyPayload(try key.publicKeyField())))
                }

            case .close:
                throw ADBError.authenticationRejected

            default:
                throw ADBError.protocolViolation(
                    "unexpected \(message.command) during the handshake")
            }
        }
    }

    private static func waitForReady(_ connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let gate = SingleResume(continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.stateUpdateHandler = nil
                    gate.resume(.success(()))
                case .failed(let error):
                    gate.resume(.failure(ADBError.connectFailed(error.localizedDescription)))
                case .cancelled:
                    gate.resume(.failure(ADBError.connectFailed(
                        "no route to the TV (check the IP and that network debugging is on)")))
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
        }
    }

    // MARK: - Services

    /// Runs `service` to completion and returns everything the device streamed on it.
    ///
    /// Completion is either the device closing the stream (shell) or `isComplete` matching the
    /// accumulated bytes (sync, which stays open until the host closes it).
    private func run(
        service: String,
        body: ((UInt32) -> Data)? = nil,
        isComplete: ((Data) -> Bool)? = nil,
        timeout: TimeInterval
    ) async throws -> Data {
        guard !isClosed else { throw ADBError.notConnected }

        let localID = nextLocalID
        nextLocalID &+= 1
        let request = ServiceRequest(localID: localID, isComplete: isComplete)
        requests[localID] = request

        try await send(ADBMessage(command: .open,
                                  arg0: localID,
                                  arg1: 0,
                                  payload: .adbString(service)))

        let watchdog = after(timeout) { [weak self] in await self?.expire(localID) }
        defer { watchdog.cancel() }

        do {
            try await request.waitReady()
            if let body {
                try await send(ADBMessage(command: .write,
                                          arg0: localID,
                                          arg1: request.remoteID,
                                          payload: body(request.remoteID)))
            }
            return try await request.waitForResult()
        } catch {
            requests[localID] = nil
            request.resolve(.failure(error))
            await sendClose(local: localID, remote: request.remoteID)
            throw error
        }
    }

    /// `shell:<command>` on the classic (v1) shell service. The command travels in the OPEN
    /// payload, so no write window is needed: safe for an old adbd and for a slow TV.
    func shell(_ command: String, timeout: TimeInterval = 30) async throws -> String {
        let data = try await run(service: "shell:\(command)", timeout: timeout)
        return String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: "\n")
    }

    /// Pulls a file with the `sync:` service. Binary-safe; the shell service is not, because it
    /// runs through a pty that rewrites line endings and would corrupt a PNG.
    func pull(_ path: String, timeout: TimeInterval = 30) async throws -> Data {
        let scanner = ADBSync.Scanner()
        let stream = try await run(service: "sync:",
                                   body: { _ in ADBSync.pullRequest(path) },
                                   isComplete: scanner.isTerminated,
                                   timeout: timeout)
        return try ADBSync.decode(stream)
    }

    /// Screen grab, mirroring the TV-DRIVING.md recipe (`screencap` then pull).
    /// `/data/local/tmp` is the one directory the adbd shell user always owns.
    func screenshot(path: String = "/data/local/tmp/tvremote-screen.png",
                    timeout: TimeInterval = 30) async throws -> Data {
        _ = try await shell("screencap -p \(path)", timeout: timeout)
        let png = try await pull(path, timeout: timeout)
        _ = try? await shell("rm -f \(path)")
        return png
    }

    func close() async {
        guard !isClosed else { return }
        isClosed = true
        readTask?.cancel()
        readTask = nil
        connection.cancel()
        let pending = requests
        requests.removeAll()
        for request in pending.values { request.resolve(.failure(ADBError.notConnected)) }
    }

    // MARK: - Message plumbing

    private func readLoop() async {
        do {
            while !isClosed {
                let header = try await readBytes(ADBMessage.headerSize)
                let length = Int(header.uint32LE(at: 12))
                guard length <= 1 << 20 else {
                    throw ADBError.protocolViolation("payload of \(length) bytes")
                }
                let payload = length > 0 ? try await readBytes(length) : Data()
                try await route(try ADBMessage.decode(header: header, payload: payload))
            }
        } catch {
            guard !isClosed else { return }
            await fail(error)
        }
    }

    private func route(_ message: ADBMessage) async throws {
        switch message.command {
        case .okay:
            // A READY from the TV is where its id for the stream arrives, so this is the one
            // place that learns it.
            let ids = StreamIDs(fromDevice: message)
            requests[ids.local]?.markReady(remoteID: ids.remote)

        case .write:
            let ids = StreamIDs(fromDevice: message)
            guard let request = requests[ids.local] else {
                await sendClose(local: ids.local, remote: ids.remote)
                return
            }
            request.append(message.payload)
            // Acknowledge every WRTE or the device stops after its first window.
            try await send(ADBMessage(command: .okay,
                                      arg0: ids.local,
                                      arg1: ids.remote))
            if let isComplete = request.isComplete, isComplete(request.buffer) {
                await finish(request.localID, with: .success(request.buffer))
            }

        case .close:
            let ids = StreamIDs(fromDevice: message)
            if let request = requests[ids.local] {
                await finish(request.localID, with: .success(request.buffer))
            }

        case .auth:
            throw ADBError.authenticationRejected

        default:
            break   // CNXN/SYNC/STLS are meaningless once the session is up
        }
    }

    private func finish(_ localID: UInt32, with result: Result<Data, Error>) async {
        guard let request = requests.removeValue(forKey: localID) else { return }
        request.resolve(result)
        await sendClose(local: localID, remote: request.remoteID)
    }

    private func expire(_ localID: UInt32) async {
        guard requests[localID] != nil else { return }
        await finish(localID, with: .failure(ADBError.timeout("the TV stopped streaming")))
    }

    private func fail(_ error: Error) async {
        isClosed = true
        readTask = nil
        connection.cancel()
        let pending = requests
        requests.removeAll()
        for request in pending.values { request.resolve(.failure(error)) }
        onClose?((error as? ADBError) ?? .io(error.localizedDescription))
    }

    private func sendClose(local: UInt32, remote: UInt32) async {
        guard remote != 0, !isClosed else { return }
        try? await send(ADBMessage(command: .close, arg0: local, arg1: remote))
    }

    private func send(_ message: ADBMessage) async throws {
        let data = message.encoded()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: ADBError.io(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func readBytes(_ count: Int) async throws -> Data {
        while buffer.count < count {
            let chunk = try await receiveChunk()
            guard !chunk.isEmpty else { throw ADBError.io("the TV closed the connection") }
            buffer.append(chunk)
        }
        let slice = Data(buffer.prefix(count))
        buffer.removeFirst(count)
        return slice
    }

    private func readMessage(timeout: TimeInterval, stage: String) async throws -> ADBMessage {
        // One budget for the whole message, not one per read: a deadline that restarts for the
        // payload makes the caller's 10 s mean 20 s.
        let end = Date().addingTimeInterval(timeout)
        let header = try await readBytesWithTimeout(ADBMessage.headerSize, until: end, stage: stage)
        let length = Int(header.uint32LE(at: 12))
        guard length <= 1 << 20 else {
            throw ADBError.protocolViolation("payload of \(length) bytes")
        }
        let payload = length > 0
            ? try await readBytesWithTimeout(length, until: end, stage: stage)
            : Data()
        return try ADBMessage.decode(header: header, payload: payload)
    }

    /// The handshake is the only place a silent TV must be detected, so the watchdog lives here
    /// rather than on every read: cancelling the connection makes the pending receive fail.
    ///
    /// That cancellation is also how the *deadline* reaches this read, so the failure is reported
    /// as a timeout only when the deadline is what fired — a socket that dies for any other
    /// reason keeps its own error and says so.
    private func readBytesWithTimeout(_ count: Int, until end: Date,
                                      stage: String) async throws -> Data {
        let deadline = Deadline()
        let connection = self.connection
        let remaining = max(0.05, end.timeIntervalSinceNow)
        let watchdog = after(remaining) {
            deadline.elapse()
            connection.cancel()
        }
        defer { watchdog.cancel() }

        do {
            let data = try await readBytes(count)
            // The watchdog can fire while the last chunk is already in flight. The socket is
            // cancelled either way, so a slow-but-arriving answer is still a timeout: reporting
            // it as success would hand back a session that cannot send.
            if deadline.hasElapsed { throw ADBError.timeout(stage) }
            return data
        } catch {
            if deadline.hasElapsed { throw ADBError.timeout(stage) }
            throw error
        }
    }

    private func receiveChunk() async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: ADBError.io(error.localizedDescription))
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if isComplete {
                    continuation.resume(returning: Data())
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }
}

/// Runs `perform` only if the deadline genuinely elapses.
///
/// `try? await Task.sleep(…)` reads like "wait, then give up", but a cancelled sleep throws and
/// `try?` discards the throw, so the body runs the *instant* the owner cancels the task. Every
/// timeout in this file was written that way, which turned "stop waiting, we are done" into
/// "cancel the socket we are still using" — killing each connection as it became ready.
func after(_ seconds: TimeInterval,
           perform body: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
    Task {
        do {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        } catch {
            return      // the work finished first; the deadline is moot
        }
        await body()
    }
}

/// Records that a deadline genuinely elapsed.
///
/// A watchdog can only stop a pending operation by cancelling it, which is indistinguishable
/// from the operation failing on its own. This is the bit that tells the two apart, so "timed
/// out" is reported only when it is true.
final class Deadline: @unchecked Sendable {
    private let lock = NSLock()
    private var elapsed = false

    func elapse() {
        lock.lock()
        defer { lock.unlock() }
        elapsed = true
    }

    var hasElapsed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return elapsed
    }
}

/// Words for the route a session actually took.
///
/// Every unexplained failure of this app so far came down to one unanswerable question: did the
/// bytes leave on Wi-Fi toward the TV, or did something else — a VPN tunnel, the cellular
/// interface, a router that will not pass LAN traffic — carry them off? Naming the interfaces
/// turns that from a theory into a fact on screen.
///
/// It takes interface *names* (`en0`, `utun3`, `pdp_ip0`) rather than asking `NWPath` what it can
/// route over: a VPN-over-Wi-Fi path is true for both interfaces, so a "does it use Wi-Fi?" test
/// answers yes and hides the tunnel — the exact case worth reporting. It is also pure, so the
/// interpretation of those names can be tested without a network.
enum SocketRoute {
    /// Interface name prefixes that mean the packets are leaving through a tunnel.
    private static let tunnelPrefixes = ["utun", "ipsec", "ppp", "tap"]

    static func isTunnel(_ name: String) -> Bool {
        tunnelPrefixes.contains { name.hasPrefix($0) }
    }

    static func describe(interfaces: [String]) -> String {
        guard !interfaces.isEmpty else { return "through no interface the phone would name" }
        let names = interfaces.sorted().joined(separator: ", ")
        if let tunnel = interfaces.sorted().first(where: isTunnel) {
            return "via \(names) — \(tunnel) is a tunnel, and a VPN can take the TV's subnet "
                + "off the LAN"
        }
        return "via \(names)"
    }
}

// MARK: - Supporting types

/// One in-flight service (a shell command, a file pull) and its output so far.
private final class ServiceRequest {
    let localID: UInt32
    let isComplete: ((Data) -> Bool)?
    private(set) var remoteID: UInt32 = 0
    private(set) var buffer = Data()

    private var readyWaiter: CheckedContinuation<Void, Error>?
    private var resultWaiter: CheckedContinuation<Data, Error>?
    private var result: Result<Data, Error>?

    init(localID: UInt32, isComplete: ((Data) -> Bool)?) {
        self.localID = localID
        self.isComplete = isComplete
    }

    func append(_ data: Data) {
        buffer.append(data)
    }

    func markReady(remoteID: UInt32) {
        self.remoteID = remoteID
        readyWaiter?.resume()
        readyWaiter = nil
    }

    func waitReady() async throws {
        guard remoteID == 0 else { return }
        try await withCheckedThrowingContinuation { readyWaiter = $0 }
    }

    func waitForResult() async throws -> Data {
        if let result { return try result.get() }
        return try await withCheckedThrowingContinuation { resultWaiter = $0 }
    }

    func resolve(_ outcome: Result<Data, Error>) {
        guard result == nil else { return }
        result = outcome
        if case .failure(let error) = outcome, let waiter = readyWaiter {
            readyWaiter = nil
            waiter.resume(throwing: error)
        }
        resultWaiter?.resume(with: outcome)
        resultWaiter = nil
    }
}

/// Guards a continuation that may be resumed from several NWConnection states.
private final class SingleResume<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?

    init(_ continuation: CheckedContinuation<Value, Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<Value, Error>) {
        lock.lock()
        let waiter = continuation
        continuation = nil
        lock.unlock()
        waiter?.resume(with: result)
    }
}
