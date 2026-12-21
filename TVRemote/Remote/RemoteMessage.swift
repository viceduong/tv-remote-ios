//
//  RemoteMessage.swift
//  TVRemote
//
//  The remote-session protobuf, both directions, with the field numbers spelled out.
//
//  Layout is from the Android TV Remote Service v7.00.999235495 that this BRAVIA runs, dumped
//  from the reference client's descriptors (`remotemessage_pb2`) rather than guessed from the
//  protocol write-ups, several of which stop at the older field set. The additions that matter
//  here are `remote_start` (40) for power state and `remote_set_volume_level` (50) for an
//  absolute volume, which the write-ups do not have.
//
//  Every field number below was read out of the installed service's own descriptor table. The
//  ones that are easy to mis-remember are called out where they are used.
//

import Foundation

/// A bitmask, not an enum: the TV sends what it supports and the client answers with the
/// intersection, so both are sets rather than one choice.
struct RemoteFeature: OptionSet, Equatable {
    let rawValue: UInt32

    static let ping = RemoteFeature(rawValue: 1 << 0)
    static let key = RemoteFeature(rawValue: 1 << 1)
    /// Text entry. Deliberately not requested by default: while any client holds it the TV
    /// routes input through a bridge input method, and it only lets go when the last client
    /// that asked for it leaves.
    static let ime = RemoteFeature(rawValue: 1 << 2)
    static let voice = RemoteFeature(rawValue: 1 << 3)
    static let power = RemoteFeature(rawValue: 1 << 5)
    static let volume = RemoteFeature(rawValue: 1 << 6)
    static let appLink = RemoteFeature(rawValue: 1 << 9)

    /// What this app asks for. IME is excluded on purpose — see above — and voice needs an
    /// audio pipeline this app does not have.
    static let requested: RemoteFeature = [.ping, .key, .power, .volume, .appLink]
}

/// How long a key is held. The TV rejects direction 0, so `short` is 3, not 0 — the one enum
/// value that reads backwards.
enum RemoteDirection: Int32 {
    case startLong = 1
    case endLong = 2
    case short = 3
}

/// Volume as the TV reports it, which is the only trustworthy source: the TV coalesces
/// updates while its ramp runs, so "I sent volume-up" is not evidence that the level moved.
struct TVVolume: Equatable {
    let level: Int32
    let max: Int32
    let muted: Bool
}

struct TVRemoteDevice: Equatable {
    let vendor: String
    let model: String
    let appVersion: String

    var summary: String {
        [vendor, model].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// One decoded message from the TV. Everything the session reacts to is here; anything the
/// protocol can send that this app does not act on is `.unhandled` rather than an error,
/// because a newer TV is allowed to say more than this app knows.
enum RemoteEvent: Equatable {
    case configure(features: RemoteFeature, device: TVRemoteDevice)
    case setActive(active: Int32)
    case start(started: Bool)
    case volume(TVVolume)
    case currentApp(package: String, imeCounter: Int32, fieldCounter: Int32)
    case pingRequest(val1: Int32)
    /// The TV refused something and named the message it would not take. It does not by itself
    /// end the session: the reference client logs it and keeps reading, and the socket closes on
    /// the TV's own terms, so the pump surfaces this as a note and keeps going.
    case refused(String)
    case unhandled(field: UInt32)
}

enum RemoteMessage {
    // Top-level field numbers.
    enum Field {
        static let configure: UInt32 = 1
        static let setActive: UInt32 = 2
        static let error: UInt32 = 3
        static let pingRequest: UInt32 = 8
        static let pingResponse: UInt32 = 9
        static let keyInject: UInt32 = 10
        static let imeKeyInject: UInt32 = 20
        static let imeBatchEdit: UInt32 = 21
        static let imeShowRequest: UInt32 = 22
        static let start: UInt32 = 40
        static let setVolumeLevel: UInt32 = 50
        static let adjustVolumeLevel: UInt32 = 51
        static let appLink: UInt32 = 90
    }

    /// The reply to the TV's configure: what we want, and who we are.
    ///
    /// `unknown1`/`unknown2` are not optional garnish — the TV stops the handshake when the
    /// crossing configure lacks them, and the reference client hardcodes 1 and "1". They are
    /// fields 3 and 4 of `RemoteDeviceInfo`, not 1 and 2: 1 is `model` and 2 is `vendor`, so
    /// writing a varint into 1 puts a wire-type mismatch in front of the TV's parser instead of
    /// an identity. `model` and `vendor` are left empty, as the reference client leaves them —
    /// the TV does not use this side's name.
    static func configure(_ features: RemoteFeature) -> Data {
        var device = ProtoWriter()
        device.int32(3, 1)                       // unknown1
        device.string(4, "1")                     // unknown2
        device.string(5, "atvremote")             // package_name
        device.string(6, "1.0.0")                 // app_version

        var body = ProtoWriter()
        body.int32(1, Int32(bitPattern: features.rawValue))
        body.message(2, device)
        return wrap(Field.configure, body)
    }

    /// The answer to the TV's set-active, with the same mask. The TV reads this as "this
    /// client is ready"; without it, key injections are ignored.
    static func setActive(_ features: RemoteFeature) -> Data {
        var body = ProtoWriter()
        body.int32(1, Int32(bitPattern: features.rawValue))
        return wrap(Field.setActive, body)
    }

    static func key(_ code: Int32, direction: RemoteDirection = .short) -> Data {
        var body = ProtoWriter()
        body.int32(1, code)
        body.int32(2, direction.rawValue)
        return wrap(Field.keyInject, body)
    }

    /// Echoes the TV's ping value back. The TV pings every five seconds, drops a client after
    /// three late answers, and takes a missing answer as one.
    static func pingResponse(val1: Int32) -> Data {
        var body = ProtoWriter()
        body.int32(1, val1)
        return wrap(Field.pingResponse, body)
    }

    // No volume builder: the protocol has two volume messages and this TV honours neither.
    // `remote_set_volume_level` (50) is accepted and ignored — the level did not move when asked
    // for 9 or for 8, with or without `volume_max`, while key codes 24/25/164 did move it — and
    // `RemoteAdjustVolumeLevel` (51) carries no fields in the service's own descriptor, so there
    // is nothing to put in it. Volume goes out as key presses; see `VolumeAdjustment`.

    /// An app link: a URI, optionally with the package that should handle it.
    ///
    /// The TV only accepts URIs here — a bare package name, an `intent:` URI or a `market://`
    /// URI without `launch?id=` is answered with a protocol error and a disconnect. A package
    /// is still launchable, through the store's own launch URL, which is what `launch(appID:)`
    /// builds: the reference client prefixes exactly that and nothing else.
    static func appLink(_ url: String, package: String? = nil) -> Data {
        var body = ProtoWriter()
        body.string(1, url)
        if let package { body.string(2, package) }
        return wrap(Field.appLink, body)
    }

    /// Launches an installed app by package name, via the store launch URL.
    static func launch(appID: String) -> Data {
        appLink("market://launch?id=\(appID)")
    }

    // MARK: - Decoding

    /// Decodes one message body into the single branch it carries.
    ///
    /// The TV sets exactly one top-level field per message; when it sets none (or only one
    /// this app does not model) the result is `.unhandled` carrying the field number, so a
    /// log line can say what arrived without a hex dump.
    static func parse(_ body: Data) throws -> RemoteEvent {
        var reader = ProtoReader(body)
        while let field = try reader.next() {
            switch field.number {
            case Field.configure:
                return try parseConfigure(field.message)
            case Field.setActive:
                return .setActive(active: try firstInt32(1, in: field.message))
            case Field.error:
                return .refused(try describeRefusal(field.message))
            case Field.pingRequest:
                return .pingRequest(val1: try firstInt32(1, in: field.message))
            case Field.imeKeyInject:
                let ime = field.message
                var package = ""
                var counter: Int32 = 0
                var fieldCounter: Int32 = 0
                var imeReader = ime
                while let inner = try imeReader.next() {
                    switch inner.number {
                    case 1:                     // app_info
                        var app = inner.message
                        while let item = try app.next() {
                            switch item.number {
                            case 12: package = item.string
                            case 1: counter = item.int32
                            default: break
                            }
                        }
                    case 2:                     // text_field_status
                        var status = inner.message
                        while let item = try status.next() {
                            if item.number == 1 { fieldCounter = item.int32 }
                        }
                    default: break
                    }
                }
                return .currentApp(package: package, imeCounter: counter, fieldCounter: fieldCounter)
            case Field.start:
                return .start(started: try firstBool(1, in: field.message))
            case Field.setVolumeLevel:
                var body = field.message
                var level: Int32 = 0
                var maximum: Int32 = 0
                var muted = false
                while let item = try body.next() {
                    switch item.number {
                    case 6: maximum = item.int32
                    case 7: level = item.int32
                    case 8: muted = item.bool
                    default: break
                    }
                }
                return .volume(TVVolume(level: level, max: maximum, muted: muted))
            default:
                return .unhandled(field: field.number)
            }
        }
        return .unhandled(field: 0)
    }

    private static func parseConfigure(_ body: ProtoReader) throws -> RemoteEvent {
        var reader = body
        var mask: UInt32 = 0
        var vendor = ""
        var model = ""
        var appVersion = ""
        while let field = try reader.next() {
            switch field.number {
            case 1:
                mask = UInt32(bitPattern: field.int32)
            case 2:
                var device = field.message
                while let item = try device.next() {
                    switch item.number {
                    case 1: model = item.string
                    case 2: vendor = item.string
                    case 6: appVersion = item.string
                    default: break
                    }
                }
            default:
                break
            }
        }
        return .configure(features: RemoteFeature(rawValue: mask),
                          device: TVRemoteDevice(vendor: vendor, model: model, appVersion: appVersion))
    }

    /// `RemoteError` carries a bool and a copy of the offending message, not a code — so the
    /// useful part is which message was refused. Saying "the TV refused set_volume_level" is
    /// actionable; "error" is not.
    private static func describeRefusal(_ body: ProtoReader) throws -> String {
        var reader = body
        var refused: UInt32 = 0
        while let field = try reader.next() {
            guard field.number == 2 else { continue }
            var inner = field.message
            if let first = try inner.next() { refused = first.number }
        }
        return "the TV refused \(name(of: refused))"
    }

    private static func name(of field: UInt32) -> String {
        switch field {
        case Field.configure: return "configure"
        case Field.setActive: return "set_active"
        case Field.error: return "error"
        case Field.pingRequest: return "ping_request"
        case Field.pingResponse: return "ping_response"
        case Field.keyInject: return "key_inject"
        case Field.imeKeyInject: return "ime_key_inject"
        case Field.imeBatchEdit: return "ime_batch_edit"
        case Field.imeShowRequest: return "ime_show_request"
        case Field.start: return "start"
        case Field.setVolumeLevel: return "set_volume_level"
        case Field.adjustVolumeLevel: return "adjust_volume_level"
        case Field.appLink: return "app_link_launch_request"
        default: return "message \(field)"
        }
    }

    /// The first field with this number, wherever it sits in the body. Not `where` on the
    /// `while` condition: that would end the loop at the first field of any other number.
    private static func firstInt32(_ number: UInt32, in reader: ProtoReader) throws -> Int32 {
        var reader = reader
        while let field = try reader.next() {
            if field.number == number { return field.int32 }
        }
        return 0
    }

    private static func firstBool(_ number: UInt32, in reader: ProtoReader) throws -> Bool {
        var reader = reader
        while let field = try reader.next() {
            if field.number == number { return field.bool }
        }
        return false
    }

    /// Puts a body inside its top-level field, which every message needs: the TV reads the
    /// outer tag to know what it was sent.
    private static func wrap(_ field: UInt32, _ body: ProtoWriter) -> Data {
        var message = ProtoWriter()
        message.message(field, body)
        return message.bytes
    }
}
