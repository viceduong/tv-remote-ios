//
//  AndroidRSAPublicKey.swift
//  TVRemote
//
//  adbd does not accept a DER public key. It parses its own fixed-width struct
//  (`struct RSAPublicKey` in crypto/rsa_impl.c, mirrored in adb_auth_client):
//
//      struct RSAPublicKey {
//          uint32_t modulus_size_words;      // 64 for a 2048-bit key
//          uint32_t n0inv;                   // -1 / n[0] mod 2^32
//          uint8_t  modulus[256];            // little-endian
//          uint32_t rr[64];                  // R^2 mod n, R = 2^2048, little-endian
//          uint32_t exponent;                // little-endian
//      };
//
//  524 bytes, base64-encoded, optionally followed by " user@host".
//  `n0inv` and `rr` only exist to let Android verify signatures without expensive
//  modular inverse / reduction, so they must be arithmetically exact even though
//  adbd never checks them.
//

import Foundation

enum AndroidRSAPublicKey {
    static let modulusByteCount = 256
    static let limbCount = 64        // 2048 / 32
    static let wordCount = 64        // modulus_size_words

    /// Builds the base64 blob adbd expects, from a big-endian modulus.
    static func encode(modulus: Data, exponent: UInt32) throws -> String {
        guard modulus.count == modulusByteCount else {
            throw ADBError.keyUnavailable(
                "adb requires a 2048-bit RSA key (got \(modulus.count * 8) bits)")
        }
        let n = limbs(fromBigEndian: modulus)
        var blob = Data(capacity: 524)
        blob.appendLittleEndian(UInt32(wordCount))
        blob.appendLittleEndian(n0inv(n[0]))
        for limb in n { blob.appendLittleEndian(limb) }
        for limb in rSquaredModN(n) { blob.appendLittleEndian(limb) }
        blob.appendLittleEndian(exponent)
        return blob.base64EncodedString()
    }

    /// 32-bit limbs, least significant first (the order the struct stores them in).
    static func limbs(fromBigEndian bytes: Data) -> [UInt32] {
        var limbs = [UInt32](repeating: 0, count: limbCount)
        let big = [UInt8](bytes)
        for i in 0 ..< limbCount {
            let start = i * 4
            limbs[limbCount - 1 - i] = UInt32(big[start]) << 24
                | UInt32(big[start + 1]) << 16
                | UInt32(big[start + 2]) << 8
                | UInt32(big[start + 3])
        }
        return limbs
    }

    /// `-n0^-1 mod 2^32`, where n0 is the least significant limb (always odd for RSA).
    /// Newton's iteration doubles the number of correct bits each pass, so five passes
    /// take a 1-bit seed to 32 bits.
    static func n0inv(_ n0: UInt32) -> UInt32 {
        var inverse: UInt32 = 1
        for _ in 0 ..< 5 {
            inverse = inverse &* (2 &- n0 &* inverse)
        }
        return 0 &- inverse
    }

    /// `R^2 mod n` with `R = 2^2048`, computed by 4096 modular doublings: `2x` only needs a
    /// shift and one conditional subtraction because `x < n` implies `2x < 2n`.
    static func rSquaredModN(_ n: [UInt32]) -> [UInt32] {
        var x = [UInt32](repeating: 0, count: limbCount)
        x[0] = 1
        for _ in 0 ..< (2 * 2048) {
            var y = [UInt32](repeating: 0, count: limbCount)
            var carry: UInt64 = 0
            for i in 0 ..< limbCount {
                let shifted = UInt64(x[i]) << 1 | carry
                y[i] = UInt32(truncatingIfNeeded: shifted)
                carry = shifted >> 32
            }
            if carry != 0 || compare(y, n) >= 0 {
                y = subtract(y, n)
            }
            x = y
        }
        return x
    }

    /// -1, 0 or 1, comparing from the most significant limb down.
    static func compare(_ a: [UInt32], _ b: [UInt32]) -> Int {
        for i in stride(from: limbCount - 1, through: 0, by: -1) where a[i] != b[i] {
            return a[i] < b[i] ? -1 : 1
        }
        return 0
    }

    /// `a - b` for `a >= b`, wrapping limbs and discarding the final borrow.
    static func subtract(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
        var result = [UInt32](repeating: 0, count: limbCount)
        var borrow: UInt32 = 0
        for i in 0 ..< limbCount {
            let (afterSubtrahend, owedOnSubtrahend) = a[i].subtractingReportingOverflow(b[i])
            let (difference, owedOnBorrow) = afterSubtrahend.subtractingReportingOverflow(borrow)
            result[i] = difference
            borrow = owedOnSubtrahend || owedOnBorrow ? 1 : 0
        }
        return result
    }
    /// `RSAPublicKey ::= SEQUENCE { modulus INTEGER, publicExponent INTEGER }`, which is what
    /// `SecKeyCopyExternalRepresentation` returns for an RSA public key.
    ///
    /// The numbers are read through the certificate layer's DER reader rather than a second
    /// parser: a certificate carries the same shape in its subjectPublicKeyInfo, and two readers
    /// of one format is one reader too many. What is restored here is the width — DER writes the
    /// modulus minimally, while adbd's fixed-width struct indexes 64 limbs of it.
    static func publicKey(fromDER der: Data) throws -> (modulus: Data, exponent: UInt32) {
        let numbers: RSANumbers
        do {
            numbers = try X509Certificate.rsaNumbers(fromPublicKeyDER: der)
        } catch {
            throw ADBError.keyUnavailable(
                (error as? LocalizedError)?.errorDescription ?? "the DER public key could not be read")
        }
        guard numbers.modulus.count <= modulusByteCount else {
            throw ADBError.keyUnavailable("RSA modulus is larger than 2048 bits")
        }
        var padded = Data(repeating: 0, count: modulusByteCount - numbers.modulus.count)
        padded.append(numbers.modulus)
        return (padded, numbers.exponent)
    }
}
