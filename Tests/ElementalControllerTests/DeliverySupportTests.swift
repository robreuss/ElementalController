import XCTest
@testable import ElementalController

final class DeliverySupportTests: XCTestCase {
    func testSenderCountBudgetIncludesInFlightOperation() {
        let sender = BoundedTransportSender()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let completed = expectation(description: "all admitted operations finish")
        completed.expectedFulfillmentCount = 256
        XCTAssertTrue(sender.submit(byteCount: 1) {
            entered.signal(); _ = release.wait(timeout: .now() + 5); completed.fulfill()
        })
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        for _ in 0..<255 {
            XCTAssertTrue(sender.submit(byteCount: 1) { completed.fulfill() })
        }
        XCTAssertFalse(sender.submit(byteCount: 1) { XCTFail("overflow operation must never execute") })
        release.signal()
        wait(for: [completed], timeout: 3)
    }

    func testSenderByteBudgetIncludesInFlightOperation() {
        let sender = BoundedTransportSender()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let completed = expectation(description: "large admitted operation finishes")
        // The budget is tested without allocating an unnecessary 64 MiB fixture.
        XCTAssertTrue(sender.submit(byteCount: 64 * 1024 * 1024) {
            entered.signal(); _ = release.wait(timeout: .now() + 5); completed.fulfill()
        })
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        XCTAssertFalse(sender.submit(byteCount: 1) { XCTFail("byte overflow must never execute") })
        release.signal()
        wait(for: [completed], timeout: 3)
    }

    func testQueuedSendCancellationResumesBeforeBlockedPredecessorFinishes() {
        let sender = BoundedTransportSender()
        let predecessorEntered = DispatchSemaphore(value: 0)
        let releasePredecessor = DispatchSemaphore(value: 0)
        XCTAssertTrue(sender.submit(byteCount: 1) {
            predecessorEntered.signal(); _ = releasePredecessor.wait(timeout: .now() + 5)
        })
        XCTAssertEqual(predecessorEntered.wait(timeout: .now() + 2), .success)
        let operation = AsyncTransportOperation()
        let queued = DispatchSemaphore(value: 0)
        let cancelled = DispatchSemaphore(value: 0)
        let drained = expectation(description: "cancelled queued entry drains without writing")
        let task = Task.detached {
            do {
                try await withTaskCancellationHandler(handler: { operation.cancel() }, operation: {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        operation.install(continuation)
                        XCTAssertTrue(sender.submit(byteCount: 1) {
                            do {
                                try operation.begin()
                                XCTFail("cancelled queued operation must not write")
                                operation.finish()
                            } catch { operation.finish(error) }
                            drained.fulfill()
                        })
                        queued.signal()
                    }
                })
                XCTFail("cancelled operation must throw")
            } catch is CancellationError { cancelled.signal() }
            catch { XCTFail("unexpected error: \(error)") }
        }
        XCTAssertEqual(queued.wait(timeout: .now() + 2), .success)
        task.cancel()
        // The predecessor remains blocked here: cancellation cannot wait for it.
        XCTAssertEqual(cancelled.wait(timeout: .now() + 2), .success)
        releasePredecessor.signal()
        wait(for: [drained], timeout: 3)
    }

    func testCancellationBeforeContinuationInstallationStillResumesExactlyOnce() {
        let operation = AsyncTransportOperation()
        operation.cancel()
        let completed = expectation(description: "early cancellation resumes later continuation")
        Task.detached {
            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    operation.install(continuation)
                    operation.finish() // Losing completion cannot resume it a second time.
                }
                XCTFail("early cancellation must throw")
            } catch is CancellationError { completed.fulfill() }
            catch { XCTFail("unexpected error: \(error)") }
        }
        wait(for: [completed], timeout: 3)
    }

    private final class RetainedToken {}
    private final class WeakToken { weak var value: RetainedToken? }

    func testLegacyDrainReleasesPoppedClosureBeforeQueueEmpties() {
        let delivery = LegacyDelivery()
        let weakToken = WeakToken()
        let queued = DispatchSemaphore(value: 0)
        let delivered = expectation(description: "three ordered callbacks")
        delivered.expectedFulfillmentCount = 3
        DispatchQueue.global().async {
            let token = RetainedToken()
            weakToken.value = token
            XCTAssertTrue(delivery.enqueue(byteCount: 1, generation: 1, terminal: false) { [token] in
                _ = token
                XCTAssertTrue(Thread.isMainThread)
                delivered.fulfill()
            })
            XCTAssertTrue(delivery.enqueue(byteCount: 1, generation: 1, terminal: false) {
                // A third callback is still queued. The first closure must already
                // have released its token without waiting for an empty queue.
                XCTAssertNil(weakToken.value)
                delivered.fulfill()
            })
            XCTAssertTrue(delivery.enqueue(byteCount: 1, generation: 1, terminal: false) { delivered.fulfill() })
            queued.signal()
        }
        XCTAssertEqual(queued.wait(timeout: .now() + 2), .success)
        wait(for: [delivered], timeout: 3)
    }

    func testLegacyCallbacksAlwaysDeferBeyondSubmittingStack() {
        let delivery = LegacyDelivery()
        let delivered = expectation(description: "callback deferred beyond state owner")
        var submissionReturned = false
        XCTAssertTrue(delivery.enqueue(byteCount: 0, generation: 1, terminal: false) {
            XCTAssertTrue(submissionReturned)
            XCTAssertTrue(Thread.isMainThread)
            delivered.fulfill()
        })
        submissionReturned = true
        wait(for: [delivered], timeout: 3)
    }

    func testOversizedEventTerminatesAlreadyWaitingAsyncConsumer() {
        let hub = ReceptionHub()
        let stream = hub.stream(bufferLimit: 2, byteLimit: 160)
        let completed = expectation(description: "oversized event rejects direct delivery")
        Task.detached {
            var iterator = stream.makeAsyncIterator()
            do {
                _ = try await iterator.next()
                XCTFail("oversized event must not bypass the stream byte limit")
            } catch ReceptionError.bufferOverflow { completed.fulfill() }
            catch { XCTFail("unexpected error: \(error)") }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while !stream.isAwaitingNext && ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.001)
        }
        XCTAssertTrue(stream.isAwaitingNext)
        hub.publish(Reception(deviceID: UUID(), generation: 1, sequence: 1,
            receivedAtUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds,
            kind: .value(identifier: 1, value: .data(Data(count: 100))), transport: .tcp))
        wait(for: [completed], timeout: 3)
    }

}
