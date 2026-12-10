//
//  TVWake.swift
//  TVRemote
//
//  Waking a sleeping BRAVIA over the network (Wake-on-LAN). The adb keypress that wakes an
//  already-running TV (`KEYCODE_WAKEUP`) is useless when adbd itself is down, which is
//  exactly the state discovery scans into — so the scan wakes the TV by packet first and
//  polls until adbd answers. This needs *Remote start* enabled on the TV
//  (Settings ▸ Network ▸ Remote start) and the phone on the same LAN; nothing here can
//  wake a TV whose network stack is fully off.
//

import Foundation

enum WakeOnLan {

    /// The MAC of the BRAVIA this app was built for (see README). Used only until a
    /// successful connection teaches the app the real address of whatever TV it is
    /// pointed at, so the field is never blank on a first run.
    static let firstRunDefault = "18:4f:32:9b:5b:df"

    /// Parses a MAC address in any common spelling — `18:4f:32:9b:5b:df`,
    /// `18-4F-32-9B-5B-DF`, dotted or bare hex — into its six bytes. Strict on purpose:
    /// after separators are removed the whole string must be exactly twelve hex digits,
    /// so shell output that merely *contains* a MAC does not parse by accident.
    static func parse(_ text: String) -> [UInt8]? {
        let digits = text.filter { !$0.isWhitespace && $0 != ":" && $0 != "-" && $0 != "." }
        guard digits.count == 12, digits.allSatisfy({ $0.isHexDigit }) else { return nil }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(6)
        var index = digits.startIndex
        while index < digits.endIndex {
            let next = digits.index(index, offsetBy: 2)
            guard let byte = UInt8(digits[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes.count == 6 ? bytes : nil
    }

    /// `18:4f:32:9b:5b:df` — the canonical spelling shown in the field and the log.
    static func format(_ mac: [UInt8]) -> String {
        guard mac.count == 6 else { return "" }
        return mac.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    /// The 102-byte magic packet: six 0xFF bytes, then the MAC repeated sixteen times.
    static func magicPacket(for mac: [UInt8]) -> Data {
        guard mac.count == 6 else { return Data() }
        var packet = Data(repeating: 0xFF, count: 6)
        for _ in 0..<16 {
            packet.append(contentsOf: mac)
        }
        return packet
    }

    /// Broadcasts the magic packet: to `255.255.255.255` and, when the local subnet is
    /// known, to that subnet's broadcast address too, on both the standard ports (9 and
    /// 7 — TVs are inconsistent about which one the standby NIC listens on). Fire-and-
    /// forget: a UDP send succeeding says nothing about the TV, only that the phone got
    /// the packet onto the wire. Returns true if at least one send went out.
    static func send(mac: [UInt8], subnetPrefix: String?) -> Bool {
        let packet = magicPacket(for: mac)
        guard packet.count == 102 else { return false }

        let fd = socket(AF_INET, Int32(SOCK_DGRAM), IPPROTO_UDP)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var broadcast: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &broadcast,
                   socklen_t(MemoryLayout<Int32>.size))

        var targets = ["255.255.255.255"]
        if let subnetPrefix {
            targets.append("\(subnetPrefix).255")
        }

        var sentAny = false
        for host in targets {
            for port in [UInt16(9), UInt16(7)] {
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = in_port_t(port).bigEndian
                address.sin_addr = in_addr(s_addr: inet_addr(host))

                let delivered = packet.withUnsafeBytes { raw -> Bool in
                    let result = withUnsafePointer(to: &address) { pointer in
                        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            sendto(fd, raw.baseAddress, raw.count, 0, sa,
                                   socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                    return result == raw.count
                }
                sentAny = sentAny || delivered
            }
        }
        return sentAny
    }
}
