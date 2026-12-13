//
//  Protobuf.swift
//  TVRemote
//
//  Just enough protobuf for the Android TV remote protocol, in both directions.
//
//  The wire format this needs is small — varints, length-delimited fields, and one framing
//  rule — so it is written out rather than generated: no protoc in the build, no generated
//  code to keep in step with a `.proto` nobody owns, and every field number visible at the
//  call site in RemoteMessage.swift where the reverse-engineered layout is documented.
//
//  Three details are easy to get wrong and are handled here once:
//
//    * Negative `int32` is sign-extended to ten bytes. The protocol uses int32 for fields the
//      TV may send negative (IME counters), so encoding it as a 32-bit varint would be wrong
//      on exactly the messages nobody tests by hand.
//    * Zero is not written at all. proto3 omits default values, and the TV treats an explicit
//      zero the same way, but omitting keeps our messages byte-identical to the reference
//      client's, which matters when reading captures side by side.
//    * A message's length prefix is itself a varint and can arrive split across TCP reads,
//      including mid-varint. `ProtoFramer` holds partial input until a whole message exists
//      and refuses to guess when the length is corrupt.
//

import Foundation

// MARK: - Writer

/// Builds one protobuf message body. Field numbers are the protocol's, not an index.
struct ProtoWriter {
    private(set) var bytes: Data = []

    var isEmpty: Bool { bytes.isEmpty }

    /// Appends `field` when `value` is not the proto3 default.
    mutating func uint32(_ field: UInt32, _ value: UInt32) {
        guard value != 0 else { return }
        tag(field, .varint)
        varint(UInt64(value))
    }

    mutating func int32(_ field: UInt32, _ value: Int32) {
        guard value != 0 else { return }
        tag(field, .varint)
        // Sign-extended: -1 is ten bytes of 0xFF, not 0xFFFFFFFF.
        varint(UInt64(bitPattern: Int64(value)))
    }

    mutating func bool(_ field: UInt32, _ value: Bool) {
        guard value else { return }
        tag(field, .varint)
        varint(1)
    }

    mutating func string(_ field: UInt32, _ value: String) {
        guard !value.isEmpty else { return }
        let utf8 = Data(value.utf8)
        tag(field, .lengthDelimited)
        varint(UInt64(utf8.count))
        bytes.append(utf8)
    }

    mutating func data(_ field: UInt32, _ value: Data) {
        tag(field, .lengthDelimited)
        varint(UInt64(value.count))
        bytes.append(value)
    }

    /// Embeds a nested message. Always written, even when empty: an empty submessage means
    /// "this branch was chosen", which is how the TV tells a configure reply from silence.
    mutating func message(_ field: UInt32, _ body: ProtoWriter) {
        tag(field, .lengthDelimited)
        varint(UInt64(body.bytes.count))
        bytes.append(body.bytes)
    }

    mutating func tag(_ field: UInt32, _ wire: WireType) {
        varint(UInt64(field) << 3 | UInt64(wire.rawValue))
    }

    mutating func varint(_ value: UInt64) {
        var remaining = value
        repeat {
            var byte = UInt8(remaining & 0x7F)
            remaining >>= 7
            if remaining != 0 { byte |= 0x80 }
            bytes.append(byte)
        } while remaining != 0
    }
}

enum WireType: UInt8 {
    case varint = 0
    case fixed64 = 1
    case lengthDelimited = 2
    case startGroup = 3
    case endGroup = 4
    case fixed32 = 5
}

// MARK: - Reader

/// One parsed field. `bytes` carries the payload for length-delimited fields and nil
/// otherwise; `number` is the protobuf field number.
struct ProtoField {
    let number: UInt32
    let wire: WireType
    let integer: UInt64

    var int32: Int32 { Int32(truncatingIfNeeded: integer) }
    var bool: Bool { integer != 0 }
    var string: String { String(decoding: raw, as: UTF8.self) }
    var raw: Data = Data()
    /// The nested message body, for length-delimited fields that hold a message.
    var message: ProtoReader { ProtoReader(raw) }
}

/// Pulls fields out of a message body in order. Unknown field numbers are skipped, not
/// rejected: the TV's protocol version is a moving target and a field we do not model is
/// never a reason to drop the message.
struct ProtoReader {
    private let bytes: [UInt8]
    private var offset = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    var isAtEnd: Bool { offset >= bytes.count }

    /// The next field, or nil at the end. Throws on a malformed body — a truncated varint or
    /// a length that overruns the buffer — which the caller reports rather than ignores.
    mutating func next() throws -> ProtoField? {
        guard offset < bytes.count else { return nil }
        let key = try readVarint()
        let number = UInt32(truncatingIfNeeded: key >> 3)
        guard number != 0, let wire = WireType(rawValue: UInt8(key & 0x07)) else {
            throw ProtoError.malformed("field \(key >> 3) has wire type \(key & 0x07)")
        }
        switch wire {
        case .varint:
            let value = try readVarint()
            return ProtoField(number: number, wire: wire, integer: value)
        case .lengthDelimited:
            let length = try readVarint()
            guard length <= UInt64(bytes.count - offset) else {
                throw ProtoError.malformed("field \(number) claims \(length) bytes, \(bytes.count - offset) left")
            }
            let body = Data(bytes[offset ..< offset + Int(length)])
            offset += Int(length)
            return ProtoField(number: number, wire: wire, integer: length, raw: body)
        case .fixed64:
            offset = try advance(8, field: number)
            return ProtoField(number: number, wire: wire, integer: 0)
        case .fixed32:
            offset = try advance(4, field: number)
            return ProtoField(number: number, wire: wire, integer: 0)
        case .startGroup, .endGroup:
            throw ProtoError.malformed("groups are not part of this protocol (field \(number))")
        }
    }

    /// Every field of the body, for the handful of messages read as a whole.
    func allFields() throws -> [ProtoField] {
        var reader = self
        var fields: [ProtoField] = []
        while let field = try reader.next() { fields.append(field) }
        return fields
    }

    private mutating func advance(_ count: Int, field: UInt32) throws -> Int {
        guard offset + count <= bytes.count else {
            throw ProtoError.malformed("field \(field) overruns the message")
        }
        return offset + count
    }

    private mutating func readVarint() throws -> UInt64 {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard offset < bytes.count else { throw ProtoError.truncated }
            let byte = bytes[offset]
            offset += 1
            // Ten bytes is the maximum for a 64-bit varint; anything longer is corrupt, and
            // shifting past 63 bits would overflow rather than diagnose it.
            guard shift < 64 else { throw ProtoError.malformed("varint longer than ten bytes") }
            value |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return value }
            shift += 7
        }
    }
}

enum ProtoError: LocalizedError, Equatable {
    case truncated
    case malformed(String)
    case oversized(Int)

    var errorDescription: String? {
        switch self {
        case .truncated:
            return "the TV's message ended mid-field"
        case .malformed(let detail):
            return "the TV sent a malformed message (\(detail))"
        case .oversized(let size):
            return "the TV announced a \(size)-byte message, which is beyond anything it sends"
        }
    }
}

// MARK: - Framing

/// Reassembles length-delimited messages from a byte stream.
///
/// TCP splits wherever it likes — inside a message, between messages, or inside the varint
/// that prefixes one — so a receive buffer is not optional. The framer also caps the length
/// it will accept: a corrupt length read as a five-byte varint would otherwise ask for a
/// four-gigabyte allocation.
struct ProtoFramer {
    /// The largest body the framer will assemble. The TV's biggest message is a configure
    /// handshake of a few hundred bytes; voice payloads are the only large ones and the
    /// client never receives them.
    static let maxMessageSize = 1 << 20

    private var buffer = Data()

    init() {}

    mutating func append(_ chunk: Data) {
        buffer.append(chunk)
    }

    /// The next complete message body, or nil when more bytes are needed.
    mutating func next() throws -> Data? {
        var offset = 0
        guard let length = Self.length(of: buffer, consumed: &offset) else { return nil }
        guard length <= Self.maxMessageSize else {
            buffer.removeAll()
            throw ProtoError.oversized(length)
        }
        guard buffer.count - offset >= length else { return nil }
        let start = buffer.startIndex + offset
        let body = Data(buffer[start ..< start + length])
        buffer.removeFirst(offset + length)
        return body
    }

    /// Decodes the varint at the front of `data`. Returns nil when it is not complete yet,
    /// leaving `consumed` untouched — which is why the framer cannot peek without a scratch
    /// copy of the offset.
    static func length(of data: Data, consumed: inout Int) -> Int? {
        let bytes = [UInt8](data)
        var value = 0
        var shift = 0
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            guard shift < 64 else { return nil }
            value |= Int(byte & 0x7F) << shift
            if byte & 0x80 == 0 {
                consumed = index
                return value
            }
            shift += 7
        }
        return nil
    }
}

extension Data {
    /// Convenience for tests and one-off captures: the framed form of a message body.
    func framed() -> Data {
        var writer = ProtoWriter()
        writer.varint(UInt64(count))
        var out = writer.bytes
        out.append(self)
        return out
    }
}
