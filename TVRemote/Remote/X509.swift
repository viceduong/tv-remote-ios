//
//  X509.swift
//  TVRemote
//
//  DER reading and writing, and the one certificate this app ever creates.
//
//  Two unrelated pieces of the remote protocol need DER:
//
//    * Pairing hashes the TV's RSA modulus and exponent, which exist only inside the TV's TLS
//      server certificate. Certificates are not RSA keys, so reaching them means walking
//      tbsCertificate -> subjectPublicKeyInfo -> RSAPublicKey.
//    * The client presents a self-signed certificate as its TLS identity, so the app has to
//      write DER as well as read it — including the signature over the TBSCertificate, which
//      is why building one takes a signing closure rather than doing the work itself.
//
//  Written out rather than pulled from a library: the shapes involved are four, the encoding
//  rules are unambiguous, and a dependency that shrank to a header would still be a dependency
//  to keep in step with the OS. The narrow RSAPublicKey reader in ADB/AndroidRSAPublicKey.swift
//  predates this file and stays: adb wants that modulus padded to 256 bytes and raises adb
//  errors, while pairing wants the integer as written.
//

import Foundation

// MARK: - Tags

enum DERTag {
    static let boolean: UInt8 = 0x01
    static let integer: UInt8 = 0x02
    static let bitString: UInt8 = 0x03
    static let octetString: UInt8 = 0x04
    static let null: UInt8 = 0x05
    static let oid: UInt8 = 0x06
    static let utf8String: UInt8 = 0x0C
    static let ia5String: UInt8 = 0x16
    static let utcTime: UInt8 = 0x17
    static let generalizedTime: UInt8 = 0x18
    static let sequence: UInt8 = 0x30
    static let set: UInt8 = 0x31

    /// `[n]` in context-specific class, as used for certificate version, extensions and the
    /// dNSName inside a subjectAltName.
    static func context(_ number: UInt8, constructed: Bool = false) -> UInt8 {
        (constructed ? 0xA0 : 0x80) | number
    }
}

enum X509Error: LocalizedError, Equatable {
    case malformed(String)
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .malformed(let detail):
            return "Malformed DER: \(detail)"
        case .unsupported(let detail):
            return "Unsupported certificate: \(detail)"
        }
    }
}

// MARK: - Reading

/// One DER value: a tag and its contents. Nested values are re-parsed from `body` on demand,
/// which keeps the whole reader to a single loop.
struct DERElement: Equatable {
    let tag: UInt8
    let body: Data

    var isConstructed: Bool { tag & 0x20 != 0 }

    var children: [DERElement] {
        (try? DERElement.parse(body)) ?? []
    }

    /// Reads consecutive values from the front of `data`. Trailing bytes are not an error: a
    /// certificate is parsed from its full encoding, but a BIT STRING carries one unused-bits
    /// octet ahead of its value, so callers slice that off before asking.
    static func parse(_ data: Data) throws -> [DERElement] {
        var elements: [DERElement] = []
        var offset = 0
        while offset < data.count {
            let (element, next) = try read(data, at: offset)
            elements.append(element)
            offset = next
        }
        return elements
    }

    static func first(_ data: Data) throws -> DERElement {
        guard let element = try parse(data).first else {
            throw X509Error.malformed("empty DER")
        }
        return element
    }

    private static func read(_ data: Data, at start: Int) throws -> (DERElement, Int) {
        let bytes = [UInt8](data)
        var offset = start
        guard offset < bytes.count else { throw X509Error.malformed("truncated tag") }
        let tag = bytes[offset]
        offset += 1
        guard offset < bytes.count else { throw X509Error.malformed("truncated length") }
        var length = Int(bytes[offset])
        offset += 1
        if length & 0x80 != 0 {
            let count = length & 0x7F
            guard count > 0, count <= 4 else {
                throw X509Error.unsupported("length field of \(count) bytes")
            }
            guard offset + count <= bytes.count else { throw X509Error.malformed("truncated length") }
            length = 0
            for _ in 0 ..< count {
                length = length << 8 | Int(bytes[offset])
                offset += 1
            }
        }
        guard offset + length <= bytes.count else {
            throw X509Error.malformed("value claims \(length) bytes, \(bytes.count - offset) left")
        }
        return (DERElement(tag: tag, body: Data(bytes[offset ..< offset + length])), offset + length)
    }

    /// The unsigned integer this element holds, without its DER sign padding.
    var unsignedBytes: Data { Data(body.drop { $0 == 0 }) }
}

// MARK: - Writing

enum DER {
    /// Lengths use the short form below 128 and the minimal long form above it, which is what
    /// every certificate in the wild does and what strict parsers expect.
    static func element(_ tag: UInt8, _ body: Data) -> Data {
        var encoded = Data([tag])
        encoded.append(length(body.count))
        encoded.append(body)
        return encoded
    }

    static func length(_ count: Int) -> Data {
        if count < 0x80 { return Data([UInt8(count)]) }
        var bytes: [UInt8] = []
        var remaining = count
        while remaining > 0 {
            bytes.insert(UInt8(remaining & 0xFF), at: 0)
            remaining >>= 8
        }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    static func sequence(_ parts: [Data]) -> Data { element(DERTag.sequence, Data(parts.joined())) }
    static func set(_ parts: [Data]) -> Data { element(DERTag.set, Data(parts.joined())) }
    static func octetString(_ value: Data) -> Data { element(DERTag.octetString, value) }
    static func utf8String(_ value: String) -> Data { element(DERTag.utf8String, Data(value.utf8)) }
    static func ia5String(_ value: String) -> Data { element(DERTag.ia5String, Data(value.utf8)) }
    static func boolean(_ value: Bool) -> Data { element(DERTag.boolean, Data([value ? 0xFF : 0x00])) }
    static func null() -> Data { element(DERTag.null, Data()) }

    /// BIT STRING; `unusedBits` is non-zero only for bit flags, never for a key or a signature.
    static func bitString(_ value: Data, unusedBits: UInt8 = 0) -> Data {
        element(DERTag.bitString, Data([unusedBits]) + value)
    }

    /// An unsigned INTEGER: a leading zero is added only when the top bit would otherwise
    /// make the value negative.
    static func integer(_ value: Data) -> Data {
        let minimal = Data(value.drop { $0 == 0 })
        if let first = minimal.first, first & 0x80 != 0 {
            return element(DERTag.integer, Data([0x00]) + minimal)
        }
        if minimal.isEmpty { return element(DERTag.integer, Data([0x00])) }
        return element(DERTag.integer, minimal)
    }

    static func integer(_ value: Int) -> Data {
        var bytes: [UInt8] = []
        var remaining = value
        repeat {
            bytes.insert(UInt8(remaining & 0xFF), at: 0)
            remaining >>= 8
        } while remaining > 0
        return integer(Data(bytes))
    }

    /// Dotted-decimal to BER object identifier, the first two arcs packed into one octet.
    static func oid(_ dotted: String) -> Data {
        let arcs = dotted.split(separator: ".").compactMap { UInt64($0) }
        guard arcs.count >= 2 else { return element(DERTag.oid, Data()) }
        var body = Data(base128: arcs[0] * 40 + arcs[1])
        for arc in arcs.dropFirst(2) {
            body.append(base128: arc)
        }
        return element(DERTag.oid, body)
    }

    /// `YYMMDDHHMMSSZ` before 2050, `YYYYMMDDHHMMSSZ` after — UTCTime is a two-digit year and
    /// silently means the wrong century otherwise.
    ///
    /// Each field is padded on its own rather than through one `String(format:)` with six
    /// placeholders. A format string is checked by nothing: the earlier version of this function
    /// passed five arguments for six placeholders, so the sixth read one integer past the
    /// arguments and stamped two bytes of garbage into the middle of the date. Fifteen-byte
    /// UTCTime is not a time, so `SecCertificateCreateWithData` refused the whole certificate
    /// and the app could not present an identity at all — and the TV's TLS stack would have
    /// called it unreadable too. One padding helper makes that class of mistake impossible.
    static func time(_ date: Date) -> Data {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = parts.year ?? 2000

        func padded(_ value: Int, width: Int) -> String {
            let digits = String(value)
            return String(repeating: "0", count: max(0, width - digits.count)) + digits
        }

        let stamp = padded(parts.month ?? 1, width: 2)
            + padded(parts.day ?? 1, width: 2)
            + padded(parts.hour ?? 0, width: 2)
            + padded(parts.minute ?? 0, width: 2)
            + padded(parts.second ?? 0, width: 2)
        let text = (year < 2050 ? padded(year % 100, width: 2) : padded(year, width: 4)) + stamp + "Z"
        return element(year < 2050 ? DERTag.utcTime : DERTag.generalizedTime, Data(text.utf8))
    }
}

private extension Data {
    init(base128 value: UInt64) {
        var groups: [UInt8] = [UInt8(value & 0x7F)]
        var remaining = value >> 7
        while remaining > 0 {
            groups.insert(UInt8(remaining & 0x7F) | 0x80, at: 0)
            remaining >>= 7
        }
        self.init(groups)
    }

    mutating func append(base128 value: UInt64) {
        append(Data(base128: value))
    }
}

// MARK: - The client certificate

enum X509Algorithm {
    /// `sha256WithRSAEncryption`. The TV accepts a self-signed certificate without inspecting
    /// these fields, but a certificate signed with something else would not verify against the
    /// key it carries, and Foundation's own parsers would reject it.
    static let sha256WithRSA = DER.sequence([DER.oid("1.2.840.113549.1.1.11"), DER.null()])
    static let rsaEncryption = DER.sequence([DER.oid("1.2.840.113549.1.1.1"), DER.null()])
}

enum X509Certificate {
    /// Serial numbers only need to differ per certificate; the reference client uses 1000 and
    /// this keeps the same shape so captures line up.
    static let serialNumber = 1000

    /// Builds a self-signed v3 certificate around an RSA public key.
    ///
    /// The shape matches what the Android TV pairing client generates: subject == issuer, a
    /// common name of the client's name, a subjectAltName carrying the same name as a dNSName,
    /// and `basicConstraints` with `cA` true and `pathLen` 0. Nothing here is verified by the
    /// TV — it stores the certificate to recognise the client later — so the extensions exist
    /// to keep the certificate well-formed rather than to constrain anything.
    ///
    /// - Parameter sign: signs the DER of the TBSCertificate with the private key, returning
    ///   the raw signature. Kept a closure so this file needs no Security framework.
    static func makeSelfSigned(commonName: String,
                               publicKeyDER: Data,
                               notBefore: Date = Date(),
                               notAfter: Date? = nil,
                               sign: (Data) throws -> Data) throws -> Data {
        guard !commonName.isEmpty else { throw X509Error.unsupported("empty common name") }
        let expiry = notAfter ?? notBefore.addingTimeInterval(10 * 365 * 24 * 60 * 60)

        let name = DER.sequence([
            DER.set([DER.sequence([DER.oid("2.5.4.3"), DER.utf8String(commonName)])]),
        ])
        let subjectAltName = DER.sequence([
            DER.oid("2.5.29.17"),
            DER.octetString(DER.sequence([DER.element(DERTag.context(2), Data(commonName.utf8))])),
        ])
        let basicConstraints = DER.sequence([
            DER.oid("2.5.29.19"),
            DER.octetString(DER.sequence([DER.boolean(true), DER.integer(0)])),
        ])
        let subjectPublicKeyInfo = DER.sequence([
            X509Algorithm.rsaEncryption,
            DER.bitString(publicKeyDER),
        ])

        let tbs = DER.sequence([
            // [0] version, explicit: v3 is 2.
            DER.element(DERTag.context(0, constructed: true), DER.integer(2)),
            DER.integer(serialNumber),
            X509Algorithm.sha256WithRSA,
            name,
            DER.sequence([DER.time(notBefore), DER.time(expiry)]),
            name,
            subjectPublicKeyInfo,
            DER.element(DERTag.context(3, constructed: true),
                        DER.sequence([subjectAltName, basicConstraints])),
        ])

        let signature = try sign(tbs)
        return DER.sequence([tbs, X509Algorithm.sha256WithRSA, DER.bitString(signature)])
    }

    /// The RSA numbers a certificate certifies, reached through
    /// `Certificate -> TBSCertificate -> subjectPublicKeyInfo -> RSAPublicKey`.
    ///
    /// The subjectPublicKeyInfo is found by shape rather than by position: a v3 TBSCertificate
    /// gains optional fields (`[1] issuerUniqueID`, `[3] extensions`) whose presence shifts
    /// nothing official but does shift a naive index, and the one sequence holding exactly an
    /// algorithm and a BIT STRING is unambiguous.
    static func rsaNumbers(fromCertificateDER der: Data) throws -> RSANumbers {
        let certificate = try DERElement.first(der)
        guard certificate.tag == DERTag.sequence else {
            throw X509Error.unsupported("certificate is not a SEQUENCE")
        }
        guard let tbs = certificate.children.first, tbs.tag == DERTag.sequence else {
            throw X509Error.unsupported("missing TBSCertificate")
        }
        let subjectPublicKeyInfo = tbs.children.first { child in
            child.tag == DERTag.sequence
                && child.children.count == 2
                && child.children[1].tag == DERTag.bitString
        }
        guard let subjectPublicKeyInfo else {
            throw X509Error.unsupported("missing subjectPublicKeyInfo")
        }
        // The BIT STRING starts with the unused-bits count, which is zero for a key.
        var keyBits = subjectPublicKeyInfo.children[1].body
        guard !keyBits.isEmpty else { throw X509Error.malformed("empty public key") }
        guard keyBits.first == 0 else {
            throw X509Error.unsupported("public key has unused bits set")
        }
        keyBits = keyBits.dropFirst()
        return try rsaNumbers(fromPublicKeyDER: Data(keyBits))
    }

    /// Parses a PKCS#1 `RSAPublicKey`, which is what a BIT STRING in a certificate and
    /// `SecKeyCopyExternalRepresentation` both hold.
    static func rsaNumbers(fromPublicKeyDER der: Data) throws -> RSANumbers {
        let key = try DERElement.first(der)
        guard key.tag == DERTag.sequence else {
            throw X509Error.unsupported("public key is not a SEQUENCE")
        }
        let parts = key.children
        guard parts.count >= 2, parts[0].tag == DERTag.integer, parts[1].tag == DERTag.integer else {
            throw X509Error.unsupported("public key is not { modulus, exponent }")
        }
        let modulus = parts[0].unsignedBytes
        let exponentBytes = parts[1].unsignedBytes
        guard exponentBytes.count <= 4 else {
            throw X509Error.unsupported("exponent is wider than 32 bits")
        }
        let exponent = exponentBytes.reduce(into: UInt32(0)) { $0 = ($0 << 8) | UInt32($1) }
        guard !modulus.isEmpty, exponent != 0 else {
            throw X509Error.unsupported("public key has an empty modulus or exponent")
        }
        return RSANumbers(modulus: modulus, exponent: exponent)
    }
}
