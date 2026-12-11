//
//  DeadlineTests.swift
//  TVRemoteTests
//
//  `after(_:perform:)` is the one piece of scheduling every timeout in the adb session
//  stands on, and getting it wrong is invisible: the connection simply never opened, and
//  the only symptom was "Connection error: … (Network.NWError error 0.)" on the phone.
//
//  The bug it replaces was `try? await Task.sleep(…); body()`, which runs the body the
//  instant the owner cancels the task — so `defer { watchdog.cancel() }` cancelled the
//  socket the watchdog was guarding. These tests pin both halves of the contract.
//

import XCTest
@testable import TVRemote

final class DeadlineTests: XCTestCase {

    /// A counter the deadline can bump from whatever thread the task runs on.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func bump() {
            lock.lock()
            count += 1
            lock.unlock()
        }

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }
    }

    func testCancellingTheDeadlineNeverRunsTheBody() async throws {
        let counter = Counter()
        let task = after(5) { counter.bump() }

        task.cancel()
        await task.value

        // Give a body that ignored cancellation every chance to run late, then fail loudly:
        // a cancelled deadline that still fires cancels the connection it was protecting.
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(counter.value, 0, "a cancelled deadline must not run its body")
    }

    func testTheBodyRunsOnceWhenTheDeadlineElapses() async {
        let counter = Counter()
        let task = after(0.05) { counter.bump() }

        await task.value

        XCTAssertEqual(counter.value, 1, "an elapsed deadline must run its body exactly once")
    }

    func testCancellingAfterTheBodyRanDoesNotRunItTwice() async {
        let counter = Counter()
        let task = after(0.02) { counter.bump() }

        await task.value
        task.cancel()
        await task.value

        XCTAssertEqual(counter.value, 1, "cancelling a finished deadline must be a no-op")
    }
}
