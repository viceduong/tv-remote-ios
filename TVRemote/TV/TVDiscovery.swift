//
//  TVDiscovery.swift
//  TVRemote
//
//  The TV's address is DHCP and has already moved twice (.17 → .25), so the app cannot ship
//  with it baked in. adb-over-TCP on Android 7 advertises no Bonjour service of its own, so
//  there are two ways to find it, tried in this order:
//
//    1. Ask the TV's *other* advertisements — a BRAVIA with Chromecast built in answers to
//       `_googlecast._tcp`, which hands us its address in a second or two and still works
//       when the phone and TV sit on different subnets.
//    2. Sweep the /24 on port 5555. Slower, and blind across a subnet boundary, but it is the
//       only option when the TV advertises nothing.
//
//  The whole shape of this file follows from one fact about iOS: until the user answers the
//  "Allow Local Network" alert, every socket parks in `.waiting`. Treating that as failure —
//  the obvious reading — makes the first scan report an empty network while the alert is
//  still on screen, and makes a single "Don't Allow" look exactly like a TV that is switched
//  off. So permission is settled *before* anything sweeps: the Bonjour browse doubles as the
//  permission probe (it reaches `.ready` the moment the user taps Allow, and reports
//  `kDNSServiceErr_PolicyDenied` the moment they tap Don't), and the sweep only starts once
//  that question has an answer. A `.waiting` on the probe path is likewise examined rather
//  than assumed: the POSIX code underneath says whether the port is closed or the host is
//  unreachable, and each of those is reported differently.
//
//  A probe stops one step short of a full handshake: it sends CNXN and reads the reply (AUTH
//  token = adb, CNXN = adb that already trusts us). Nothing prompts the TV, because the
//  on-screen approval dialog only appears once a public key has been sent.
//

import Darwin
import Foundation
import Network

// MARK: - Results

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

/// Why a probe produced no device. The distinctions matter to the person holding the phone:
/// "the TV is awake and its port is closed" is a setting to change, "nothing answered" is a
/// network problem, and "permission refused" is a switch in Settings.
enum ProbeFailure: Sendable, Equatable {
    /// iOS is withholding local-network access.
    case denied
    /// The host is up and answered, but nothing listens on that port.
    case refused
    /// No route to the host — different subnet, or the phone is not on Wi-Fi.
    case unroutable
    /// A live socket answered, but it does not speak adb.
    case notADB
    /// Nothing connected: the address never finished a TCP handshake within the deadline. This
    /// is what a sleeping TV, a wrong address or a VPN carrying the subnet away looks like.
    case timedOut
    /// The connection was established and then said nothing — no frame, or a hang-up — before
    /// the deadline. The distinction from `timedOut` is the whole point: this iPhone does carry
    /// traffic to that host, so advice about VPNs and subnets would be wrong, and something that
    /// answers on the host's behalf (a router's ALG, a firewall accepting for a machine that is
    /// gone) produces exactly this shape.
    case silent
}

enum TVProbeOutcome: Sendable, Equatable {
    case found(TVProbeResult)
    case failed(ProbeFailure)
}

enum LocalNetworkAccess: Sendable, Equatable {
    case allowed
    case denied
    /// Neither confirmed nor refused within the window — older iOS, or no Bonjour reply.
    case unknown
}

/// Something on the network that calls itself a TV. Only a name and an address; whether it
/// speaks adb is settled by probing it.
struct BonjourSighting: Sendable, Hashable {
    let name: String
    let serviceType: String
    /// `nil` when the advertisement resolved to a name but never to an address.
    let host: String?
}

/// Why discovery cannot proceed at all. Aborting is the honest response: retrying a sweep
/// with no Wi-Fi, or with permission refused, only produces the same empty answer.
enum TVDiscoveryBlock: Sendable, Equatable {
    case noWiFi
    case localNetworkDenied

    var message: String {
        switch self {
        case .noWiFi:
            return "This iPhone is not on Wi-Fi. Join the TV's network and scan again."
        case .localNetworkDenied:
            return "Local Network access is off for TV Remote. Turn it on in Settings ▸ TV Remote ▸ Local Network."
        }
    }
}

/// Counts a sweep produces. Reported to the user because "found nothing" on its own is
/// indistinguishable from a broken scan.
struct ProbeTally: Sendable, Equatable {
    private(set) var checked = 0
    private(set) var refused = 0
    private(set) var unroutable = 0
    private(set) var notADB = 0
    private(set) var denied = 0
    private(set) var timedOut = 0
    private(set) var silent = 0

    mutating func record(_ outcome: TVProbeOutcome) {
        checked += 1
        switch outcome {
        case .found: break
        case .failed(.denied): denied += 1
        case .failed(.refused): refused += 1
        case .failed(.unroutable): unroutable += 1
        case .failed(.notADB): notADB += 1
        case .failed(.timedOut): timedOut += 1
        case .failed(.silent): silent += 1
        }
    }

    var allTimedOut: Bool { checked > 0 && timedOut == checked }
    var allUnroutable: Bool { checked > 0 && unroutable == checked }
}

struct ScanSummary: Sendable, Equatable {
    var subnet: String?
    /// What the Bonjour browse managed to establish about the local-network gate.
    var access: LocalNetworkAccess = .unknown
    /// How many advertisements answered, whether or not they resolved to an address.
    var services = 0
    var tally = ProbeTally()
    var found = 0

    /// One line for the activity log, ordered by what the user can *do* about it.
    ///
    /// A scan that covered the network and one that never connected must not read the same,
    /// and the actionable cause has to outrank the incidental one: on a network where a NAS
    /// happens to refuse port 5555, reporting that first would bury the permission problem
    /// that actually explains why the TV is missing.
    func describe() -> String {
        let network = subnet.map { "\($0).0/24" } ?? "the network"
        var text = "Scanned \(network): \(tally.checked) checked, \(found) adb"
        if services > 0 { text += ", \(services) Bonjour hit(s)" }

        if tally.denied > 0 {
            return text + " — Local Network permission is off, so nothing could connect."
                + " Turn it on in Settings ▸ TV Remote ▸ Local Network"
        }
        if tally.allUnroutable {
            return text + (access == .unknown
                ? " — nothing answered and Local Network access could not be confirmed."
                  + " Check Settings ▸ TV Remote ▸ Local Network."
                : " — no route to that subnet")
        }
        if tally.allTimedOut {
            // Every single probe ran out the clock. With permission confirmed that means the
            // TV is off or elsewhere; without it, iOS was probably still showing the alert.
            return text + (access == .allowed
                ? " — nothing answered at all. The TV may be off, or on another network."
                : " — nothing answered at all (if iOS just asked for Local Network access,"
                  + " allow it and scan again)")
        }
        if tally.refused > 0 {
            return text + ", \(tally.refused) host(s) up with port 5555 closed"
        }
        if tally.notADB > 0 {
            return text + ", \(tally.notADB) answered with something other than adb"
        }
        if tally.silent > 0 {
            return text + ", \(tally.silent) accepted the connection and said nothing"
        }
        return text
    }
}

enum TVDiscoveryEvent: Sendable {
    /// Progress worth showing, worded for a human.
    case note(String)
    case found(TVProbeResult)
    case progress(checked: Int, total: Int)
    /// Discovery cannot continue; the associated block explains why.
    case blocked(TVDiscoveryBlock)
    case finished(ScanSummary)
}

// MARK: - Discovery

enum TVDiscovery {
    static let adbPort: UInt16 = 5555

    /// Service types worth asking about. `_googlecast._tcp` is the useful one: every BRAVIA
    /// with Chromecast built in publishes it, and it carries the address we need. The
    /// Android TV remote service is included for newer sets that advertise it.
    ///
    /// These must also appear in `NSBonjourServices` in Info.plist — iOS refuses to browse a
    /// type that is not declared, and a *declared but empty* array refuses everything.
    static let serviceTypes = ["_googlecast._tcp", "_androidtvremote2._tcp"]

    /// `kDNSServiceErr_PolicyDenied` from `<dns_sd.h>`. Spelled as a number because the C
    /// constant only reaches Swift through the dnssd module, and this is the one value that
    /// distinguishes "the user said no" from "nothing out there".
    static let policyDeniedDNS = Int32(-65555)

    // MARK: Entry point

    /// Finds adb devices, yielding each one as it answers.
    ///
    /// Everything — permission check, Bonjour, sweep — happens inside the stream so the
    /// caller only has to consume events.
    ///
    /// - Parameters:
    ///   - permissionTimeout: how long iOS gets to answer the Local Network alert. It is a
    ///     modal prompt, so this has to cover a person reading it; the scan cannot sweep
    ///     before it is answered.
    ///   - collectTimeout: how long addresses keep being collected once permission is known.
    static func discover(
        port: UInt16 = adbPort,
        probeTimeout: TimeInterval = 1.2,
        concurrency: Int = 32,
        permissionTimeout: TimeInterval = 12,
        collectTimeout: TimeInterval = 1.5
    ) -> AsyncStream<TVDiscoveryEvent> {
        AsyncStream { continuation in
            let task = Task {
                await run(port: port,
                          probeTimeout: probeTimeout,
                          concurrency: concurrency,
                          permissionTimeout: permissionTimeout,
                          collectTimeout: collectTimeout,
                          emit: continuation)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func run(
        port: UInt16,
        probeTimeout: TimeInterval,
        concurrency: Int,
        permissionTimeout: TimeInterval,
        collectTimeout: TimeInterval,
        emit: AsyncStream<TVDiscoveryEvent>.Continuation
    ) async {
        var summary = ScanSummary()
        emit.yield(.note("Asking the TV's advertisements…"))

        // 1. Bonjour first. It both settles the permission question and, when the TV
        //    advertises anything, hands us its address without touching 254 sockets.
        let browse = await browse(types: serviceTypes,
                                  permissionTimeout: permissionTimeout,
                                  collectTimeout: collectTimeout,
                                  note: { text in emit.yield(.note(text)) })
        summary.access = browse.access
        summary.services = browse.sightings.count

        if browse.access == .denied {
            emit.yield(.blocked(.localNetworkDenied))
            emit.yield(.finished(summary))
            emit.finish()
            return
        }
        if browse.access == .unknown {
            emit.yield(.note("Could not confirm local-network access — trying anyway"))
        }

        // 2. Work out what to probe. A sighting counts even without an address to sweep:
        //    it came from mDNS, so it may be reachable across a subnet boundary.
        let seeds = browse.sightings.compactMap(\.host).filter { !$0.isEmpty }
        let prefix = localSubnetPrefix()
        summary.subnet = prefix
        let network = prefix.map { "\($0).0/24" } ?? "the network"

        var sweep: [String] = []
        if let prefix {
            sweep = (1 ... 254)
                .map { "\(prefix).\($0)" }
                .filter { !seeds.contains($0) }
            sweep.shuffle()   // do not make the router answer in the same order every sweep
        } else if seeds.isEmpty {
            emit.yield(.blocked(.noWiFi))
            emit.yield(.finished(summary))
            emit.finish()
            return
        }

        let total = seeds.count + sweep.count

        // 3. Probe what Bonjour found before the sweep. If the TV answers here the scan is
        //    over — no reason to wake every other host on the network.
        if !seeds.isEmpty {
            let (results, tally) = await probeAll(hosts: seeds, port: port,
                                                  timeout: probeTimeout, concurrency: concurrency,
                                                  base: 0, total: total, emit: emit)
            summary.tally = tally
            summary.found += results.count
            if !results.isEmpty || sweep.isEmpty {
                emit.yield(.finished(summary))
                emit.finish()
                return
            }
            emit.yield(.note("Nothing spoke adb on the Bonjour addresses — sweeping \(network)"))
        }

        // 4. The sweep. Hosts already probed above are excluded so nothing is asked twice.
        let (results, tally) = await probeAll(hosts: sweep, port: port,
                                              timeout: probeTimeout, concurrency: concurrency,
                                              base: seeds.count, total: total, emit: emit)
        summary.tally = tally.merged(with: summary.tally)
        summary.found += results.count

        emit.yield(.finished(summary))
        emit.finish()
    }

    // MARK: Sweeping

    /// Probes `hosts` with a sliding window of ~`concurrency` sockets in flight, yielding each
    /// hit and a progress event per completion.
    ///
    /// `base`/`total` are the numbers already probed and the number this scan will probe in
    /// all, so the caller's progress line counts up across batches instead of restarting.
    private static func probeAll(
        hosts: [String],
        port: UInt16,
        timeout: TimeInterval,
        concurrency: Int,
        base: Int,
        total: Int,
        emit: AsyncStream<TVDiscoveryEvent>.Continuation
    ) async -> ([TVProbeResult], ProbeTally) {
        guard !hosts.isEmpty else { return ([], ProbeTally()) }
        var tally = ProbeTally()
        var results: [TVProbeResult] = []
        var remaining = hosts.makeIterator()

        await withTaskGroup(of: TVProbeOutcome.self) { group in
            for _ in 0 ..< max(1, min(concurrency, hosts.count)) {
                guard let host = remaining.next() else { break }
                group.addTask { await probe(host: host, port: port, timeout: timeout) }
            }
            while let outcome = await group.next() {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                tally.record(outcome)
                if case .found(let result) = outcome {
                    results.append(result)
                    emit.yield(.found(result))
                }
                emit.yield(.progress(checked: base + tally.checked, total: total))
                guard let host = remaining.next() else { continue }
                group.addTask { await probe(host: host, port: port, timeout: timeout) }
            }
        }
        return (results, tally)
    }

    // MARK: Local network + Bonjour

    /// Browses the TV's advertisements, and settles the local-network question first.
    ///
    /// The browse *is* the permission probe: an app that has been refused gets
    /// `kDNSServiceErr_PolicyDenied` within milliseconds, an app that was just granted
    /// reaches `.ready` the moment the alert is answered, and the alert stays on screen
    /// otherwise. Sweeping before this returns is what made the first scan of a fresh
    /// install fail on every host.
    static func browse(
        types: [String],
        permissionTimeout: TimeInterval,
        collectTimeout: TimeInterval,
        note: @escaping @Sendable (String) -> Void
    ) async -> (access: LocalNetworkAccess, sightings: [BonjourSighting]) {
        let session = BrowseSession(types: types,
                                    permissionTimeout: permissionTimeout,
                                    collectTimeout: collectTimeout,
                                    note: note)
        let result = await session.run()
        return (result.access, result.sightings)
    }

    // MARK: Single probe

    static func probe(host: String, port: UInt16 = adbPort, timeout: TimeInterval = 1.2) async -> TVProbeOutcome {
        guard !host.isEmpty, let endpointPort = NWEndpoint.Port(rawValue: port) else {
            return .failed(.unroutable)
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        // No `connectionTimeout`: the session's own deadline bounds the probe, and a shorter
        // stack-level timeout would give up before it and report a timeout that never ran.
        let connection = NWConnection(host: NWEndpoint.Host(host),
                                      port: endpointPort,
                                      using: NWParameters(tls: nil, tcp: tcp))
        return await ProbeSession(connection: connection, host: host, port: port, timeout: timeout).run()
    }

    // MARK: Interface address

    /// The /24 the phone is on, e.g. `192.168.1`.
    ///
    /// `en0` wins when present because it is Wi-Fi on iOS, and Wi-Fi is the only interface
    /// that reaches a TV on the same network. Anything else is a fallback for the odd case
    /// where Wi-Fi is bridged under another name — but never cellular or a VPN, whose
    /// addresses look local and are not: sweeping either produces 254 timeouts and a story
    /// about the TV being off.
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

            let name = String(cString: interface.pointee.ifa_name)
            guard isLANInterface(name) else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let size = socklen_t(address.pointee.sa_len)
            guard getnameinfo(address, size, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
            else { continue }

            guard let prefix = subnetPrefix(ofAddress: String(cString: host)) else { continue }
            if name == "en0" { return prefix }
            best = best ?? prefix
        }
        return best
    }

    /// Whether an interface can reach a device on the local network.
    ///
    /// The excluded names are the ones whose addresses are private-looking but not local:
    /// `pdp_ip*` is cellular (a carrier NAT `10.x`), `utun*` and `ipsec*` are VPN tunnels, and
    /// `awdl*`/`llw*` are peer-to-peer radios that appear and vanish. Unknown names are
    /// allowed, because a false negative here means "no Wi-Fi" on a phone that has it.
    static func isLANInterface(_ name: String) -> Bool {
        let excluded = ["pdp_ip", "utun", "ipsec", "awdl", "llw", "gif", "stf", "lo"]
        return !excluded.contains { name.hasPrefix($0) }
    }

    /// `192.168.1.25` → `192.168.1`; anything that is not a dotted IPv4 quad → `nil`.
    static func subnetPrefix(ofAddress address: String) -> String? {
        let octets = address.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return nil }
        guard octets.allSatisfy({ UInt8($0) != nil }) else { return nil }
        return octets.prefix(3).joined(separator: ".")
    }

    // MARK: Failure classification

    /// Maps a POSIX code onto a probe failure, or `nil` when the condition is transient and
    /// worth waiting out.
    ///
    /// `ECONNREFUSED` is not an error here: a refuse means a host answered, so it is proof the
    /// host is up and the port is closed — the single most useful thing a scan can report.
    static func classify(posixCode: Int32) -> ProbeFailure? {
        switch posixCode {
        case EACCES, EPERM:
            return .denied
        case ECONNREFUSED:
            return .refused
        case EHOSTUNREACH, ENETUNREACH, EHOSTDOWN, ENETDOWN, EADDRNOTAVAIL:
            return .unroutable
        default:
            return nil
        }
    }

    static func classify(dnsCode: Int32) -> ProbeFailure? {
        dnsCode == policyDeniedDNS ? .denied : nil
    }

    static func classify(_ error: NWError) -> ProbeFailure? {
        switch error {
        case .posix(let code):
            return classify(posixCode: code.rawValue)
        case .dns(let code):
            return classify(dnsCode: code)
        case .tls:
            return nil
        @unknown default:
            return nil
        }
    }
}

// MARK: - Probe session

/// One in-flight probe. Every callback runs on the private serial queue, so the mutable state
/// below needs no locking; `settle` is the single place that resumes the continuation.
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

    private var outcome: TVProbeOutcome?
    private var continuation: CheckedContinuation<TVProbeOutcome, Never>?
    private var buffer = Data()
    /// Whether the TCP handshake finished, which is the only thing separating "this address is
    /// not there" from "this address took the connection and then went quiet".
    private var connected = false

    init(connection: NWConnection, host: String, port: UInt16, timeout: TimeInterval) {
        self.connection = connection
        self.host = host
        self.port = port
        self.timeout = timeout
    }

    func run() async -> TVProbeOutcome {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<TVProbeOutcome, Never>) in
                queue.async {
                    // A cancellation can land before this block runs. `settle` has then already
                    // stored the outcome, so answer with it instead of installing a
                    // continuation that nothing would ever resume — which would hang the
                    // caller's task group and leave a scan that never finishes.
                    if let outcome = self.outcome {
                        continuation.resume(returning: outcome)
                        return
                    }
                    self.continuation = continuation
                    self.start()
                }
            }
        } onCancel: {
            queue.async { self.settle(.failed(self.failureBeforeAnswer())) }
        }
    }

    private func start() {
        connection.stateUpdateHandler = { [weak self] state in
            self?.handle(state)
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.settle(.failed(self?.failureBeforeAnswer() ?? .timedOut))
        }
    }

    /// Which failure to report when the probe ends without a usable answer. Asked at the moment
    /// of settling rather than decided up front, because the answer changes as soon as the
    /// handshake completes.
    private func failureBeforeAnswer() -> ProbeFailure {
        connected ? .silent : .timedOut
    }

    private func handle(_ state: NWConnection.State) {
        switch state {
        case .ready:
            connected = true
            sendConnect()
        case .waiting(let error):
            // The important case in this whole file. iOS parks every connection here until
            // the local-network alert is answered, and it also parks a connection whose port
            // refused it (the stack keeps retrying). Both look identical from the state
            // alone, so the error decides: a permanent condition ends the probe, a transient
            // one waits for the deadline.
            if let failure = TVDiscovery.classify(error) {
                settle(.failed(failure))
            }
        case .failed(let error):
            settle(.failed(TVDiscovery.classify(error) ?? failureBeforeAnswer()))
        case .cancelled:
            settle(.failed(failureBeforeAnswer()))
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
            if let error {
                self.settle(.failed(TVDiscovery.classify(error) ?? self.failureBeforeAnswer()))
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
                self.settle(.found(result))
            case .notADB:
                self.settle(.failed(.notADB))
            case .incomplete:
                if error != nil || isComplete {
                    // The host hung up instead of answering the handshake. It accepted the
                    // connection, so this is silence rather than absence.
                    self.settle(.failed(.silent))
                } else {
                    self.receive()
                }
            }
        }
    }

    /// Reads one adb message out of the accumulated bytes. Anything that is not a valid adb
    /// frame (magic is the one's complement of the command) is some other service.
    private func observe() -> Observation {
        guard buffer.count >= ADBMessage.headerSize else { return .incomplete }
        let rawCommand = buffer.uint32LE(at: 0)
        guard let command = ADBCommand(rawValue: rawCommand),
              buffer.uint32LE(at: 20) == rawCommand ^ 0xFFFF_FFFF else { return .notADB }

        let length = Int(buffer.uint32LE(at: 12))
        guard length <= 1 << 20 else { return .notADB }
        guard buffer.count >= ADBMessage.headerSize + length else { return .incomplete }

        let payload = Data(buffer.suffix(length))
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

    private func settle(_ outcome: TVProbeOutcome) {
        guard self.outcome == nil else { return }
        self.outcome = outcome
        continuation?.resume(returning: outcome)
        continuation = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
    }
}

// MARK: - Bonjour session

/// Browses a set of service types, resolves each hit to an address, and reports whether iOS
/// granted local-network access.
///
/// The two timeouts split the browse into the two questions it answers. `permissionTimeout`
/// covers "is the user going to answer the alert?" — nothing can proceed until then, so it is
/// generous. `collectTimeout` covers "has every advertisement had time to resolve?" — that is
/// bounded by mDNS latency, so it is short and only starts once permission is known.
private final class BrowseSession: @unchecked Sendable {
    struct Result: Sendable {
        var access: LocalNetworkAccess
        var sightings: [BonjourSighting]
    }

    private let types: [String]
    private let permissionTimeout: TimeInterval
    private let collectTimeout: TimeInterval
    private let note: @Sendable (String) -> Void
    private let queue = DispatchQueue(label: "dev.pi.tvremote.browse", qos: .utility)

    private var browsers: [NWBrowser] = []
    private var resolvers: [NWConnection] = []
    private var sightings: [String: BonjourSighting] = [:]
    private var access: LocalNetworkAccess?
    private var collecting = false
    private var result: Result?
    private var continuation: CheckedContinuation<Result, Never>?

    init(types: [String],
         permissionTimeout: TimeInterval,
         collectTimeout: TimeInterval,
         note: @escaping @Sendable (String) -> Void) {
        self.types = types
        self.permissionTimeout = permissionTimeout
        self.collectTimeout = collectTimeout
        self.note = note
    }

    func run() async -> Result {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result, Never>) in
                queue.async {
                    if let result = self.result {
                        continuation.resume(returning: result)
                        return
                    }
                    self.continuation = continuation
                    self.start()
                }
            }
        } onCancel: {
            queue.async { self.finish() }
        }
    }

    private func start() {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true

        for type in types {
            let browser = NWBrowser(for: .bonjour(type: type, domain: nil), using: parameters)
            browser.stateUpdateHandler = { [weak self] state in
                self?.handle(state)
            }
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                for result in results {
                    self?.resolve(result.endpoint, type: type)
                }
            }
            browsers.append(browser)
            browser.start(queue: queue)
        }

        // If the browser has not reached `.ready` a second in, the alert is on screen and the
        // user is about to look at a spinner. Say what is being waited for.
        queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.result == nil, self.access == nil else { return }
            self.note("Waiting for Local Network permission — answer the alert on screen")
        }

        // Hard ceiling. Only reached when the alert is never answered, or when a browser
        // neither becomes ready nor is refused.
        queue.asyncAfter(deadline: .now() + permissionTimeout + collectTimeout) { [weak self] in
            self?.finish()
        }
    }

    private func handle(_ state: NWBrowser.State) {
        switch state {
        case .ready:
            // A browser that reached `.ready` is proof of permission — and on a fresh install
            // this is the moment the user tapped Allow, so the sweep may start shortly.
            if access != .denied { access = .allowed }
            if !collecting {
                collecting = true
                queue.asyncAfter(deadline: .now() + collectTimeout) { [weak self] in
                    self?.finish()
                }
            }
        case .waiting(let error), .failed(let error):
            if TVDiscovery.classify(error) == .denied {
                access = .denied
                finish()   // no point browsing or sweeping after a refusal
            }
        case .cancelled:
            break
        default:
            break
        }
    }

    /// Resolves a service endpoint to an address by connecting to it: Network.framework
    /// reports the resolved peer on `currentPath` once the connection is ready.
    private func resolve(_ endpoint: NWEndpoint, type: String) {
        guard case .service(let name, _, _, _) = endpoint else { return }
        let key = "\(type)|\(name)"
        guard sightings[key] == nil else { return }
        sightings[key] = BonjourSighting(name: name, serviceType: type, host: nil)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let connection = NWConnection(to: endpoint, using: NWParameters(tls: nil, tcp: tcp))
        resolvers.append(connection)

        // `connection` is captured weakly as well: the handler is stored on the connection,
        // so a strong capture there would keep the pair alive past `finish()`.
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:
                if let host = Self.host(of: connection.currentPath?.remoteEndpoint) {
                    self.sightings[key] = BonjourSighting(name: name, serviceType: type, host: host)
                    self.note("Bonjour: \(name) at \(host)")
                } else {
                    self.note("Bonjour: \(name) — no IPv4 address")
                }
                Self.close(connection)
            case .failed:
                // `.waiting` is *not* an error here: it is where a `.service` endpoint sits
                // while its name is still being resolved. Only a failure is final.
                Self.close(connection)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private static func close(_ connection: NWConnection) {
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    /// Pulls a dotted IPv4 out of a resolved endpoint.
    ///
    /// Once the connection is ready Network.framework reports the *resolved* peer on
    /// `currentPath`, which is the only way to turn a `.service` endpoint into an address.
    /// Anything that is not an IPv4 quad — an IPv6 address, an unresolved name — is dropped
    /// rather than guessed at: `subnetPrefix` is the validator, and the sweep is the fallback.
    private static func host(of endpoint: NWEndpoint?) -> String? {
        guard case .hostPort(let resolved, _)? = endpoint else { return nil }
        var text = "\(resolved)"
        // Depending on the SDK, an `NWEndpoint.Host` prints either as the bare address or as
        // the enum-shaped "ipv4(192.168.1.25)". Stripping a wrapper costs nothing and keeps
        // the fast path working either way.
        if let open = text.firstIndex(of: "("), text.hasSuffix(")") {
            let inner = text[text.index(after: open) ..< text.index(before: text.endIndex)]
            if !inner.isEmpty { text = String(inner) }
        }
        return TVDiscovery.subnetPrefix(ofAddress: text) != nil ? text : nil
    }

    /// The single exit. Stores the result first so `run()` can answer from it if a
    /// cancellation beat the continuation into place, then tears everything down.
    private func finish() {
        guard result == nil else { return }
        let found = sightings.values.sorted { $0.name < $1.name }
        let outcome = Result(access: access ?? .unknown, sightings: found)
        result = outcome

        browsers.forEach { $0.cancel() }
        browsers.removeAll()
        resolvers.forEach(Self.close)
        resolvers.removeAll()

        continuation?.resume(returning: outcome)
        continuation = nil
    }
}

// MARK: - Tally merging

extension ProbeTally {
    /// Adds two tallies. `probeAll` returns one per batch, and the batches (Bonjour seeds,
    /// then the sweep) have to read as a single scan in the summary.
    func merged(with other: ProbeTally) -> ProbeTally {
        var total = self
        total.checked += other.checked
        total.refused += other.refused
        total.unroutable += other.unroutable
        total.notADB += other.notADB
        total.denied += other.denied
        total.timedOut += other.timedOut
        total.silent += other.silent
        return total
    }
}
