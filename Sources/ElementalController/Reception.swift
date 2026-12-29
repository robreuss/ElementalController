import Foundation
import Dispatch

/// A value captured from one wire frame. It never references a mutable Element or Device.
/// Numeric encodings remain little-endian, as on the supported Apple and aarch64 Linux hosts.
public enum ElementValue: Sendable, Equatable {
    case int8(Int8)
    case uint8(UInt8)
    case int16(Int16)
    case uint16(UInt16)
    case int32(Int32)
    case uint32(UInt32)
    case int64(Int64)
    case uint64(UInt64)
    case float(Float)
    case double(Double)
    case string(String)
    case data(Data)
    case bool(Bool)
    case tuple2(Float, Float)
    case tuple3(Float, Float, Float)
    case tuple4(Float, Float, Float, Float)
    case tuple4x4(Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float)

    public var dataType: ElementDataType {
        switch self {
        case .int8: return .Int8
        case .uint8: return .UInt8
        case .int16: return .Int16
        case .uint16: return .UInt16
        case .int32: return .Int32
        case .uint32: return .UInt32
        case .int64: return .Int64
        case .uint64: return .UInt64
        case .float: return .Float
        case .double: return .Double
        case .string: return .String
        case .data: return .Data
        case .bool: return .Bool
        case .tuple2: return .Tuple2Float
        case .tuple3: return .Tuple3Float
        case .tuple4: return .Tuple4Float
        case .tuple4x4: return .Tuple4x4Float
        }
    }

    /// Validates the entire payload before decoding, including fixed-size values and UTF-8.
    public init(dataType: ElementDataType, payload: Data) throws {
        func scalar<T: FixedWidthInteger>(_ type: T.Type) -> T {
            var result: T = 0
            _ = withUnsafeMutableBytes(of: &result) { payload.copyBytes(to: $0) }
            return T(littleEndian: result)
        }
        let expected: Int?
        switch dataType {
        case .Bool, .Int8, .UInt8: expected = 1
        case .Int16, .UInt16: expected = 2
        case .Int32, .UInt32, .Float: expected = 4
        case .Int64, .UInt64, .Double, .Tuple2Float: expected = 8
        case .Tuple3Float: expected = 12
        case .Tuple4Float: expected = 16
        case .Tuple4x4Float: expected = 64
        case .String, .Data: expected = nil
        }
        if let expected = expected, payload.count != expected { throw ReceptionError.invalidPayload }
        func floats(_ count: Int) -> [Float] {
            (0..<count).map { index in
                var bits: UInt32 = 0
                let start = payload.startIndex + index * 4
                _ = withUnsafeMutableBytes(of: &bits) { payload[start..<(start + 4)].copyBytes(to: $0) }
                return Float(bitPattern: UInt32(littleEndian: bits))
            }
        }
        switch dataType {
        case .Int8: self = .int8(scalar(Int8.self))
        case .UInt8: self = .uint8(scalar(UInt8.self))
        case .Int16: self = .int16(scalar(Int16.self))
        case .UInt16: self = .uint16(scalar(UInt16.self))
        case .Int32: self = .int32(scalar(Int32.self))
        case .UInt32: self = .uint32(scalar(UInt32.self))
        case .Int64: self = .int64(scalar(Int64.self))
        case .UInt64: self = .uint64(scalar(UInt64.self))
        case .Float: self = .float(Float(bitPattern: scalar(UInt32.self)))
        case .Double: self = .double(Double(bitPattern: scalar(UInt64.self)))
        case .String:
            guard let value = String(data: payload, encoding: .utf8) else { throw ReceptionError.invalidPayload }
            self = .string(value)
        case .Data: self = .data(payload)
        case .Bool:
            guard let byte = payload.first, byte <= 1 else { throw ReceptionError.invalidPayload }
            self = .bool(byte == 1)
        case .Tuple2Float:
            let v = floats(2); self = .tuple2(v[0], v[1])
        case .Tuple3Float:
            let v = floats(3); self = .tuple3(v[0], v[1], v[2])
        case .Tuple4Float:
            let v = floats(4); self = .tuple4(v[0], v[1], v[2], v[3])
        case .Tuple4x4Float:
            let v = floats(16); self = .tuple4x4(v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8], v[9], v[10], v[11], v[12], v[13], v[14], v[15])
        }
    }

    public func serialized() -> Data {
        func bytes<T: FixedWidthInteger>(_ value: T) -> Data {
            var value = value.littleEndian
            return withUnsafeBytes(of: &value) { Data($0) }
        }
        func floatBytes(_ values: [Float]) -> Data {
            var result = Data()
            for value in values { result.append(bytes(value.bitPattern)) }
            return result
        }
        switch self {
        case .int8(let value): return bytes(value)
        case .uint8(let value): return bytes(value)
        case .int16(let value): return bytes(value)
        case .uint16(let value): return bytes(value)
        case .int32(let value): return bytes(value)
        case .uint32(let value): return bytes(value)
        case .int64(let value): return bytes(value)
        case .uint64(let value): return bytes(value)
        case .float(let value): return bytes(value.bitPattern)
        case .double(let value): return bytes(value.bitPattern)
        case .string(let value): return Data(value.utf8)
        case .data(let value): return value
        case .bool(let value): return Data([value ? 1 : 0])
        case .tuple2(let v0, let v1): return floatBytes([v0, v1])
        case .tuple3(let v0, let v1, let v2): return floatBytes([v0, v1, v2])
        case .tuple4(let v0, let v1, let v2, let v3): return floatBytes([v0, v1, v2, v3])
        case .tuple4x4(let v0, let v1, let v2, let v3, let v4, let v5, let v6, let v7, let v8, let v9, let v10, let v11, let v12, let v13, let v14, let v15): return floatBytes([v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15])
        }
    }

    internal init?(any: Any?, dataType: ElementDataType) {
        switch dataType {
        case .Int8: guard let v = any as? Int8 else { return nil }; self = .int8(v)
        case .UInt8: guard let v = any as? UInt8 else { return nil }; self = .uint8(v)
        case .Int16: guard let v = any as? Int16 else { return nil }; self = .int16(v)
        case .UInt16: guard let v = any as? UInt16 else { return nil }; self = .uint16(v)
        case .Int32: guard let v = any as? Int32 else { return nil }; self = .int32(v)
        case .UInt32: guard let v = any as? UInt32 else { return nil }; self = .uint32(v)
        case .Int64: guard let v = any as? Int64 else { return nil }; self = .int64(v)
        case .UInt64: guard let v = any as? UInt64 else { return nil }; self = .uint64(v)
        case .Float: guard let v = any as? Float else { return nil }; self = .float(v)
        case .Double: guard let v = any as? Double else { return nil }; self = .double(v)
        case .String: guard let v = any as? String else { return nil }; self = .string(v)
        case .Data: guard let v = any as? Data else { return nil }; self = .data(v)
        case .Bool: guard let v = any as? Bool else { return nil }; self = .bool(v)
        case .Tuple2Float:
            guard let v = any as? (Float, Float) else { return nil }
            self = .tuple2(v.0, v.1)
        case .Tuple3Float:
            guard let v = any as? (Float, Float, Float) else { return nil }
            self = .tuple3(v.0, v.1, v.2)
        case .Tuple4Float:
            guard let v = any as? (Float, Float, Float, Float) else { return nil }
            self = .tuple4(v.0, v.1, v.2, v.3)
        case .Tuple4x4Float:
            guard let v = any as? (Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float) else { return nil }
            self = .tuple4x4(v.0, v.1, v.2, v.3, v.4, v.5, v.6, v.7, v.8, v.9, v.10, v.11, v.12, v.13, v.14, v.15)
        }
    }

    internal var anyValue: Any {
        switch self {
        case .int8(let v): return v
        case .uint8(let v): return v
        case .int16(let v): return v
        case .uint16(let v): return v
        case .int32(let v): return v
        case .uint32(let v): return v
        case .int64(let v): return v
        case .uint64(let v): return v
        case .float(let v): return v
        case .double(let v): return v
        case .string(let v): return v
        case .data(let v): return v
        case .bool(let v): return v
        case .tuple2(let v0, let v1): return (v0, v1)
        case .tuple3(let v0, let v1, let v2): return (v0, v1, v2)
        case .tuple4(let v0, let v1, let v2, let v3): return (v0, v1, v2, v3)
        case .tuple4x4(let v0, let v1, let v2, let v3, let v4, let v5, let v6, let v7, let v8, let v9, let v10, let v11, let v12, let v13, let v14, let v15): return (v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15)
        }
    }

    public var int8Value: Int8? { if case .int8(let value) = self { return value }; return nil }

    public var uint8Value: UInt8? { if case .uint8(let value) = self { return value }; return nil }

    public var int16Value: Int16? { if case .int16(let value) = self { return value }; return nil }

    public var uint16Value: UInt16? { if case .uint16(let value) = self { return value }; return nil }

    public var int32Value: Int32? { if case .int32(let value) = self { return value }; return nil }

    public var uint32Value: UInt32? { if case .uint32(let value) = self { return value }; return nil }

    public var int64Value: Int64? { if case .int64(let value) = self { return value }; return nil }

    public var uint64Value: UInt64? { if case .uint64(let value) = self { return value }; return nil }

    public var floatValue: Float? { if case .float(let value) = self { return value }; return nil }

    public var doubleValue: Double? { if case .double(let value) = self { return value }; return nil }

    public var stringValue: String? { if case .string(let value) = self { return value }; return nil }

    public var dataValue: Data? { if case .data(let value) = self { return value }; return nil }

    public var boolValue: Bool? { if case .bool(let value) = self { return value }; return nil }

    internal var retainedByteCount: Int {
        switch self {
        case .string(let value): return value.utf8.count
        case .data(let value): return value.count
        default: return 64
        }
    }
}

/// A local observation, not a remote acknowledgement. Uptime is monotonic on this host.
public struct Reception: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case value(identifier: Int8, value: ElementValue)
        case connected
        case disconnected
        case connectFailed
    }
    public enum Transport: Sendable, Equatable { case tcp, udp, local }
    public let deviceID: UUID
    public let generation: UInt64
    public let sequence: UInt64
    public let receivedAtUptimeNanoseconds: UInt64
    public let kind: Kind
    public let transport: Transport

    public init(deviceID: UUID, generation: UInt64, sequence: UInt64,
                receivedAtUptimeNanoseconds: UInt64, kind: Kind, transport: Transport) {
        self.deviceID = deviceID; self.generation = generation; self.sequence = sequence
        self.receivedAtUptimeNanoseconds = receivedAtUptimeNanoseconds
        self.kind = kind; self.transport = transport
    }

    public var elementIdentifier: Int8? {
        if case .value(let identifier, _) = kind { return identifier }; return nil
    }
    public var value: ElementValue? {
        if case .value(_, let value) = kind { return value }; return nil
    }
    public var age: TimeInterval {
        let now = DispatchTime.now().uptimeNanoseconds
        return now >= receivedAtUptimeNanoseconds ? Double(now - receivedAtUptimeNanoseconds) / 1_000_000_000 : 0
    }
    internal var retainedByteCount: Int { 96 + (value?.retainedByteCount ?? 0) }
}

public enum ReceptionError: Error, Equatable {
    case bufferOverflow
    case invalidPayload
    case typeMismatch
    case concurrentIteration
}

/// Own this token for as long as you want callbacks. Cancellation drops queued work;
/// an already executing callback may finish. Callback and termination run serially.
public final class ReceptionObservation {
    private let lock = NSLock()
    private var cancellation: (() -> Void)?
    internal init(cancel: @escaping () -> Void) { cancellation = cancel }
    public func cancel() {
        lock.lock(); let action = cancellation; cancellation = nil; lock.unlock()
        action?()
    }
    deinit { cancel() }
}

// Fixed-size ring. Every removed slot releases its event immediately.
private struct ReceptionRing {
    private var slots: [Reception?]
    private var head = 0
    private(set) var count = 0
    private(set) var bytes = 0
    let byteLimit: Int
    init(countLimit: Int, byteLimit: Int) {
        slots = Array(repeating: nil, count: max(1, countLimit)); self.byteLimit = max(1, byteLimit)
    }
    mutating func append(_ event: Reception) -> Bool {
        guard count < slots.count, event.retainedByteCount <= byteLimit - bytes else { return false }
        slots[(head + count) % slots.count] = event
        count += 1; bytes += event.retainedByteCount
        return true
    }
    mutating func pop() -> Reception? {
        guard count > 0 else { return nil }
        let event = slots[head]!
        slots[head] = nil; head = (head + 1) % slots.count
        count -= 1; bytes -= event.retainedByteCount
        return event
    }
    mutating func clear() { while pop() != nil {} }
}

private protocol ReceptionSink: AnyObject {
    func offer(_ event: Reception)
    func finish(_ error: Error?)
}

private final class CallbackReceptionSink: ReceptionSink {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "net.simplyformed.reception.callback")
    private var ring: ReceptionRing
    private var running = false
    private var finished = false
    private var terminalError: Error?
    private var terminationDelivered = false
    private let handler: (Reception) -> Void
    private let onTermination: ((Error?) -> Void)?
    var removed: (() -> Void)?

    init(countLimit: Int, byteLimit: Int, onTermination: ((Error?) -> Void)?, handler: @escaping (Reception) -> Void) {
        ring = ReceptionRing(countLimit: countLimit, byteLimit: byteLimit)
        self.handler = handler; self.onTermination = onTermination
    }
    func offer(_ event: Reception) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        if !ring.append(event) {
            finished = true; terminalError = ReceptionError.bufferOverflow; ring.clear()
        }
        let remove = finished ? removed : nil
        if !running { running = true; queue.async { self.drain() } }
        lock.unlock()
        remove?()
    }
    func finish(_ error: Error?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true; terminalError = error; ring.clear()
        let remove = removed
        if !running { running = true; queue.async { self.drain() } }
        lock.unlock()
        remove?()
    }
    private func drain() {
        while true {
            lock.lock()
            if finished {
                let deliver = !terminationDelivered; terminationDelivered = true; running = false
                let error = terminalError; lock.unlock()
                if deliver { onTermination?(error) }
                return
            }
            guard let event = ring.pop() else { running = false; lock.unlock(); return }
            lock.unlock()
            handler(event)
        }
    }
}

fileprivate final class AsyncReceptionSink: ReceptionSink {
    private let lock = NSLock()
    private var ring: ReceptionRing
    private var finished = false
    private var terminalError: Error?
    private var waiter: CheckedContinuation<Reception?, Error>?
    var removed: (() -> Void)?

    init(countLimit: Int, byteLimit: Int) { ring = ReceptionRing(countLimit: countLimit, byteLimit: byteLimit) }
    func offer(_ event: Reception) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        guard event.retainedByteCount <= ring.byteLimit else {
            finished = true; terminalError = ReceptionError.bufferOverflow; ring.clear()
            let waiting = waiter; waiter = nil; let remove = removed; lock.unlock()
            waiting?.resume(throwing: ReceptionError.bufferOverflow); remove?(); return
        }
        if let waiting = waiter {
            waiter = nil; lock.unlock(); waiting.resume(returning: event); return
        }
        if ring.append(event) { lock.unlock(); return }
        finished = true; terminalError = ReceptionError.bufferOverflow; ring.clear()
        let remove = removed; lock.unlock(); remove?()
    }
    func finish(_ error: Error?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true; terminalError = error; ring.clear()
        let waiting = waiter; waiter = nil; let remove = removed; lock.unlock()
        if let error = error { waiting?.resume(throwing: error) } else { waiting?.resume(returning: nil) }
        remove?()
    }
    var isAwaitingNext: Bool { lock.lock(); defer { lock.unlock() }; return waiter != nil }
    func next() async throws -> Reception? {
        try await withTaskCancellationHandler(handler: { self.finish(CancellationError()) }, operation: {
            try await withCheckedThrowingContinuation { continuation in
                self.lock.lock()
                if self.finished {
                    let error = self.terminalError; self.lock.unlock()
                    if let error = error { continuation.resume(throwing: error) } else { continuation.resume(returning: nil) }
                } else if let event = self.ring.pop() {
                    self.lock.unlock(); continuation.resume(returning: event)
                } else if self.waiter != nil {
                    self.lock.unlock(); continuation.resume(throwing: ReceptionError.concurrentIteration)
                } else { self.waiter = continuation; self.lock.unlock() }
            }
        })
    }
}

/// A single-consumer asynchronous sequence with an exact count and byte bound.
/// Create a separate stream for each consumer. Overflow throws and terminates this
/// subscriber; no frame or lifecycle event is silently skipped. Call cancel when
/// retaining an unused stream; task cancellation also terminates a pending next().
public final class ReceptionStream: AsyncSequence {
    public typealias Element = Reception
    public struct AsyncIterator: AsyncIteratorProtocol {
        fileprivate let stream: ReceptionStream
        public mutating func next() async throws -> Reception? { try await stream.sink.next() }
    }
    private let sink: AsyncReceptionSink
    fileprivate init(sink: AsyncReceptionSink) { self.sink = sink }
    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(stream: self) }
    internal var isAwaitingNext: Bool { sink.isAwaitingNext }
    public func cancel() { sink.finish(CancellationError()) }
    deinit { sink.finish(nil) }
}

/// Shared by callback and asynchronous subscribers. Publishing never runs user code.
internal final class ReceptionHub {
    private let lock = NSLock()
    private var subscribers: [UUID: ReceptionSink] = [:]

    private func install(_ sink: ReceptionSink, id: UUID) {
        lock.lock(); subscribers[id] = sink; lock.unlock()
    }
    private func remove(_ id: UUID) { lock.lock(); subscribers.removeValue(forKey: id); lock.unlock() }
    func observe(bufferLimit: Int, byteLimit: Int, onTermination: ((Error?) -> Void)? = nil,
                 handler: @escaping (Reception) -> Void) -> ReceptionObservation {
        let id = UUID()
        let sink = CallbackReceptionSink(countLimit: bufferLimit, byteLimit: byteLimit,
                                         onTermination: onTermination, handler: handler)
        sink.removed = { [weak self] in self?.remove(id) }
        install(sink, id: id)
        return ReceptionObservation { sink.finish(nil) }
    }
    func stream(bufferLimit: Int, byteLimit: Int) -> ReceptionStream {
        let id = UUID()
        let sink = AsyncReceptionSink(countLimit: bufferLimit, byteLimit: byteLimit)
        sink.removed = { [weak self] in self?.remove(id) }
        install(sink, id: id)
        return ReceptionStream(sink: sink)
    }
    func publish(_ event: Reception) {
        lock.lock(); let sinks = Array(subscribers.values); lock.unlock()
        for sink in sinks { sink.offer(event) }
    }
    func finish(_ error: Error? = nil) {
        lock.lock(); let sinks = Array(subscribers.values); subscribers.removeAll(); lock.unlock()
        for sink in sinks { sink.finish(error) }
    }
    deinit { finish() }
}
