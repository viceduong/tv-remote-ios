//
//  TVDiscovery.swift
//  TVRemote
//
//  The TV's address is DHCP and has already moved twice (.17 → .25), so the app cannot
//  ship with it baked in and there is no mDNS/Bonjour to ask: adb-over-TCP on Android 7
//  advertises nothing. What is left is the honest approach — connect to port 5555 across
//  the /24 we are on and keep whoever answers like an adb device.
//
//  A probe stops one step short of a full handshake: it sends CNXN and reads the reply
//  (AUTH token = adb, CNXN = adb that already trusts us). Nothing prompts the TV, because
//  the on-screen approval dialog only appears once a public key has been sent.
//

import Foundation
import Network

struct TVProbeResult: Identifiable, Hashable, Sendable {
    enum Trust: Hashable, Sendable {
        /// The TV already holds our key: connecting is silent.
        case trusted
        /// adb, but our key is unknown — connecting pops the approval dialog on the TV.
        case needsApproval
    }

    let host: String
    let port: UInt16
    /// `ro.product.model` from the CNXN banner, when the TV answered with one.
    let model: String?
    let trust: Trust

    var id: String { "\(host):\(port)" }

    var displayName: String {
        if let model, !model.isEmpty { return model }
        return port == TVDiscovery.adbPort ? "Android TV" : "adb on \(host)"
    }

    var requiresApproval: Bool { trust == .needsApproval }
}

enum TVDiscovery {
    static let adbPort: UInt16 = 5555

    // MARK: - Scanning

    /// Probes every host in `prefix`/24 and yields each responder as it is found.
    ///
    /// A sliding window keeps ~24 sockets in flight: a full sweep of a /24 then costs
    /// roughly `254 / 24 × timeout` instead of a quarter of an hour of sequential waiting.
    static func scan(
        prefix: String,
        port: UInt16 = adbPort,
        concurrency: Int = 24,
        timeout: TimeInterval = 1.0
    ) -> AsyncStream<TVProbeResult> {
        AsyncStream { continuation in
            let task = Task {
                var hosts = (1 ... 254).map { "\(prefix).\($0)" }
                hosts.shuffle()   // do not make the router answer the same order every sweep
                await withTaskGroup(of: TVProbeResult?.self) { group in
                    var queue = hosts.makeIterator()
                    for _ in 0 ..< max(1, concurrency) {
                        guard let host = queue.next() else { break }
                        group.addTask { await probe(host: host, port: port, timeout: timeout) }
                    }
                    while let result = await group.next() {
                        if let result { continuation.yield(result) }
                        guard let host = queue.next() else { continue }
                        group.addTask { await probe(host: host, port: port, timeout: timeout) }
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The /24 the phone is on, e.g. `192.168.1`. `en0` is Wi-Fi on iOS; the fallback
    /// covers the odd case where Wi-Fi is bridged under another interface name.
    static func localSubnetPrefix() -> String? {
        var best: String?
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(interfaces) }

        for interface in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = UInt32(interface.pointee.ifa_flags)
            guard flags & UInt32(IFF_UP) != 0, flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            guard let address = interface.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let size = socklen_t(address.pointee.sa_len)
            guard getnameinfo(address, size, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
            else { continue }

            let text = String(cString: host)
            let octets = text.split(separator: ".")
            guard octets.count == 4 else { continue }
            let prefix = octets.prefix(3).joined(separator: ".")
            if String(cString: interface.pointee.ifa_name) == "en0" { return prefix }
            best = best ?? prefix
        }
        return best
    }

    // MARK: - Single probe

    static func probe(host: String, port: UInt16 = adbPort, timeout: TimeInterval = 1.0) async -> TVProbeResult? {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { return nil }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let connection = NWConnection(host: NWEndpoint.Host(host),
                                      port: endpointPort,
                                      using: NWParameters(tls: nil, tcp: tcp))
        let session = ProbeSession(connection: connection, host: host, port: port, timeout: timeout)
        return await session.run()
    }
}

/// One in-flight probe. Every callback runs on the private serial queue, so the mutable
/// state below needs no locking; the continuation is resumed at most once via `finish`.
private final class ProbeSession: @unchecked Sendable {
    private enum Observation {
        case incomplete
        case notADB
        case found(TVProbeResult)
    }

    private let connection: NWConnection
    private let host: String
    private let port: UInt16
    private let timeout: TimeInterval
    private let queue = DispatchQueue(label: "dev.pi.tvremote.probe", qos: .utility)

    private var continuation: CheckedContinuation<TVProbeResult?, Never>?
    private var buffer = Data()
    private var settled = false

    init(connection: NWConnection, host: String, port: UInt16, timeout: TimeInterval) {
        self.connection = connection
        self.host = host
        self.port = port
        self.timeout = timeout
    }

    func run() async -> TVProbeResult? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    self.continuation = continuation
                    self.connection.stateUpdateHandler = { [weak self] state in
                        self?.handle(state)
                    }
                    self.connection.start(queue: self.queue)
                    self.queue.asyncAfter(deadline: .now() + self.timeout) { [weak self] in
                        self?.finish(nil)
                    }
                }
            }
        } onCancel: {
            queue.async { self.finish(nil) }
        }
    }

    private func handle(_ state: NWConnection.State) {
        switch state {
        case .ready:
            sendConnect()
        case .failed, .cancelled, .waiting:
            // `.waiting` means the route is gone (wrong subnet, TV asleep): no point waiting
            // out the timeout, the router has already told us.
            finish(nil)
        default:
            break
        }
    }

    private func sendConnect() {
        let message = ADBMessage(command: .connect,
                                 arg0: ADBMessage.version,
                                 arg1: ADBMessage.maxPayload,
                                 payload: .adbString("host::"))
        connection.send(content: message.encoded(), completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil {
                self.finish(nil)
            } else {
                self.receive()
            }
        })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.buffer.append(data) }
            switch self.observe() {
            case .found(let result):
                self.finish(result)
            case .notADB:
                self.finish(nil)
            case .incomplete:
                if error != nil || isComplete {
                    self.finish(nil)
                } else {
                    self.receive()
                }
            }
        }
    }

    /// Reads one adb message out of the accumulated bytes. Anything that is not a valid
    /// adb frame (magic is the one's complement of the command) is some other service.
    private func observe() -> Observation {
        guard buffer.count >= ADBMessage.headerSize else { return .incomplete }
        let rawCommand = buffer.uint32LE(at: 0)
        guard let command = ADBCommand(rawValue: rawCommand),
              buffer.uint32LE(at: 20) == rawCommand ^ 0xFFFF_FFFF else { return .notADB }

        let length = Int(buffer.uint32LE(at: 12))
        guard length <= 1 << 20 else { return .notADB }
        guard buffer.count >= ADBMessage.headerSize + length else { return .incomplete }

        let payload = Data(buffer[(buffer.startIndex + ADBMessage.headerSize) ..< buffer.endIndex])
        switch command {
        case .connect:
            return .found(TVProbeResult(host: host, port: port,
                                        model: Self.model(in: payload), trust: .trusted))
        case .auth:
            return .found(TVProbeResult(host: host, port: port, model: nil, trust: .needsApproval))
        default:
            return .notADB
        }
    }

    /// `device::ro.product.model=KD-49X8000C;ro.product.name=BRAVIA…;`
    private static func model(in banner: Data) -> String? {
        let text = String(decoding: banner, as: UTF8.self)
        guard let range = text.range(of: "ro.product.model=") else { return nil }
        let value = text[range.upperBound...].prefix { $0 != ";" && $0 != "\0" }
        return value.isEmpty ? nil : String(value)
    }

    private func finish(_ result: TVProbeResult?) {
        guard !settled else { return }
        settled = true
        continuation?.resume(returning: result)
        continuation = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
    }
}
