//
//  ADBSync.swift
//  TVRemote
//
//  The `sync:` service (adb file_sync). Frames are a 4-byte ASCII id plus a
//  little-endian u32 size, and — unlike the shell service — the stream is binary-clean.
//  That is why screenshots are pulled instead of printed through a pty.
//
//      host → device:  "RECV" u32(len) path
//      device → host:  ("DATA" u32(n) bytes)* ("DONE" u32(0) | "FAIL" u32(n) message)
//

import Foundation

enum ADBSync {
    enum Outcome {
        case incomplete     // more bytes needed (used as the stream's completion predicate)
        case done(Data)
        case failed(String)
    }

    /// A `RECV` request: the only sync call this app needs, because everything else is done
    /// through the shell service.
    static func pullRequest(_ path: String) -> Data {
        var data = Data("RECV".utf8)
        data.appendLittleEndian(UInt32(path.utf8.count))
        data.append(contentsOf: path.utf8)
        return data
    }

    /// Incremental termination check for the streaming side of a pull.
    ///
    /// `ADBDevice` accumulates WRTE payloads and asks after each one whether the sync session
    /// has finished. Re-parsing the whole buffer every time would be quadratic in the file
    /// size (a 1080p screenshot arrives in ~500 ticks), so the scanner keeps a cursor and only
    /// ever looks at bytes it has not seen.
    final class Scanner {
        private var offset = 0
        private var finished = false

        func isTerminated(_ stream: Data) -> Bool {
            guard !finished else { return true }
            let base = stream.startIndex
            while offset + 8 <= stream.count {
                let name = String(decoding: stream[(base + offset) ..< (base + offset + 4)],
                                  as: UTF8.self)
                let size = Int(stream.uint32LE(at: offset + 4))
                let body = offset + 8
                switch name {
                case "DATA":
                    guard body + size <= stream.count else { return false }
                    offset = body + size
                case "DONE", "FAIL":
                    guard body + size <= stream.count else { return false }
                    finished = true
                    return true
                default:
                    // Not a sync frame: stop waiting and let `decode` report it.
                    finished = true
                    return true
                }
            }
            return false
        }
    }

    static func decode(_ stream: Data) throws -> Data {
        switch parse(stream) {
        case .done(let data):
            return data
        case .failed(let message):
            throw ADBError.deviceError("The TV could not read the file: \(message)")
        case .incomplete:
            throw ADBError.protocolViolation("incomplete sync response")
        }
    }

    static func parse(_ stream: Data) -> Outcome {
        let bytes = [UInt8](stream)
        var collected = Data()
        var index = 0
        while index + 8 <= bytes.count {
            let identifier = String(decoding: bytes[index ..< index + 4], as: UTF8.self)
            let size = Int(stream.uint32LE(at: index + 4))
            index += 8
            switch identifier {
            case "DATA":
                guard index + size <= bytes.count else { return .incomplete }
                collected.append(contentsOf: bytes[index ..< index + size])
                index += size
            case "DONE":
                return .done(collected)
            case "FAIL":
                let message = index + size <= bytes.count
                    ? String(decoding: bytes[index ..< index + size], as: UTF8.self)
                    : "unknown error"
                return .failed(message)
            default:
                return .failed("unexpected sync frame '\(identifier)'")
            }
        }
        return .incomplete
    }
}
