//
//  PairingMessage.swift
//  TVRemote
//
//  The pairing protocol (`polo.proto`) and the secret that proves the code on the TV's screen.
//
//  Pairing happens on port 6467 and is a strict call-and-response: the TV waits for each of
//  our messages and gives up after ten seconds, so the order below is not a suggestion. The
//  code the TV shows is six hex characters; the client proves it by hashing its own RSA
//  numbers, the TV's RSA numbers and the two bytes the last four characters name, then checking
//  that the digest's first byte equals the code's first two characters. Getting that check right
//  matters: a wrong code is refused by the TV and counts as a failed attempt, and the TV
//  starts delaying pairing connections after the fifth.
//
//  The TV's RSA numbers exist only in its TLS server certificate, which is why pairing needs
//  the peer certificate (X509.swift) before it can hash anything.
//

import CryptoKit
import Foundation

/// A six-hex-character code as shown on the TV, validated once so that neither the UI nor the
/// secret can disagree about what a usable code is.
struct PairingCode: Equatable {
    /// Uppercase, six characters, no separators.
    let text: String

    init?(_ input: String) {
        let trimmed = input
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
            .filter { !$0.isWhitespace && $0 != "-" }
        guard trimmed.count == 6, trimmed.allSatisfy(\.isHexDigit) else { return nil }
        text = trimmed
    }

    /// The two characters the digest's first byte has to equal.
    var checkByte: UInt8? { UInt8(text.prefix(2), radix: 16) }

    /// The two bytes the last four characters name — the code's value, not the characters that
    /// spell it. The reference client hashes `bytes.fromhex(code[2:])`, so `34AB` contributes
    /// `0x34 0xAB`; hashing the four ASCII characters instead yields a digest the TV refuses,
    /// and the local check rejects the code before it is ever sent.
    var tail: Data {
        let scalars = Array(text.unicodeScalars.dropFirst(2))
        var bytes = [UInt8]()
        bytes.reserveCapacity(scalars.count / 2)
        var index = 0
        while index + 1 < scalars.count {
            let pair = String(scalars[index]) + String(scalars[index + 1])
            bytes.append(UInt8(pair, radix: 16) ?? 0)
            index += 2
        }
        return Data(bytes)
    }
}

/// The numbers an RSA public key is: a big-endian modulus and an exponent.
struct RSANumbers: Equatable {
    /// Big-endian, as stored in a certificate and in `SecKeyCopyExternalRepresentation`.
    let modulus: Data
    let exponent: UInt32

    init(modulus: Data, exponent: UInt32) {
        self.modulus = modulus
        self.exponent = exponent
    }

    /// Big-endian without leading zero bytes, which is what the reference client hashes:
    /// `int.to_bytes` writes the integer, not the DER field.
    var minimalModulus: Data { Self.minimal(modulus) }

    var minimalExponent: Data { Self.minimal(exponent) }

    static func minimal(_ value: UInt32) -> Data {
        var big = value.bigEndian
        return withUnsafeBytes(of: &big) { raw in
            Data(raw.drop { $0 == 0 })
        }
    }

    static func minimal(_ bytes: Data) -> Data {
        Data(bytes.drop { $0 == 0 })
    }
}

enum PairingError: LocalizedError, Equatable {
    case badCode
    case codeMismatch
    case deviceStatus(Int32)
    case unexpected(String)

    var errorDescription: String? {
        switch self {
        case .badCode:
            return "The pairing code is not six hex characters."
        case .codeMismatch:
            return "That code did not match the TV's. Check the six characters on the TV and try again."
        case .deviceStatus(let status):
            return "The TV refused pairing (status \(status))"
        case .unexpected(let detail):
            return "Unexpected pairing message: \(detail)"
        }
    }
}

enum PairingMessage {
    /// The only protocol version the TV accepts in a pairing message.
    static let protocolVersion: Int32 = 2

    enum Field {
        static let protocolVersion: UInt32 = 1
        static let status: UInt32 = 2
        static let request: UInt32 = 10
        static let requestAck: UInt32 = 11
        static let options: UInt32 = 20
        static let configuration: UInt32 = 30
        static let configurationAck: UInt32 = 31
        static let secret: UInt32 = 40
        static let secretAck: UInt32 = 41
    }

    enum Status: Int32 {
        case ok = 200
        case error = 400
        case badConfiguration = 401
        case badSecret = 402
    }

    /// 1 in, 2 out. This app only ever pairs as an input device, which is what a remote is.
    enum Role: Int32 {
        case input = 1
    }

    enum EncodingType: Int32 {
        case hexadecimal = 3
    }

    static let symbolCount: Int32 = 6

    // MARK: - Outgoing

    static func request(serviceName: String, clientName: String) -> Data {
        var body = ProtoWriter()
        body.string(1, serviceName)
        body.string(2, clientName)
        return envelope(Field.request, body)
    }

    /// Hex, six symbols, and the input role — the only combination this TV offers.
    static func options() -> Data {
        let encoding = encoding()
        var body = ProtoWriter()
        body.message(1, encoding)
        body.int32(3, Role.input.rawValue)
        return envelope(Field.options, body)
    }

    static func configuration() -> Data {
        var body = ProtoWriter()
        body.message(1, encoding())
        body.int32(2, Role.input.rawValue)
        return envelope(Field.configuration, body)
    }

    static func secret(_ digest: Data) -> Data {
        var body = ProtoWriter()
        body.data(1, digest)
        return envelope(Field.secret, body)
    }

    private static func encoding() -> ProtoWriter {
        var encoding = ProtoWriter()
        encoding.int32(1, EncodingType.hexadecimal.rawValue)
        encoding.int32(2, symbolCount)
        return encoding
    }

    // MARK: - Incoming

    /// Decodes one message from the TV, refusing anything that is not `STATUS_OK`.
    static func parse(_ body: Data) throws -> PairingEvent {
        var reader = ProtoReader(body)
        var status = Status.ok
        var event: PairingEvent?
        while let field = try reader.next() {
            switch field.number {
            case Field.status:
                status = Status(rawValue: field.int32) ?? .error
            case Field.requestAck:
                var inner = field.message
                var name = ""
                while let item = try inner.next() {
                    if item.number == 1 { name = item.string }
                }
                event = .requestAck(serverName: name)
            case Field.options:
                event = .options(encodings: try parseEncodings(field.message))
            case Field.configurationAck:
                event = .configurationAck
            case Field.secretAck:
                event = .secretAck
            default:
                event = event ?? .unrecognised(field: field.number)
            }
        }
        guard status == .ok else { throw PairingError.deviceStatus(status.rawValue) }
        guard let event else { throw PairingError.unexpected("empty message") }
        return event
    }

    private static func parseEncodings(_ body: ProtoReader) throws -> [PairingEncoding] {
        var reader = body
        var encodings: [PairingEncoding] = []
        while let field = try reader.next() {
            guard field.number == 1 || field.number == 2 else { continue }
            var encoding = field.message
            var type: Int32 = 0
            var symbols: Int32 = 0
            while let item = try encoding.next() {
                switch item.number {
                case 1: type = item.int32
                case 2: symbols = item.int32
                default: break
                }
            }
            encodings.append(PairingEncoding(type: type, symbols: symbols))
        }
        return encodings
    }

    /// Every outgoing message is a version-2 envelope. The TV ignores or refuses a message
    /// without these two fields, which is the usual reason a hand-written client stalls at the
    /// first step.
    private static func envelope(_ field: UInt32, _ body: ProtoWriter) -> Data {
        var message = ProtoWriter()
        message.int32(Field.protocolVersion, protocolVersion)
        message.int32(Field.status, Status.ok.rawValue)
        message.message(field, body)
        return message.bytes
    }
}

struct PairingEncoding: Equatable {
    let type: Int32
    let symbols: Int32
}

enum PairingEvent: Equatable {
    case requestAck(serverName: String)
    case options(encodings: [PairingEncoding])
    case configurationAck
    case secretAck
    case unrecognised(field: UInt32)
}

// MARK: - Secret

enum PairingSecret {
    /// `SHA-256(client n, client e, server n, server e, code[2:])`.
    ///
    /// The hash is over the integers, so both moduli and exponents are hashed without their
    /// leading zero bytes; hashing the DER fields instead is the classic way to produce a
    /// digest the TV silently rejects.
    static func digest(code: PairingCode,
                       client: RSANumbers,
                       server: RSANumbers) -> Data {
        var hasher = SHA256()
        hasher.update(data: client.minimalModulus)
        hasher.update(data: client.minimalExponent)
        hasher.update(data: server.minimalModulus)
        hasher.update(data: server.minimalExponent)
        hasher.update(data: code.tail)
        return Data(hasher.finalize())
    }

    /// The digest, checked against the code's own first byte, which is the TV's proof that the
    /// client can read the screen.
    static func verifiedDigest(code: PairingCode,
                               client: RSANumbers,
                               server: RSANumbers) throws -> Data {
        guard let check = code.checkByte else { throw PairingError.badCode }
        let digest = digest(code: code, client: client, server: server)
        guard digest.first == check else { throw PairingError.codeMismatch }
        return digest
    }
}
