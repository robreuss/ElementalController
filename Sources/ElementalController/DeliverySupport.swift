import Foundation

public enum ConnectionDeliveryError: Error {
    case legacyBufferOverflow
    case pendingSendOverflow
    case frameTooLarge
    case connectionClosed
    case connectionTimeout
}

/// A single scheduled main-queue drain, with reserved terminal slots. Removed
/// entries release their closures immediately, even under continuous traffic.
final class LegacyDelivery {
    private struct Entry { let bytes: Int; let callback: () -> Void }
    private let lock = NSLock()
    private var slots: [Entry?] = Array(repeating: nil, count: 1024)
    private var head = 0
    private var count = 0
    private var bytes = 0
    private var scheduled = false
    private var terminal: [() -> Void] = []
    private var terminalGeneration: UInt64 = 0
    private var countLimit = 1024
    private var bytesLimit = 32 * 1024 * 1024
    var bufferLimit: Int {
        get { lock.lock(); defer { lock.unlock() }; return countLimit }
        set {
            lock.lock(); defer { lock.unlock() }
            countLimit = max(1, newValue)
            if countLimit > slots.count {
                var replacement: [Entry?] = Array(repeating: nil, count: countLimit)
                for offset in 0..<count { replacement[offset] = slots[(head + offset) % slots.count] }
                slots = replacement; head = 0
            }
        }
    }
    var byteLimit: Int {
        get { lock.lock(); defer { lock.unlock() }; return bytesLimit }
        set { lock.lock(); bytesLimit = max(1, newValue); lock.unlock() }
    }

    func enqueue(byteCount: Int, generation: UInt64, terminal: Bool, _ callback: @escaping () -> Void) -> Bool {
        lock.lock()
        if terminal {
            // A new generation fences the previous terminal callbacks. Ordinary
            // retirement needs at most device + service notifications. Reject
            // unexpected excess explicitly, instead of silently losing them.
            if terminalGeneration != generation { self.terminal.removeAll(); terminalGeneration = generation }
            guard self.terminal.count < 4 else { lock.unlock(); return false }
            self.terminal.append(callback)
        } else {
            let retainedBytes = max(0, byteCount)
            guard count < countLimit, retainedBytes <= bytesLimit - bytes else {
                lock.unlock(); return false
            }
            slots[(head + count) % slots.count] = Entry(bytes: retainedBytes, callback: callback)
            count += 1; bytes += retainedBytes
        }
        let needsSchedule = !scheduled
        scheduled = true
        lock.unlock()
        if needsSchedule { DispatchQueue.main.async { self.drain() } }
        return true
    }

    private func drain() {
        for _ in 0..<128 {
            lock.lock()
            if count > 0 {
                let entry = slots[head]!
                slots[head] = nil; head = (head + 1) % slots.count
                count -= 1; bytes -= entry.bytes
                lock.unlock(); entry.callback()
            } else if !terminal.isEmpty {
                let callback = terminal.removeFirst(); lock.unlock(); callback()
            } else {
                scheduled = false; lock.unlock(); return
            }
        }
        DispatchQueue.main.async { self.drain() }
    }
}

/// One bounded worker per Device. Budgets include the currently executing write,
/// so a blocked peer cannot accumulate unbounded closures, frames, or threads.
final class BoundedTransportSender {
    private struct Entry { let bytes: Int; let operation: () -> Void }
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "net.simplyformed.transport.sender")
    private var slots: [Entry?] = Array(repeating: nil, count: 256)
    private var head = 0
    private var queuedCount = 0
    private var outstandingCount = 0
    private var outstandingBytes = 0
    private var running = false
    private let byteLimit = 64 * 1024 * 1024

    func submit(byteCount: Int, operation: @escaping () -> Void) -> Bool {
        let retainedBytes = max(0, byteCount)
        lock.lock()
        guard outstandingCount < slots.count, retainedBytes <= byteLimit - outstandingBytes else {
            lock.unlock(); return false
        }
        slots[(head + queuedCount) % slots.count] = Entry(bytes: retainedBytes, operation: operation)
        queuedCount += 1; outstandingCount += 1; outstandingBytes += retainedBytes
        if !running {
            running = true
            queue.async { self.drain() }
        }
        lock.unlock()
        return true
    }

    private func drain() {
        while true {
            lock.lock()
            guard queuedCount > 0 else { running = false; lock.unlock(); return }
            let entry = slots[head]!
            slots[head] = nil; head = (head + 1) % slots.count; queuedCount -= 1
            lock.unlock()
            entry.operation()
            lock.lock()
            outstandingCount -= 1; outstandingBytes -= entry.bytes
            lock.unlock()
        }
    }
}

final class AsyncTransportOperation {
    private let lock = NSLock()
    private var cancelled = false
    private var finished = false
    private var result: Error?
    private var continuation: CheckedContinuation<Void, Error>?

    func install(_ continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        if finished {
            let error = result; lock.unlock()
            if let error = error { continuation.resume(throwing: error) } else { continuation.resume() }
        } else { self.continuation = continuation; lock.unlock() }
    }
    func cancel() {
        lock.lock()
        cancelled = true
        guard !finished else { lock.unlock(); return }
        finished = true; result = CancellationError()
        let continuation = self.continuation; self.continuation = nil
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func begin() throws { if isCancelled { throw CancellationError() } }
    func finish(_ error: Error? = nil) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true; result = error
        let continuation = self.continuation; self.continuation = nil
        lock.unlock()
        if let error = error { continuation?.resume(throwing: error) } else { continuation?.resume() }
    }
}

final class AsyncConnectionWaiter {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var finished = false
    private var result: Error?
    private var token: ReceptionObservation?
    private weak var attemptDevice: ServerDevice?
    private var attemptConnector: TCPClientConnector?
    private var attemptGeneration: UInt64 = 0
    var observation: ReceptionObservation? {
        get { lock.lock(); defer { lock.unlock() }; return token }
        set {
            lock.lock()
            if finished { lock.unlock(); newValue?.cancel(); return }
            token = newValue; lock.unlock()
        }
    }
    var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }
    func install(_ continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        if finished {
            let error = result; lock.unlock()
            if let error = error { continuation.resume(throwing: error) } else { continuation.resume() }
        } else { self.continuation = continuation; lock.unlock() }
    }

    /// The caller holds Device.stateLock while creating the attempt and calling
    /// this method. If cancellation already won, caller retires that exact attempt.
    func installAttempt(device: ServerDevice, connector: TCPClientConnector) -> Bool {
        let generation = device.connectionGeneration
        lock.lock(); defer { lock.unlock() }
        guard !finished else { return false }
        attemptDevice = device; attemptConnector = connector; attemptGeneration = generation
        return true
    }

    func accepts(_ reception: Reception) -> Bool {
        lock.lock()
        let device = attemptDevice; let generation = attemptGeneration; let active = !finished
        lock.unlock()
        guard active, let device = device else { return false }
        // Identity survives a terminal event clearing the active connector.
        guard reception.generation == generation else { return false }
        switch reception.kind {
        case .disconnected, .connectFailed: return true
        case .connected: return device.connectionGeneration == generation
        default: return false
        }
    }
    func finish(_ error: Error?, retire: Bool = false) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true; result = error
        let continuation = self.continuation; self.continuation = nil
        let observation = token; token = nil
        let device = attemptDevice; let connector = attemptConnector
        attemptDevice = nil; attemptConnector = nil
        lock.unlock()
        observation?.cancel()
        if retire, let device = device, let connector = connector {
            // Cancellation handlers can run on the UI executor. Fence connector
            // installation immediately, then retire bounded socket work away from it.
            connector.cancel()
            DispatchQueue.global(qos: .userInitiated).async {
                device.stateLock.lock()
                if device.tcpClientConnector === connector { device.disconnect() }
                device.stateLock.unlock()
            }
        }
        if let error = error { continuation?.resume(throwing: error) } else { continuation?.resume() }
    }
}
