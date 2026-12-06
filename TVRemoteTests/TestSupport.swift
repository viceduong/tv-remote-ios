//
//  TestSupport.swift
//  TVRemoteTests
//
//  Small helpers shared by the test files. Nothing here touches the network or a TV: the
//  point of this suite is that everything it covers is pure and therefore provable off-device.
//

import Foundation

/// Hex literals read better than byte arrays for wire formats.
func hexData(_ hex: String) -> Data {
    var cleaned = hex.filter { !$0.isWhitespace }
    if cleaned.count % 2 == 1 { cleaned = "0" + cleaned }
    var bytes = [UInt8]()
    bytes.reserveCapacity(cleaned.count / 2)
    var index = cleaned.startIndex
    while index < cleaned.endIndex {
        let next = cleaned.index(index, offsetBy: 2)
        guard let byte = UInt8(cleaned[index ..< next], radix: 16) else {
            fatalError("not hex: \(cleaned[index ..< next])")
        }
        bytes.append(byte)
        index = next
    }
    return Data(bytes)
}

func hexString(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}
