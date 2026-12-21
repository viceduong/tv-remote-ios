//
//  InboxTests.swift
//  TVRemoteTests
//
//  The read loop arms a deadline for every message it waits for. Those timers outlive the wait
//  that armed them, and they used to expire whichever waiter was pending when they fired rather
//  than the one they belonged to. With the TV pinging every five seconds the pump is almost
//  always waiting, so the first receive's thirty-second timer ended a live session and the app
//  reported the connection dropping again and again.
//

import Foundation
import XCTest
@testable import TVRemote

final class InboxTests: XCTestCase {

    func testAnAnsweredDeadlineDoesNotExpireTheNextReceive() async throws {
        let inbox = MessageInbox()

        let first = Task { try await inbox.next(timeout: 0.4) }
        try await Task.sleep(nanoseconds: 50_000_000)
        inbox.push(Data([0x01]))
        let firstValue = try await first.value
        XCTAssertEqual(firstValue, Data([0x01]))

        // The 0.4 s deadline armed by the first receive is still ticking. A second receive
        // started before it fires must not be the one it ends.
        let second = Task { try await inbox.next(timeout: 5) }
        try await Task.sleep(nanoseconds: 500_000_000)
        inbox.push(Data([0x02]))
        let secondValue = try await second.value
        XCTAssertEqual(secondValue, Data([0x02]))
    }

    func testASilentReceiveStillExpires() async {
        let inbox = MessageInbox()
        do {
            _ = try await inbox.next(timeout: 0.05)
            XCTFail("a receive with nothing to read must not return")
        } catch {
            XCTAssertEqual(error as? LinkError, .timeout("the TV did not answer in time"), "\(error)")
        }
    }

    func testAReceiveWithoutADeadlineWaitsThroughSilence() async throws {
        let inbox = MessageInbox()
        let waiting = Task { try await inbox.next(timeout: nil) }
        try await Task.sleep(nanoseconds: 300_000_000)
        inbox.push(Data([0x03]))
        let value = try await waiting.value
        XCTAssertEqual(value, Data([0x03]))
    }

    func testAFailedInboxRepeatsTheFailure() async throws {
        let inbox = MessageInbox()
        let waiting = Task { try await inbox.next(timeout: 5) }
        try await Task.sleep(nanoseconds: 30_000_000)
        inbox.fail(LinkError.closed("the TV hung up"))
        do {
            _ = try await waiting.value
            XCTFail("a closed link must not hand out a message")
        } catch {
            XCTAssertEqual(error as? LinkError, .closed("the TV hung up"))
        }
    }
}
