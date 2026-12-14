//
//  ADBProtocol.swift
//  TVRemote
//
//  Wire format of the adb transport protocol (AOSP packages/modules/adb/protocol.txt).
//
//  Every message is a 24-byte little-endian header followed by `dataLength` payload
//  bytes. The protocol is plaintext on port 5555 (the TLS flavour, STLS, is only used
//  by wireless debugging on Android 11+, which this TV does not have).
//

import Foundation

/// 32-bit command identifiers. Values are the ASCII names read as little-endian words,
/// which is why "CNXN" is `0x4E584E43` and not `0x434E584E`.
enum ADBCommand: UInt32, Sendable {
    case sync = 0x434E_5953       // "SYNC"
    case connect = 0x4E58_4E43    // "CNXN"
    case open = 0x4E45_504F       // "OPEN"
    case okay = 0x5941_4B4F       // "OKAY"
    case close = 0x4553_4C43      // "CLSE"
    case write = 0x4554_5257      // "WRTE"
    case auth = 0x4854_5541       // "AUTH"
    case startTLS = 0x534C_5453   // "STLS"
}

/// `arg0` of an AUTH message.
enum ADBAuthType: UInt32, Sendable {
    case token = 1        // device -> host: "prove you may connect", 20-byte challenge
    case signature = 2    // host -> device: PKCS#1 v1.5 SHA-1 signature of the token
    case rsaPublicKey = 3 // host -> device: base64 Android public key, asks the TV to prompt
}

struct ADBMessage: Sendable {
    /// Protocol version announced in CNXN. `0x01000001` is what every adb since 2014 sends
    /// and is accepted by Android 7 adbd.
    static let version: UInt32 = 0x0100_0001
    /// Payload ceiling we advertise. adbd on this TV (Android 7) predates the 1 MiB window,
    /// so stay at the historic 4096: it is always accepted and the shell/sync services never
    /// need more.
    static let maxPayload: UInt32 = 4096
    static let headerSize = 24

    var command: ADBCommand
    var arg0: UInt32 = 0
    var arg1: UInt32 = 0
    var payload: Data = Data()

    /// The header's last field is the one's complement of the command; a mismatch means the
    /// stream is out of sync.
    var magic: UInt32 { command.rawValue ^ 0xFFFF_FFFF }

    /// adb's checksum is an unsigned 32-bit wrapping sum of the payload bytes (not a CRC).
    var checksum: UInt32 {
        payload.reduce(into: UInt32(0)) { $0 &+= UInt32($1) }
    }

    func encoded() -> Data {
        var out = Data(capacity: Self.headerSize + payload.count)
        out.appendLittleEndian(command.rawValue)
        out.appendLittleEndian(arg0)
        out.appendLittleEndian(arg1)
        out.appendLittleEndian(UInt32(payload.count))
        out.appendLittleEndian(checksum)
        out.appendLittleEndian(magic)
        out.append(payload)
        return out
    }

    static func decode(header: Data, payload: Data) throws -> ADBMessage {
        guard header.count == headerSize else {
            throw ADBError.protocolViolation("short header (\(header.count) bytes)")
        }
        guard let command = ADBCommand(rawValue: header.uint32LE(at: 0)) else {
            throw ADBError.protocolViolation(
                String(format: "unknown command 0x%08X", header.uint32LE(at: 0)))
        }
        let message = ADBMessage(command: command,
                                 arg0: header.uint32LE(at: 4),
                                 arg1: header.uint32LE(at: 8),
                                 payload: payload)
        guard header.uint32LE(at: 20) == message.magic else {
            throw ADBError.protocolViolation("bad magic for \(command)")
        }
        return message
    }
}

/// The two stream ids a message carries, read from *this* side of the wire.
///
/// protocol.txt is explicit about direction: "The identifiers 'local-id' and 'remote-id' are
/// always relative to the *sender* of the message, so for a receiver, the meanings are
/// effectively reversed." So a frame the TV sends — READY, WRITE, CLOSE — names the TV's own
/// stream in `arg0` and ours in `arg1`, while the frame we answer with names ours in `arg0`
/// and the TV's in `arg1`.
///
/// Getting this backwards does not fail loudly. Both sides number their streams from 1 in
/// separate counters, so a swapped id still looks plausible — it just addresses whatever
/// stream happens to hold that number, or nothing at all, and the TV goes quiet.
struct StreamIDs: Equatable, Sendable {
    /// Our id for the stream: the key `requests` is filed under.
    let local: UInt32
    /// The TV's id for the same stream: what our messages must name.
    let remote: UInt32

    /// Reads the ids out of a message the TV sent, whose own numbering comes first.
    init(fromDevice message: ADBMessage) {
        local = message.arg1
        remote = message.arg0
    }

    init(local: UInt32, remote: UInt32) {
        self.local = local
        self.remote = remote
    }
}

extension Data {
    mutating func appendLittleEndian(_ value: UInt32) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    /// Little-endian u32 at `offset`, relative to the start of the receiver's own indices.
    func uint32LE(at offset: Int) -> UInt32 {
        let base = startIndex + offset
        return UInt32(self[base])
            | UInt32(self[base + 1]) << 8
            | UInt32(self[base + 2]) << 16
            | UInt32(self[base + 3]) << 24
    }

    /// NUL-terminated UTF-8, the form every adb service name and channel payload uses.
    static func adbString(_ text: String) -> Data {
        var data = Data(text.utf8)
        data.append(0)
        return data
    }
}
