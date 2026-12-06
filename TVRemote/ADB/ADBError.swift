//
//  ADBError.swift
//  TVRemote
//

import Foundation

enum ADBError: LocalizedError, Equatable {
    case notConnected
    case connectFailed(String)
    case timeout(String)
    case protocolViolation(String)
    case signingFailed(String)
    case keyUnavailable(String)
    /// The TV answered the AUTH exchange but never accepted our public key, i.e. the
    /// "Allow USB debugging?" dialog was dismissed.
    case authenticationRejected
    case deviceError(String)
    case io(String)

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to the TV."
        case .connectFailed(let detail):
            return "Could not reach the TV: \(detail)"
        case .timeout(let stage):
            return "The TV stopped responding (\(stage))."
        case .protocolViolation(let detail):
            return "Unexpected data from the TV: \(detail)"
        case .signingFailed(let detail):
            return "Could not sign the adb challenge: \(detail)"
        case .keyUnavailable(let detail):
            return "Could not prepare the adb key: \(detail)"
        case .authenticationRejected:
            return "The TV refused this key. Approve the dialog on the TV, then reconnect."
        case .deviceError(let message):
            return message
        case .io(let detail):
            return "Connection error: \(detail)"
        }
    }
}
