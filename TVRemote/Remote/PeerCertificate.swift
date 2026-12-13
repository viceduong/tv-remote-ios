//
//  PeerCertificate.swift
//  TVRemote
//
//  Reading the TV's own certificate back out of the TLS handshake.
//
//  Pairing is a proof that both ends hold the same six-digit code, and the arithmetic binds that
//  code to the two RSA keys: our public numbers and the TV's. Ours are in the keychain. The TV's
//  are only ever seen once, as the certificate it presents while the secure session opens, so the
//  handshake is the single place they can be captured — and if they are missed there, no later
//  request can recover them.
//
//  Two routes lead out of that handshake, and the one that works depends on the system. The
//  verify block is handed both a `sec_protocol_metadata_t` and a `sec_trust_t`. The trust is the
//  direct one: it holds the chain the TV presented, and `SecTrustCopyCertificateChain` returns it
//  on iOS 15 and later. The metadata route visits the same chain certificate by certificate, but
//  it is a reporting call — it returns whether the peer presented anything at all — and on
//  iOS 15.6.1 against this TV it visited nothing while the connection was demonstrably up and
//  exchanging pairing messages. Relying on it alone is what let a live session reach the code
//  screen and then fail with "the TV's certificate never arrived".
//
//  So: trust first, visit second. Both are cheap, and neither can fail in a way that misreports a
//  certificate it did read.
//

import Foundation
import Network
import Security

enum PeerCertificate {
    /// The DER of the leaf certificate the handshake was building a trust for.
    static func leaf(from trust: SecTrust) -> Data? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            return nil
        }
        return SecCertificateCopyData(leaf) as Data
    }

    /// The DER of the first certificate the peer presented, as the metadata visitor reports it.
    ///
    /// Kept as the fallback: it is the only route that exists on systems older than the trust
    /// chain API, and a second witness costs one call.
    static func leaf(visiting metadata: sec_protocol_metadata_t) -> Data? {
        var found: Data?
        _ = sec_protocol_metadata_access_peer_certificate_chain(metadata) { certificate in
            guard found == nil else { return }
            let secCertificate = sec_certificate_copy_ref(certificate).takeRetainedValue()
            found = SecCertificateCopyData(secCertificate) as Data
        }
        return found
    }

    /// What the handshake actually offered, preferring the route that reports the chain directly.
    static func leaf(trust: sec_trust_t?, metadata: sec_protocol_metadata_t) -> Data? {
        if let trust {
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            if let leaf = leaf(from: secTrust) {
                return leaf
            }
        }
        return leaf(visiting: metadata)
    }
}
