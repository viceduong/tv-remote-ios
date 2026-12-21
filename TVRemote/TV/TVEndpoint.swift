//
//  TVEndpoint.swift
//  TVRemote
//
//  Where the TV is, and which doors to knock on.
//
//  On the home network the three ports are the protocol's own — 6466 for the remote session,
//  6467 for pairing, 5555 for adb — and nothing ever needs to say so. Reaching the same TV from
//  the internet puts a router, a tunnel or a TCP proxy in between, and that middlebox is free to
//  forward those ports to different numbers on the way in. So the address is a host *and* three
//  ports, the address field accepts `host:port` the way every other app does, and the sheet can
//  carry the other two ports when a forward does not land on the same number.
//
//  This type owns the parsing and the one judgement the rest of the app needs about a host —
//  whether it is on this phone's own network — so that "wake the TV's Wi-Fi" advice is not handed
//  to somebody dialling a public name, and a probe against a home uplink gets a wider deadline
//  than one against the TV next door.
//

import Foundation

struct TVEndpoint: Equatable, Sendable {
    var host: String
    var remotePort: UInt16
    var pairPort: UInt16
    var adbPort: UInt16

    /// The remote session: keys, volume, power, app links.
    static let defaultRemotePort: UInt16 = 6466
    /// Pairing, and the port that proves the TV is up when the remote port refuses.
    static let defaultPairPort: UInt16 = 6467
    /// The adb shell, opened only when a command needs one.
    static let defaultADBPort: UInt16 = 5555

    /// Where a fresh install points. The TV is reachable at its LAN address and through this
    /// name; the name is the one that works from anywhere, so it is the one written down first.
    static let defaultHost = "tv.2031.lol"

    init(host: String,
         remotePort: UInt16 = TVEndpoint.defaultRemotePort,
         pairPort: UInt16 = TVEndpoint.defaultPairPort,
         adbPort: UInt16 = TVEndpoint.defaultADBPort) {
        self.host = host
        self.remotePort = remotePort
        self.pairPort = pairPort
        self.adbPort = adbPort
    }

    /// `host:remotePort`, for the activity log and the failure report.
    var display: String { "\(host):\(remotePort)" }

    // MARK: - Parsing

    /// Reads what the user typed into an address.
    ///
    /// Accepted: `192.168.1.25`, `tv.2031.lol`, `tv.2031.lol:16466`, `[fe80::1]:6466`, and the
    /// same with a scheme or a trailing slash, which are ignored because raw TCP is the only
    /// transport there is. The port in the text, when there is one, is the remote session's; the
    /// other two keep whatever `fallback` already holds, because there is no way to type three
    /// ports into one field and no honest guess about where a forward put the others.
    ///
    /// Returns nil for anything that is not an address, so the caller can say so rather than
    /// dialling something absurd.
    static func parse(_ text: String, keeping fallback: TVEndpoint? = nil) -> TVEndpoint? {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }
        if let scheme = body.range(of: "://") {
            body = String(body[scheme.upperBound...])
        }
        if let slash = body.firstIndex(of: "/") {
            body = String(body[..<slash])
        }
        guard !body.isEmpty else { return nil }

        var host = body
        var port: UInt16?
        if body.hasPrefix("[") {
            guard let close = body.firstIndex(of: "]") else { return nil }
            host = String(body[body.index(after: body.startIndex)..<close])
            let rest = body[body.index(after: close)...]
            if rest.hasPrefix(":") {
                guard let parsed = portNumber(String(rest.dropFirst())) else { return nil }
                port = parsed
            } else if !rest.isEmpty {
                return nil
            }
        } else if body.filter({ $0 == ":" }).count == 1, let colon = body.lastIndex(of: ":") {
            host = String(body[..<colon])
            guard let parsed = portNumber(String(body[body.index(after: colon)...])) else { return nil }
            port = parsed
        }

        guard !host.isEmpty, !host.contains(where: \.isWhitespace) else { return nil }
        return TVEndpoint(host: host,
                          remotePort: port ?? fallback?.remotePort ?? defaultRemotePort,
                          pairPort: fallback?.pairPort ?? defaultPairPort,
                          adbPort: fallback?.adbPort ?? defaultADBPort)
    }

    /// A port has to be a number a socket can bind, so zero and anything past 65535 is a typo
    /// rather than a port.
    static func port(from text: String) -> UInt16? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        guard let value = UInt16(trimmed), value > 0 else { return nil }
        return value
    }

    private static func portNumber(_ text: String) -> UInt16? { port(from: text) }

    // MARK: - Locality

    /// Whether this host is on the phone's own network rather than out on the internet.
    ///
    /// Decided from the name alone — no DNS, no reachability — because the answer is only ever
    /// used to pick wording and a probe deadline, and both have to be settled before anything is
    /// dialled. A name with a dot in it that is not a private address is the internet: that is
    /// what `tv.2031.lol` is, and it is why the failure text for it must not tell anybody to
    /// wake the TV's Wi-Fi.
    var isLocal: Bool {
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !name.isEmpty else { return false }
        if name == "localhost" { return true }
        if let octets = Self.octets(of: name) { return Self.isLocalAddress(octets) }
        if name.contains(":") { return name == "::1" || name.hasPrefix("fe80:") }
        if [".local", ".lan", ".home", ".internal", ".localdomain"].contains(where: name.hasSuffix) {
            return true
        }
        // A router's DHCP name ("bravia") has no dot; a public name always has one.
        return !name.contains(".")
    }

    /// Dotted quad → its four numbers, or nil for anything else. Strict on purpose: `1.2.3` and
    /// `1.2.3.4.5` are not addresses, and `parse` accepts them as hostnames because DNS does.
    static func octets(of address: String) -> [Int]? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(part), value >= 0, value <= 255 else { return nil }
            numbers.append(value)
        }
        return numbers
    }

    /// RFC 1918, link-local, loopback, and the carrier-grade NAT range Tailscale and WireGuard
    /// hand out. All of them mean "the phone can already reach this without the internet".
    static func isLocalAddress(_ octets: [Int]) -> Bool {
        guard octets.count == 4 else { return false }
        let (a, b) = (octets[0], octets[1])
        switch a {
        case 10, 127: return true
        case 172: return (16 ... 31).contains(b)
        case 192: return b == 168
        case 169: return b == 254
        case 100: return (64 ... 127).contains(b)
        default: return false
        }
    }
}
