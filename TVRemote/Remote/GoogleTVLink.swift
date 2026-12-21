//
//  GoogleTVLink.swift
//  TVRemote
//
//  One TLS connection to the TV's remote service, carrying framed protobuf messages.
//
//  The TV's server certificate is self-signed and different on every set, so it is deliberately
//  not verified — but it is not ignored either: pairing hashes the RSA numbers inside it, so the
//  verify block captures it and hands the DER back before accepting. That is the only reason the
//  block exists; a client that skipped verification entirely would pair with a TV whose numbers
//  it could never read.
//
//  Two details decide whether keys feel instant:
//
//    * TCP_NODELAY. A key press is one small write followed by a wait for the TV to react;
//      with Nagle's algorithm on, that write can sit for tens of milliseconds. The reference
//      client gets this for free from asyncio's transports, and it is most of the difference
//      between a measured 24 ms and a remote that feels slow.
//    * Framing in both directions. Every message is a varint length followed by the body, and
//      reads split wherever TCP likes, so the buffer has to hold partial messages.
//

import Darwin
import Foundation
import Network
import Security

/// What the socket reported, as a bare clause.
///
/// These deliberately carry no verdict and no prefix: this is the layer that knows which bytes
/// moved, not what the person holding the phone should do about it. `GoogleTVError` owns the
/// sentences, and it prefixes each one exactly once — which is why a report no longer reads
/// "No answer from the TV: No answer from the TV: the handshake with the TV did not finish".
enum LinkError: LocalizedError, Equatable {
    case timeout(String)
    case refused(String)
    /// The TV answered, then abort the handshake itself. TLS alerts are how a TV says it will not
    /// talk to this client — most often an unrecognised certificate — and unlike a socket that
    /// stays open, it is a verdict rather than a wait.
    case tls(OSStatus)
    case closed(String)
    case unusable(String)

    var errorDescription: String? {
        switch self {
        case .timeout(let detail):
            return detail
        case .refused(let detail):
            return detail
        case .tls(let status):
            return "the TLS handshake was refused (status \(status))"
        case .closed(let detail):
            return detail
        case .unusable(let detail):
            return detail
        }
    }
}

/// The messages that have arrived and not yet been taken.
///
/// A stream would be more idiomatic, but pairing is strictly one exchange at a time and every
/// exchange needs its own deadline; a single-consumer queue with a resumable waiter states that
/// contract directly.
///
/// Each `next` call owns its deadline, and a call may ask for none. The timer used to be
/// fire-and-forget with no record of which call armed it, so the timer from an *earlier* receive
/// expired whatever waiter happened to be pending when it fired. The session's read loop asks
/// for no deadline at all: a TV that has stopped talking — power cut, panel off, Wi-Fi asleep —
/// is noticed by the socket through TCP keepalive, not by a stopwatch invented here, because
/// the protocol has no client-side ping and a quiet TV is still a healthy one.
final class MessageInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [Data] = []
    private var waiter: CheckedContinuation<Data, Error>?
    private var failure: Error?
    /// The identity of the pending waiter, so a deadline armed for an older call finds the
    /// waiter it was meant for gone instead of expiring its successor.
    private var waiterID: UInt64 = 0
    private var deadline: Task<Void, Never>?

    func push(_ message: Data) {
        lock.lock()
        if let waiter {
            self.waiter = nil
            self.waiterID &+= 1
            let timer = deadline
            deadline = nil
            lock.unlock()
            timer?.cancel()
            waiter.resume(returning: message)
        } else {
            pending.append(message)
            lock.unlock()
        }
    }

    func fail(_ error: Error) {
        lock.lock()
        failure = error
        let waiter = self.waiter
        self.waiter = nil
        self.waiterID &+= 1
        let timer = deadline
        deadline = nil
        lock.unlock()
        timer?.cancel()
        waiter?.resume(throwing: error)
    }

    /// The next message, or an error when the connection ends or the deadline passes. Pass
    /// `nil` to wait for the socket and the TV alone.
    func next(timeout: TimeInterval?) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            lock.lock()
            if !pending.isEmpty {
                let message = pending.removeFirst()
                lock.unlock()
                continuation.resume(returning: message)
                return
            }
            if let failure {
                lock.unlock()
                continuation.resume(throwing: failure)
                return
            }
            waiter = continuation
            waiterID &+= 1
            if let timeout {
                let id = waiterID
                deadline = after(timeout) { [weak self] in
                    self?.expire(waiterID: id)
                }
            }
            lock.unlock()
        }
    }

    private func expire(waiterID: UInt64) {
        lock.lock()
        guard let waiter, self.waiterID == waiterID else {
            lock.unlock()
            return
        }
        self.waiter = nil
        self.waiterID &+= 1
        deadline = nil
        lock.unlock()
        waiter.resume(throwing: LinkError.timeout("the TV did not answer in time"))
    }
}

/// Holds what the TLS handshake offered between the verify block and the link that owns it.
/// Separate from `GoogleTVLink` only because the verify block runs before `init` completes and
/// therefore cannot hold `self`.
private final class PeerCertificateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = PeerCertificate.Reading(leaf: nil, account: "the handshake was never verified")

    func put(_ reading: PeerCertificate.Reading) {
        lock.lock()
        stored = reading
        lock.unlock()
    }

    var reading: PeerCertificate.Reading {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

final class GoogleTVLink: @unchecked Sendable {
    /// The TV answers every pairing step within ten seconds; anything far beyond that is a
    /// stale connection, not a slow TV.
    static let defaultTimeout: TimeInterval = 10

    let host: String
    let port: UInt16

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "dev.pi.tvremote.gtv.link")
    private let lock = NSLock()
    private let inbox = MessageInbox()

    /// Carries the TV's certificate out of the TLS verify block. The block fires from the
    /// handshake, which can run before `init` has finished, so it must not capture `self`.
    private let peerBox: PeerCertificateBox

    private var framer = ProtoFramer()
    private var isUp = false
    private var closed = false
    /// Closed deliberately from this side, not by the TV or by a failure. Whoever is waiting on
    /// `open()` uses it to tell "the app cancelled this attempt" apart from "the TV refused it":
    /// the first needs no verdict and no pair-port probe.
    private var closedByUs = false
    private var handshakeDone = false
    private var readyContinuation: CheckedContinuation<Void, Error>?
    /// The task that will fail the handshake if it runs past the deadline. Held so a handshake
    /// that finishes first can cancel it.
    private var handshakeDeadline: Task<Void, Never>?
    /// What iOS said while it held the socket in `.waiting` instead of connecting or refusing.
    private var parked: String?
    /// Whether that wait was iOS withholding the local network rather than an unfinished route.
    private var parkedForPermission = false

    /// Called once when the link stops, so the owner can surface it without polling.
    var onClose: (@Sendable (Error?) -> Void)?

    /// The TV's TLS server certificate, captured during the handshake. Pairing cannot compute
    /// its secret without it.
    var peerCertificateDER: Data? {
        peerBox.reading.leaf
    }

    /// What the handshake offered, so a miss can name what was seen instead of guessing.
    var peerCertificateAccount: String {
        peerBox.reading.account
    }

    /// Whether the wait was iOS withholding local-network access — a switch in Settings, not the
    /// TV's silence, and the one cause that must not be reported as "no answer from the TV".
    var permissionRefused: Bool {
        lock.lock()
        defer { lock.unlock() }
        return parkedForPermission
    }

    /// Whether this link was ended by `close()` rather than by the TV. A new connect attempt
    /// closes the previous link, so its waiter wakes up with a `closed` error that is not a
    /// failure of the TV at all.
    var closedByApp: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closedByUs
    }

    init(host: String, port: UInt16, identity: sec_identity_t) {
        self.host = host
        self.port = port

        let tls = NWProtocolTLS.Options()
        let box = PeerCertificateBox()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
        // A resumed session carries no Certificate message: the certificate was exchanged when the
        // session was first established, and re-presenting it is exactly the work resumption skips.
        // The TV's key lives in those bytes and nowhere else, so the handshake has to be a full one
        // every time — these two switches are what this app is trading a saved round trip for.
        sec_protocol_options_set_tls_resumption_enabled(tls.securityProtocolOptions, false)
        sec_protocol_options_set_tls_tickets_enabled(tls.securityProtocolOptions, false)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { metadata, trust, complete in
            // The trust handed in here carries the chain the TV presented; the metadata visitor is
            // only a second witness. Pairing cannot compute its secret without these bytes, and
            // the connection stays open whether or not they were captured, so this is the one
            // moment they exist.
            box.put(PeerCertificate.read(trust: trust, metadata: metadata))
            // Self-signed by construction: there is no authority to check it against, and the
            // certificate's job is to carry the RSA numbers, not to prove an identity.
            complete(true)
        }, queue)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        // The session's read loop waits without a deadline, so the kernel is what notices a TV
        // that vanished mid-session: keepalive probes after fifteen seconds of silence, four of
        // them five seconds apart. The protocol has no client ping, and a silent socket is
        // otherwise indistinguishable from a dead one until it is probed.
        tcp.enableKeepalive = true
        tcp.keepaliveIdleTime = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 4

        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        // `UInt16` spans the whole port range, so the failable initialiser can only fail for a
        // value this type cannot hold. Falling back to another port would dial the wrong service
        // in silence, which is worse than the trap.
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            preconditionFailure("port \(port) is not representable as an endpoint port")
        }
        connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: parameters)
        peerBox = box
    }

    // MARK: - Lifecycle

    /// Opens the connection and waits for TLS to be ready.
    func open(timeout: TimeInterval = defaultTimeout) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            readyContinuation = continuation
            lock.unlock()

            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.becomeReady()
                    self.read()
                case .failed(let error):
                    self.fail(Self.refusal(of: error) ?? LinkError.refused(error.localizedDescription))
                case .waiting(let error):
                    // iOS parks a connection here for anything it believes it can recover from,
                    // and a TLS alert arrives as one of those. It is not recoverable: the TV has
                    // already said no, so it is reported now rather than waited out until the
                    // deadline, which used to spend ten seconds to learn nothing.
                    guard let refusal = Self.refusal(of: error) else {
                        self.noteParked(error)
                        return
                    }
                    self.fail(refusal)
                case .cancelled:
                    self.fail(LinkError.closed("the TV closed the connection"))
                default:
                    break
                }
            }
            // Armed before the socket starts so a handshake that wins the race can always cancel
            // it. It used to be fire-and-forget: ten seconds after `open()` — including ten
            // seconds after a *successful* handshake — the deadline ran and failed the live
            // session with "the handshake with the TV did not finish".
            let deadline = after(timeout) { [weak self] in
                self?.expireHandshake()
            }
            lock.lock()
            handshakeDeadline = deadline
            lock.unlock()
            connection.start(queue: queue)
        }
    }

    /// The TLS alert behind a `Network` state change, if that is what it is.
    ///
    /// `NWError.tls` is the handshake failing at the TLS layer, which for this TV means a
    /// certificate it would not accept. Everything else in `.waiting` (a route that is not up, the
    /// local-network permission still unanswered) stays waiting, because those really can clear.
    private static func refusal(of error: NWError) -> LinkError? {
        guard case .tls(let status) = error else { return nil }
        return .tls(status)
    }

    /// Whether a deadline that fires now still has a handshake left to fail.
    ///
    /// The deadline is armed when `open()` starts and a successful handshake cannot be allowed
    /// to run into it: failing a live session with "the handshake did not finish" ten seconds
    /// after it completed is what "keeps losing connection" was.
    static func deadlineStillBites(handshakeDone: Bool, closed: Bool) -> Bool {
        !handshakeDone && !closed
    }

    /// The deadline passed without a handshake. Whatever iOS said about the socket goes into the
    /// sentence: a socket it is holding for a permission answer and a TV that never replied
    /// arrive here identically otherwise, and they want opposite things done about them.
    private func expireHandshake() {
        lock.lock()
        let mootsDeadline = !Self.deadlineStillBites(handshakeDone: handshakeDone, closed: closed)
        let reason = parked
        lock.unlock()
        guard !mootsDeadline else { return }

        var detail = "the handshake with the TV did not finish"
        if let reason { detail += " (iOS kept the connection parked: \(reason))" }
        fail(LinkError.timeout(detail))
    }

    /// Records what iOS said while holding the socket in `.waiting`.
    private func noteParked(_ error: NWError) {
        let reason = Self.describe(error)
        let permission = Self.isPermissionRefusal(error)
        lock.lock()
        parked = reason
        parkedForPermission = parkedForPermission || permission
        lock.unlock()
    }

    /// `NWError` as a line a reader can act on: the POSIX code with its text, since
    /// "POSIX 13 (Permission denied)" names the switch while "the operation could not be
    /// completed" names nothing.
    static func describe(_ error: NWError) -> String {
        switch error {
        case .posix(let code):
            let text = String(cString: strerror(code.rawValue))
            return "POSIX \(code.rawValue) (\(text))"
        case .dns(let code):
            return "DNS \(code)"
        case .tls(let status):
            return "TLS \(status)"
        default:
            return error.localizedDescription
        }
    }

    /// Whether this is iOS refusing the local network (EACCES/EPERM) rather than a route that has
    /// not come up yet. Both arrive as `.waiting`; only the first will never clear by itself.
    static func isPermissionRefusal(_ error: NWError) -> Bool {
        guard case .posix(let code) = error else { return false }
        return code == .EACCES || code == .EPERM
    }

    func send(_ body: Data) async throws {
        guard isOpen else { throw LinkError.unusable("the connection is not open") }
        let framed = body.framed()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: framed, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: LinkError.closed(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    /// Whether the connection is up. Read through the lock because the state changes on the
    /// link's own queue.
    var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isUp
    }

    /// The next message from the TV. `nil` waits for a message or for the socket to end.
    func receive(timeout: TimeInterval? = defaultTimeout) async throws -> Data {
        try await inbox.next(timeout: timeout)
    }

    /// Closes from our side. Deliberate: no error is reported to `onClose`, because nothing went
    /// wrong.
    func close() {
        lock.lock()
        let wasClosed = closed
        closed = true
        closedByUs = true
        isUp = false
        let continuation = readyContinuation
        readyContinuation = nil
        let deadline = handshakeDeadline
        handshakeDeadline = nil
        lock.unlock()
        deadline?.cancel()

        let reason = LinkError.closed("closed by the app")
        continuation?.resume(throwing: reason)
        if !wasClosed { inbox.fail(reason) }
        connection.cancel()
    }

    // MARK: - Reading

    private func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.deliver(data)
            }
            if let error {
                self.fail(LinkError.closed(error.localizedDescription))
                return
            }
            if isComplete {
                self.fail(LinkError.closed("the TV hung up"))
                return
            }
            self.read()
        }
    }

    private func deliver(_ chunk: Data) {
        framer.append(chunk)
        while true {
            do {
                guard let message = try framer.next() else { return }
                inbox.push(message)
            } catch {
                fail(error)
                return
            }
        }
    }

    // MARK: - Settling

    /// Finishes the handshake promise at most once.
    private func becomeReady() {
        lock.lock()
        guard !handshakeDone, !closed else { lock.unlock(); return }
        handshakeDone = true
        isUp = true
        let continuation = readyContinuation
        readyContinuation = nil
        let deadline = handshakeDeadline
        handshakeDeadline = nil
        lock.unlock()
        deadline?.cancel()
        continuation?.resume()
    }

    /// Tears the link down once and reports why. Everything after the first failure is a dead
    /// connection, so it is cancelled rather than left to time out on its own.
    private func fail(_ error: Error) {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        isUp = false
        handshakeDone = true
        let continuation = readyContinuation
        readyContinuation = nil
        let deadline = handshakeDeadline
        handshakeDeadline = nil
        lock.unlock()
        deadline?.cancel()

        continuation?.resume(throwing: error)
        inbox.fail(error)
        onClose?(error)
        connection.cancel()
    }
}
