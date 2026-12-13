//
//  PeerCertificate.swift
//  TVRemote
//
//  Reading the TV's own certificate back out of the TLS handshake.
//
//  Pairing is a proof that both ends hold the same code, and the arithmetic binds that code to the
//  two RSA keys: our public numbers and the TV's. Ours are in the keychain. The TV's are only ever
//  seen once, as the certificate it presents while the secure session opens, so the handshake is
//  the single place they can be captured — and if they are missed there, no later request can
//  recover them.
//
//  Two routes lead out of that handshake, and the one that works depends on the system. The verify
//  block is handed both a `sec_protocol_metadata_t` and a `sec_trust_t`. The trust is the direct
//  one: it holds the chain that was evaluated, and `SecTrustCopyCertificateChain` returns it on
//  iOS 15 and later. The metadata route visits the same chain certificate by certificate but is a
//  reporting call — it returns whether the peer presented anything at all — and on iOS 15.6.1
//  against this TV it visited nothing while the connection was demonstrably up and exchanging
//  pairing messages. So: trust first, visit second.
//
//  Both can still come back empty for a reason that has nothing to do with either call: a resumed
//  TLS session carries no Certificate message, because the certificate was exchanged when the
//  session was first established. `GoogleTVLink` therefore turns resumption and session tickets
//  off — a certificate this app cannot read is worth more than a handshake it does not need.
//
//  What is left is a miss that cannot be explained from here, so the reading carries its own
//  account: how many certificates the trust held, whether the visitor offered any, and whether the
//  peer claimed to have presented a chain. The failure text names it, because "the certificate
//  never arrived" sent the reader hunting the network once already.
//

import Foundation
import Network
import Security

enum PeerCertificate {
    /// What one handshake offered, and enough about it to explain a miss.
    struct Reading: Sendable {
        /// The leaf certificate's DER, when the handshake carried one.
        let leaf: Data?
        /// How the reading went, in the words the failure text will use.
        let account: String
    }

    /// The certificate chain the handshake was building a trust for.
    static func certificates(in trust: SecTrust) -> [SecCertificate] {
        (SecTrustCopyCertificateChain(trust) as? [SecCertificate]) ?? []
    }

    /// The DER of the leaf certificate the handshake was building a trust for.
    static func leaf(from trust: SecTrust) -> Data? {
        guard let leaf = certificates(in: trust).first else { return nil }
        return SecCertificateCopyData(leaf) as Data
    }

    /// What the metadata visitor reported, so a miss can say whether it was consulted at all.
    final class Witness: @unchecked Sendable {
        var visited = false
        var leaf: Data?
    }

    /// The DER of the first certificate the peer presented, as the metadata visitor reports it.
    ///
    /// Kept as the fallback: a second witness costs one call, and it is the route that exists on
    /// systems older than the trust chain API.
    static func visit(_ metadata: sec_protocol_metadata_t) -> Witness {
        let witness = Witness()
        _ = sec_protocol_metadata_access_peer_certificate_chain(metadata) { certificate in
            witness.visited = true
            guard witness.leaf == nil else { return }
            let secCertificate = sec_certificate_copy_ref(certificate).takeRetainedValue()
            witness.leaf = SecCertificateCopyData(secCertificate) as Data
        }
        return witness
    }

    /// What the reading saw, in the words the failure text will use. Written once, here, so the
    /// sentence a future miss prints is pinned by a test rather than composed at the throw site.
    static func account(chainCount: Int, visited: Bool) -> String {
        var account = ["the trust held \(chainCount) certificate\(chainCount == 1 ? "" : "s")"]
        account.append(visited ? "the visitor offered a chain" : "the visitor offered nothing")
        if chainCount == 0 && !visited {
            account.append("which is what a resumed session looks like: it carries no certificate")
        }
        return account.joined(separator: "; ")
    }

    /// Reads the certificate out of a handshake, preferring the route that reports the chain
    /// directly, and records what was seen either way.
    static func read(trust: sec_trust_t?, metadata: sec_protocol_metadata_t) -> Reading {
        let chain: [SecCertificate]
        if let trust = trust {
            chain = certificates(in: sec_trust_copy_ref(trust).takeRetainedValue())
        } else {
            chain = []
        }

        let visitor = visit(metadata)
        let leaf = chain.first.map { SecCertificateCopyData($0) as Data } ?? visitor.leaf
        let explanation = account(chainCount: chain.count, visited: visitor.visited)

        return Reading(leaf: leaf, account: explanation)
    }
}
