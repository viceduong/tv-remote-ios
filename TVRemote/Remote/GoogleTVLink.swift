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
/// contract directly, and a late timer simply finds no waiter and does nothing.
final class MessageInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [Data] = []
    private var waiter: CheckedContinuation<Data, Error>?
    private var failure: Error?

    func push(_ message: Data) {
        lock.lock()
        if let waiter {
            self.waiter = nil
            lock.unlock()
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
        lock.unlock()
        waiter?.resume(throwing: error)
    }

    /// The next message, or an error when the connection ends or the deadline passes.
    func next(timeout: TimeInterval) async throws -> Data {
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
            lock.unlock()
            _ = after(timeout) { [weak self] in
                self?.expire()
            }
        }
    }

    private func expire() {
        lock.lock()
        guard let waiter else {
            lock.unlock()
            return
        }
        self.waiter = nil
        lock.unlock()
        waiter.resume(throwing: LinkError.timeout("the TV did not answer in time"))
    }
}

/// Holds the TV's certificate between the TLS verify block and the link that owns it. Separate
/// from `GoogleTVLink` only because the verify block runs before `init` completes and therefore
/// cannot hold `self`.
private final class PeerCertificateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?

    func put(_ certificate: Data) {
        lock.lock()
        stored = certificate
        lock.unlock()
    }

    var leaf: Data? {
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
    private var handshakeDone = false
    private var readyContinuation: CheckedContinuation<Void, Error>?

    /// Called once when the link stops, so the owner can surface it without polling.
    var onClose: (@Sendable (Error?) -> Void)?

    /// The TV's TLS server certificate, captured during the handshake. Pairing cannot compute
    /// its secret without it.
    var peerCertificateDER: Data? {
        peerBox.leaf
    }

    init(host: String, port: UInt16, identity: sec_identity_t) {
        self.host = host
        self.port = port

        let tls = NWProtocolTLS.Options()
        let box = PeerCertificateBox()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { metadata, _, complete in
            // The public SDK exposes the peer chain only as a visitor over `sec_certificate_t`
            // handles (`sec_protocol_metadata_copy_peer_certificate` is not in it), so the leaf
            // is the first certificate the visitor offers.
            var leaf: Data?
            sec_protocol_metadata_access_peer_certificate_chain(metadata) { certificate in
                guard leaf == nil else { return }
                let secCertificate = sec_certificate_copy_ref(certificate).takeRetainedValue()
                leaf = SecCertificateCopyData(secCertificate) as Data
            }
            if let leaf = leaf {
                box.put(leaf)
            }
            // Self-signed by construction: there is no authority to check it against, and the
            // certificate's job is to carry the RSA numbers, not to prove an identity.
            complete(true)
        }, queue)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true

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
                    guard let refusal = Self.refusal(of: error) else { return }
                    self.fail(refusal)
                case .cancelled:
                    self.fail(LinkError.closed("the TV closed the connection"))
                default:
                    break
                }
            }
            connection.start(queue: queue)
            _ = after(timeout) { [weak self] in
                self?.fail(LinkError.timeout("the handshake with the TV did not finish"))
            }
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

    /// The next message from the TV.
    func receive(timeout: TimeInterval = defaultTimeout) async throws -> Data {
        try await inbox.next(timeout: timeout)
    }

    /// Closes from our side. Deliberate: no error is reported to `onClose`, because nothing went
    /// wrong.
    func close() {
        lock.lock()
        let wasClosed = closed
        closed = true
        isUp = false
        let continuation = readyContinuation
        readyContinuation = nil
        lock.unlock()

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
        lock.unlock()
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
        lock.unlock()

        continuation?.resume(throwing: error)
        inbox.fail(error)
        onClose?(error)
        connection.cancel()
    }
}
