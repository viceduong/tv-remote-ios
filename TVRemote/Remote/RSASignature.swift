//
//  RSASignature.swift
//  TVRemote
//
//  One RSA-2048 PKCS#1 v1.5 signing path, shared by the pairing identity and the certificate it
//  signs.
//
//  `SecKeyCreateSignature` offers two shapes of the same operation, and their arguments are not
//  interchangeable: the *message* form hashes inside the key operation, while the *digest* form
//  takes the hash itself. Handing a message to the digest form fails with
//
//      errSecParam (-50) "RSAsign wrong input data length"
//
//  which is the keychain's way of saying "that was 28 bytes, I wanted a 32-byte SHA-256 digest".
//  The pairing identity shipped with exactly that mistake, so every stored identity failed its
//  own proof and was replaced on every launch — meaning the TV forgot this iPhone every time.
//
//  Both shapes emit identical bytes (PKCS#1 padding around `DigestInfo(SHA-256, H(message))`), so
//  the message form is what to ask for and the digest form is only a fallback for a key that
//  refuses it.
//

import CryptoKit
import Foundation
import Security

enum RSASignatureError: LocalizedError {
    /// The key exists but the keychain would not use it *now*: the device is locked, or has not
    /// been unlocked since it booted. Nothing is wrong with the identity, so nothing should be
    /// thrown away over this.
    case unavailable(String)
    /// The key will not perform the operation. The identity that owns it is not usable.
    case refused(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let detail): return detail
        case .refused(let detail): return detail
        }
    }

    /// Whether a failure means "try again later" rather than "this key is broken".
    ///
    /// `errSecInteractionNotAllowed` is the locked-device case; `errSecNotAvailable` is the
    /// keychain being closed outright, which happens before the first unlock after a reboot.
    static func isTransient(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == NSOSStatusErrorDomain else { return false }
        return nsError.code == Int(errSecInteractionNotAllowed)
            || nsError.code == Int(errSecNotAvailable)
    }
}

enum RSASignature {

    /// PKCS#1 v1.5 over SHA-256, hashing inside the key operation.
    static func sign(_ message: Data, using key: SecKey) throws -> Data {
        do {
            return try attempt(.rsaSignatureMessagePKCS1v15SHA256, over: message, using: key)
        } catch RSASignatureError.unavailable(let detail) {
            // A locked keychain refuses every shape, so retrying would only waste the lockout.
            throw RSASignatureError.unavailable(detail)
        } catch {
            let messageFailure = error.localizedDescription
            do {
                let digest = Data(SHA256.hash(data: message))
                return try attempt(.rsaSignatureDigestPKCS1v15SHA256, over: digest, using: key)
            } catch RSASignatureError.unavailable(let detail) {
                throw RSASignatureError.unavailable(detail)
            } catch {
                throw RSASignatureError.refused(
                    "the key refused both shapes of the operation (message form: "
                    + "\(messageFailure); digest form: \(error.localizedDescription))")
            }
        }
    }

    /// Checks a signature made by either shape. The bytes are the same, so one verifier covers
    /// the pair — no need to remember which form produced it.
    static func verify(_ signature: Data, over message: Data, using key: SecKey) -> Bool {
        SecKeyVerifySignature(key,
                              .rsaSignatureMessagePKCS1v15SHA256,
                              message as CFData,
                              signature as CFData,
                              nil)
    }

    private static func attempt(_ algorithm: SecKeyAlgorithm,
                                over data: Data,
                                using key: SecKey) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(key, algorithm, data as CFData, &error) else {
            let failure = error?.takeRetainedValue() as Error?
            let detail = failure?.localizedDescription ?? "the key would not sign (no reason given)"
            if let failure, RSASignatureError.isTransient(failure) {
                throw RSASignatureError.unavailable(
                    "the key is stored but the keychain would not unlock it: \(detail)")
            }
            throw RSASignatureError.refused(detail)
        }
        return signature as Data
    }
}
