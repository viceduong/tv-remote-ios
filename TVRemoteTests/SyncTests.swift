//
//  SyncTests.swift
//  TVRemoteTests
//
//  The `sync:` stream, which is how a screenshot actually reaches the phone. Two separate
//  pieces are covered: the `RECV` request that starts a pull, and the termination scanner
//  that decides when a pull is over — the latter is the one with a real failure mode,
//  because it is consulted once per WRTE and must not answer early on a chunk boundary.
//

import XCTest
@testable import TVRemote

final class SyncTests: XCTestCase {

    private func frame(_ name: String, _ body: Data) -> Data {
        var data = Data(name.utf8)
        data.appendLittleEndian(UInt32(body.count))
        data.append(body)
        return data
    }

    // MARK: - Requests

    func testPullRequestIsTheExactWireBytes() {
        let path = "/data/local/tmp/x.png"
        // "RECV" then a little-endian u32 length then the raw path.
        XCTAssertEqual(hexString(ADBSync.pullRequest(path)),
                       "52454356" + "15000000" + hexString(Data(path.utf8)))
    }

    // MARK: - Parsing

    func testParsesDataThenDone() throws {
        let stream = frame("DATA", Data("hello ".utf8))
            + frame("DATA", Data("world".utf8))
            + frame("DONE", Data())
        XCTAssertEqual(try ADBSync.decode(stream), Data("hello world".utf8))
    }

    func testFailSurfacesTheDevicesMessage() {
        let stream = frame("FAIL", Data("No such file or directory".utf8))
        switch ADBSync.parse(stream) {
        case .failed(let message):
            XCTAssertEqual(message, "No such file or directory")
        default:
            XCTFail("expected .failed")
        }
        XCTAssertThrowsError(try ADBSync.decode(stream))
    }

    func testTruncatedStreamIsIncomplete() {
        let complete = frame("DATA", Data("0123456789".utf8)) + frame("DONE", Data())
        for cut in 1 ..< complete.count {
            switch ADBSync.parse(complete.prefix(cut)) {
            case .incomplete:
                break
            default:
                XCTFail("a stream cut at \(cut) bytes must parse as .incomplete")
            }
        }
    }

    func testUnknownFrameIsReported() {
        let stream = frame("NOPE", Data("x".utf8))
        switch ADBSync.parse(stream) {
        case .failed(let message):
            XCTAssertTrue(message.contains("NOPE"), message)
        default:
            XCTFail("expected .failed")
        }
    }

    // MARK: - Scanner

    func testScannerWaitsForTheFinalFrame() {
        let scanner = ADBSync.Scanner()
        XCTAssertFalse(scanner.isTerminated(Data()))

        let dataFrame = frame("DATA", Data(repeating: 0xAB, count: 4096))
        XCTAssertFalse(scanner.isTerminated(dataFrame))

        // A chunk boundary in the middle of a frame must not read as termination.
        XCTAssertFalse(scanner.isTerminated(dataFrame + Data("DO".utf8)))
        XCTAssertTrue(scanner.isTerminated(dataFrame + frame("DONE", Data())))
    }

    /// The scanner is re-consulted with the *whole* accumulated buffer after every WRTE, so it
    /// must pick up where it left off — and stay finished once it has finished.
    func testScannerIsIncrementalAcrossChunks() {
        let scanner = ADBSync.Scanner()
        var accumulated = Data()
        for index in 0 ..< 5 {
            accumulated.append(frame("DATA", Data(repeating: UInt8(index), count: 1000)))
            XCTAssertFalse(scanner.isTerminated(accumulated), "chunk \(index) is not the end")
        }
        accumulated.append(frame("DONE", Data()))
        XCTAssertTrue(scanner.isTerminated(accumulated))
        XCTAssertTrue(scanner.isTerminated(accumulated), "a finished scanner stays finished")
    }

    func testScannerTreatsAnUnknownFrameAsTerminal() {
        // Stopping early is deliberate: `decode` then reports the protocol violation instead
        // of the pull hanging until its timeout.
        let scanner = ADBSync.Scanner()
        XCTAssertTrue(scanner.isTerminated(frame("NOPE", Data())))
    }

    func testScannerAcceptsAStreamThatArrivesInOnePiece() {
        let scanner = ADBSync.Scanner()
        let stream = frame("DATA", Data("png".utf8)) + frame("DONE", Data())
        XCTAssertTrue(scanner.isTerminated(stream))
    }
}
