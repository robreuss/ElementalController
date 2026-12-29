import XCTest
import Socket
@testable import ElementalController
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// These tests use real connected TCP sockets; no UI run loop is needed to
/// capture values, drain input or observe connection retirement.
final class ConcurrencyTests: XCTestCase {
    override func setUp() {
        super.setUp()
        ElementalController.loggerLogLevel = .Error
    }

    private func pair() throws -> (Socket, Socket) {
        let listener = try Socket.create()
        try listener.listen(on: 0)
        defer { listener.close() }
        let remote = try Socket.create()
        try remote.connect(to: "127.0.0.1", port: listener.listeningPort, timeout: 1000)
        return (try listener.acceptClientConnection(), remote)
    }

    private func frame(_ identifier: Int8, _ payload: Data) -> Data {
        let count = UInt32(payload.count)
        return Data([UInt8(bitPattern: identifier), UInt8(truncatingIfNeeded: count),
                     UInt8(truncatingIfNeeded: count >> 8), UInt8(truncatingIfNeeded: count >> 16),
                     UInt8(truncatingIfNeeded: count >> 24)]) + payload
    }

    func testLoopbackReceivesAndRetiresWhileMainThreadIsBlocked() throws {
        XCTAssertTrue(Thread.isMainThread)
        let (socket, remote) = try pair()
        let device = ServerDevice(serviceName: "test", displayName: "blocked UI")
        let element = device.attachElement(Element(identifier: 20, displayName: "status", proto: .tcp, dataType: .String))
        let client = try TCPClient(device: device, socket: socket)
        device.tcpClient = client
        device.isConnected = true
        defer { client.shutdown() }
        let delivered = expectation(description: "legacy callbacks resume on main")
        delivered.expectedFulfillmentCount = 3
        var legacyValues: [String] = []
        element.handler = { callbackElement, callbackDevice in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertTrue(callbackElement === element)
            XCTAssertTrue(callbackDevice === device)
            legacyValues.append(callbackElement.stringValue!)
            delivered.fulfill()
        }
        let retired = DispatchSemaphore(value: 0)
        var captured: [Reception] = []
        let observation = device.observeReceptions { reception in
            XCTAssertFalse(Thread.isMainThread)
            captured.append(reception)
            if case .disconnected = reception.kind { retired.signal() }
        }
        defer { observation.cancel() }
        client.run()
        let sent = frame(20, Data("one".utf8)) + frame(20, Data("two".utf8)) + frame(20, Data("three".utf8))
        DispatchQueue.global().async {
            do { try remote.write(from: sent) }
            catch { XCTFail("loopback send failed: \(error)") }
            remote.close()
        }
        // A synchronous wait intentionally prevents all main-thread callbacks.
        XCTAssertEqual(retired.wait(timeout: .now() + 3), .success)
        let mainResumedAt = DispatchTime.now().uptimeNanoseconds
        XCTAssertFalse(device.isConnected)
        XCTAssertTrue(legacyValues.isEmpty)
        let values = captured.compactMap { event -> ElementValue? in
            if case .value(identifier: 20, let value) = event.kind { return value }
            return nil
        }
        XCTAssertEqual(values, [.string("one"), .string("two"), .string("three")])
        XCTAssertTrue(captured.allSatisfy { $0.receivedAtUptimeNanoseconds <= mainResumedAt })
        XCTAssertEqual(Set(captured.map { $0.deviceID }).count, 1)
        XCTAssertEqual(Set(captured.map { $0.generation }).count, 1)
        XCTAssertEqual(captured.map { $0.sequence }, captured.map { $0.sequence }.sorted())
        wait(for: [delivered], timeout: 2)
        XCTAssertEqual(legacyValues, ["one", "two", "three"])
    }

    private var vectors: [(ElementValue, Data)] {
        let one: [UInt8] = [0, 0, 128, 63]
        let two: [UInt8] = [0, 0, 0, 64]
        let three: [UInt8] = [0, 0, 64, 64]
        let four: [UInt8] = [0, 0, 128, 64]
        return [
            (.int8(-2), Data([254])), (.uint8(250), Data([250])),
            (.int16(-258), Data([254, 254])), (.uint16(0x1234), Data([0x34, 0x12])),
            (.int32(-2), Data([254, 255, 255, 255])), (.uint32(0x12345678), Data([0x78, 0x56, 0x34, 0x12])),
            (.int64(-2), Data([254, 255, 255, 255, 255, 255, 255, 255])),
            (.uint64(0x0102030405060708), Data([8, 7, 6, 5, 4, 3, 2, 1])),
            (.float(1.5), Data([0, 0, 192, 63])), (.double(-2.5), Data([0, 0, 0, 0, 0, 0, 4, 192])),
            (.string("Aé"), Data([65, 195, 169])), (.data(Data([0, 255, 42])), Data([0, 255, 42])),
            (.bool(true), Data([1])), (.tuple2(1, 2), Data(one + two)),
            (.tuple3(1, 2, 3), Data(one + two + three)), (.tuple4(1, 2, 3, 4), Data(one + two + three + four)),
            (.tuple4x4(1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16), Data([
                0,0,128,63, 0,0,0,64, 0,0,64,64, 0,0,128,64,
                0,0,160,64, 0,0,192,64, 0,0,224,64, 0,0,0,65,
                0,0,16,65, 0,0,32,65, 0,0,48,65, 0,0,64,65,
                0,0,80,65, 0,0,96,65, 0,0,112,65, 0,0,128,65
            ]))
        ]
    }

    func testAllWireTypesHaveGoldenBytesAndImmutableCallbackSnapshots() throws {
        let (socket, remote) = try pair()
        defer { remote.close() }
        let device = ServerDevice(serviceName: "test", displayName: "all types")
        let client = try TCPClient(device: device, socket: socket)
        device.tcpClient = client
        defer { client.shutdown() }
        let expected = vectors
        let legacy = expectation(description: "all legacy types")
        legacy.expectedFulfillmentCount = expected.count
        for (index, vector) in expected.enumerated() {
            let element = device.attachElement(Element(identifier: Int8(index), displayName: "type \(index)", proto: .tcp, dataType: vector.0.dataType))
            element.handler = { received, _ in
                XCTAssertTrue(received === element)
                XCTAssertTrue(Thread.isMainThread)
                self.assertLegacyValue(received, equals: vector.0)
                legacy.fulfill()
            }
            // Exercise the public legacy setter/encoder against literal bytes.
            assign(vector.0, to: element)
            XCTAssertEqual(element.encodeAsMessage(udpIdentifier: 0), frame(Int8(index), vector.1))
        }
        let receivedAll = DispatchSemaphore(value: 0)
        var snapshots: [ElementValue] = []
        let observation = device.observeReceptions { reception in
            if case .value(_, let value) = reception.kind {
                snapshots.append(value)
                if snapshots.count == expected.count { receivedAll.signal() }
            }
        }
        defer { observation.cancel() }
        client.run()
        try remote.write(from: expected.enumerated().reduce(Data()) { $0 + frame(Int8($1.offset), $1.element.1) })
        XCTAssertEqual(receivedAll.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(snapshots, expected.map { $0.0 })
        wait(for: [legacy], timeout: 2)
        // Mutating the legacy object after delivery cannot alter captured values.
        device.getElementWith(identifier: 10)?.stringValue = "later"
        XCTAssertEqual(snapshots[10], .string("Aé"))
    }

    func testSlowCallbackOverflowTerminatesOnlyThatSubscriber() throws {
        let (socket, remote) = try pair()
        defer { remote.close() }
        let device = ServerDevice(serviceName: "test", displayName: "overflow")
        _ = device.attachElement(Element(identifier: 4, displayName: "data", proto: .tcp, dataType: .Data))
        let client = try TCPClient(device: device, socket: socket)
        device.tcpClient = client
        defer { client.shutdown() }
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let terminated = expectation(description: "slow subscriber reports overflow")
        let slow = device.observeReceptions(bufferLimit: 2, onTermination: { error in
            XCTAssertNotNil(error)
            terminated.fulfill()
        }) { reception in
            if case .value = reception.kind {
                entered.signal()
                _ = release.wait(timeout: .now() + 4)
            }
        }
        defer { slow.cancel() }
        let drained = DispatchSemaphore(value: 0)
        var values: [ElementValue] = []
        let fast = device.observeReceptions { reception in
            if case .value(_, let value) = reception.kind {
                values.append(value)
                if values.count == 8 { drained.signal() }
            }
        }
        defer { fast.cancel() }
        client.run()
        try remote.write(from: frame(4, Data([0])))
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        for value in UInt8(1)...7 { try remote.write(from: frame(4, Data([value]))) }
        XCTAssertEqual(drained.wait(timeout: .now() + 3), .success)
        release.signal()
        wait(for: [terminated], timeout: 2)
        XCTAssertEqual(values, (UInt8(0)...7).map { .data(Data([$0])) })
        XCTAssertTrue(client.connected)
    }

    func testConcurrentImmutableSendsDoNotInterleaveFrames() throws {
        let (socket, remote) = try pair()
        defer { remote.close() }
        let device = ServerDevice(serviceName: "test", displayName: "senders")
        let client = try TCPClient(device: device, socket: socket)
        device.tcpClient = client
        defer { client.shutdown() }
        let read = expectation(description: "all atomic frames decoded")
        let total = 160
        DispatchQueue.global().async {
            do {
                var buffer = Data()
                var ids = Set<UInt8>()
                let parser = Message()
                while ids.count < total {
                    var chunk = Data()
                    let count = try remote.read(into: &chunk)
                    guard count > 0 else { XCTFail("unexpected EOF"); break }
                    buffer.append(chunk)
                    while !buffer.isEmpty {
                        let parsed = parser.process(data: buffer, proto: .tcp, device: device)
                        if parsed.elementIdentifier == MORE_DATA_REQUIRED { break }
                        XCTAssertEqual(parsed.elementIdentifier, 40)
                        let payload = parsed.elementValue
                        guard let id = payload.first else { XCTFail("empty payload"); return }
                        XCTAssertEqual(payload, Data(repeating: id, count: Int(id) + 1))
                        XCTAssertTrue(ids.insert(id).inserted)
                        buffer = parsed.remainingData
                    }
                }
                XCTAssertEqual(ids.count, total)
            } catch { XCTFail("receive failed: \(error)") }
            read.fulfill()
        }
        let sends = DispatchGroup()
        for sender in 0..<4 {
            sends.enter()
            if sender % 2 == 0 {
                Task {
                    defer { sends.leave() }
                    for index in 0..<40 {
                        let id = UInt8(sender * 40 + index)
                        do { try await device.sendValue(.data(Data(repeating: id, count: Int(id) + 1)), identifier: 40) }
                        catch { XCTFail("async atomic send failed: \(error)") }
                    }
                }
            } else {
                DispatchQueue.global().async {
                    defer { sends.leave() }
                    for index in 0..<40 {
                        let id = UInt8(sender * 40 + index)
                        do { try device.send(value: .data(Data(repeating: id, count: Int(id) + 1)), identifier: 40) }
                        catch { XCTFail("atomic send failed: \(error)") }
                    }
                }
            }
        }
        XCTAssertEqual(sends.wait(timeout: .now() + 4), .success)
        wait(for: [read], timeout: 4)
    }

    func testAsyncStreamDeliversAllWireTypesAndCancellationIsLocal() throws {
        let (socket, remote) = try pair()
        defer { remote.close() }
        let device = ServerDevice(serviceName: "test", displayName: "async types")
        let client = try TCPClient(device: device, socket: socket)
        device.tcpClient = client
        defer { client.shutdown() }
        let expected = vectors
        for (index, vector) in expected.enumerated() {
            _ = device.attachElement(Element(identifier: Int8(index), displayName: "type", proto: .tcp, dataType: vector.0.dataType))
        }
        let stream = device.receptions()
        let unused = device.receptions()
        let done = expectation(description: "async values match original payloads")
        let task = Task {
            do {
                var iterator = stream.makeAsyncIterator()
                var values: [ElementValue] = []
                while values.count < expected.count, let reception = try await iterator.next() {
                    if case .value(_, let value) = reception.kind { values.append(value) }
                }
                XCTAssertEqual(values, expected.map { $0.0 })
            } catch { XCTFail("stream failed: \(error)") }
            done.fulfill()
        }
        defer { task.cancel(); stream.cancel() }
        unused.cancel()
        client.run()
        try remote.write(from: expected.enumerated().reduce(Data()) { $0 + frame(Int8($1.offset), $1.element.1) })
        wait(for: [done], timeout: 3)
        XCTAssertTrue(client.connected)
    }

    func testAsyncStreamByteOverflowIsExplicitAndTaskCancellationWakesNext() throws {
        let (socket, remote) = try pair()
        defer { remote.close() }
        let device = ServerDevice(serviceName: "test", displayName: "byte bound")
        _ = device.attachElement(Element(identifier: 1, displayName: "blob", proto: .tcp, dataType: .Data))
        let client = try TCPClient(device: device, socket: socket)
        device.tcpClient = client
        defer { client.shutdown() }
        let stream = device.receptions(bufferLimit: 100, byteLimit: 128)
        let observed = DispatchSemaphore(value: 0)
        let observer = device.observeReceptions { event in
            if case .value = event.kind { observed.signal() }
        }
        defer { observer.cancel() }
        client.run()
        try remote.write(from: frame(1, Data(repeating: 7, count: 512)))
        XCTAssertEqual(observed.wait(timeout: .now() + 2), .success)
        let overflow = expectation(description: "byte overflow throws")
        let overflowTask = Task {
            do {
                var iterator = stream.makeAsyncIterator()
                _ = try await iterator.next()
                XCTFail("oversize event must terminate stream")
            } catch { XCTAssertEqual(error as? ReceptionError, .bufferOverflow) }
            overflow.fulfill()
        }
        defer { overflowTask.cancel(); stream.cancel() }
        wait(for: [overflow], timeout: 2)

        let waitingStream = device.receptions()
        let cancelled = expectation(description: "pending next wakes on cancellation")
        let waiting = Task {
            do {
                var iterator = waitingStream.makeAsyncIterator()
                _ = try await iterator.next()
                XCTFail("cancelled next must throw")
            } catch { XCTAssertTrue(error is CancellationError) }
            cancelled.fulfill()
        }
        waiting.cancel()
        wait(for: [cancelled], timeout: 2)
        XCTAssertTrue(client.connected)
    }

    func testOversizedAdvertisedFrameRetiresWithoutAccumulatingPayload() throws {
        let (socket, remote) = try pair()
        defer { remote.close() }
        let device = ServerDevice(serviceName: "test", displayName: "oversize header")
        _ = device.attachElement(Element(identifier: 20, displayName: "blob", proto: .tcp, dataType: .Data))
        let client = try TCPClient(device: device, socket: socket)
        device.tcpClient = client
        defer { client.shutdown() }
        let retired = DispatchSemaphore(value: 0)
        let observer = device.observeReceptions { reception in
            if case .disconnected = reception.kind { retired.signal() }
        }
        defer { observer.cancel() }
        client.run()
        try remote.write(from: Data([20, 255, 255, 255, 255]))
        XCTAssertEqual(retired.wait(timeout: .now() + 2), .success)
        XCTAssertFalse(client.connected)
    }

    func testReplacementGenerationFencesControlAndLateRetirementWhileRetainingHistory() throws {
        let (oldSocket, oldRemote) = try pair()
        let (newSocket, newRemote) = try pair()
        defer { oldRemote.close(); newRemote.close() }
        let device = ServerDevice(serviceName: "test", displayName: "generations")
        let element = device.attachElement(Element(identifier: 20, displayName: "generation", proto: .tcp, dataType: .String))
        let old = try TCPClient(device: device, socket: oldSocket)
        device.tcpClient = old
        let firstGeneration = device.connectionGeneration
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let complete = expectation(description: "new-generation value arrives")
        var values: [String] = []
        var controlValues: [String] = []
        let slow = device.observeReceptions { event in
            if case .value(_, .string(let value)) = event.kind {
                values.append(value)
                if value == "old-running" { entered.signal(); _ = release.wait(timeout: .now() + 4) }
                // History is lossless and generation-tagged. Application work
                // must recheck the generation after its own delay/suspension.
                if event.generation == device.connectionGeneration { controlValues.append(value) }
                if value == "new" { complete.fulfill() }
            }
        }
        defer { slow.cancel(); release.signal() }
        let queued = DispatchSemaphore(value: 0)
        let fresh = DispatchSemaphore(value: 0)
        let fast = device.observeReceptions { event in
            if case .value(_, .string("old-queued")) = event.kind { queued.signal() }
            if case .value(_, .string("new")) = event.kind { fresh.signal() }
        }
        defer { fast.cancel() }
        let legacy = expectation(description: "only current legacy value is delivered")
        var legacyValues: [String] = []
        element.handler = { element, _ in legacyValues.append(element.stringValue!); legacy.fulfill() }
        old.run()
        try oldRemote.write(from: frame(20, Data("old-running".utf8)))
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        try oldRemote.write(from: frame(20, Data("old-queued".utf8)))
        XCTAssertEqual(queued.wait(timeout: .now() + 2), .success)
        let current = try TCPClient(device: device, socket: newSocket)
        device.tcpClient = current
        device.isConnected = true
        defer { current.shutdown(); old.shutdown() }
        XCTAssertGreaterThan(device.connectionGeneration, firstGeneration)
        old.disconnect()
        XCTAssertTrue(device.tcpClient === current)
        XCTAssertTrue(device.isConnected)
        current.run()
        try newRemote.write(from: frame(20, Data("new".utf8)))
        XCTAssertEqual(fresh.wait(timeout: .now() + 2), .success)
        release.signal()
        wait(for: [complete, legacy], timeout: 3)
        XCTAssertEqual(values, ["old-running", "old-queued", "new"])
        XCTAssertEqual(controlValues, ["new"])
        XCTAssertEqual(legacyValues, ["new"])
        XCTAssertTrue(current.connected)
    }

    func testLegacyOverflowRetiresIndependentlyAndKeepsTerminalNotification() throws {
        let (socket, remote) = try pair()
        defer { remote.close() }
        let device = ServerDevice(serviceName: "test", displayName: "legacy overflow")
        device.legacyBufferLimit = 2
        let element = device.attachElement(Element(identifier: 20, displayName: "status", proto: .tcp, dataType: .String))
        let client = try TCPClient(device: device, socket: socket)
        device.tcpClient = client
        device.isConnected = true
        defer { client.shutdown() }
        var values: [String] = []
        element.handler = { element, _ in values.append(element.stringValue!) }
        let legacyRetired = expectation(description: "terminal event survives full legacy queue")
        device.events.deviceDisconnected.handler = { _ in
            XCTAssertTrue(Thread.isMainThread)
            legacyRetired.fulfill()
        }
        let retired = DispatchSemaphore(value: 0)
        let observer = device.observeReceptions { reception in
            if case .disconnected = reception.kind { retired.signal() }
        }
        defer { observer.cancel() }
        client.run()
        try remote.write(from: frame(20, Data("one".utf8)) + frame(20, Data("two".utf8)) + frame(20, Data("three".utf8)))
        XCTAssertEqual(retired.wait(timeout: .now() + 2), .success)
        XCTAssertFalse(device.isConnected)
        guard case .legacyBufferOverflow? = device.lastConnectionError as? ConnectionDeliveryError else {
            return XCTFail("overflow must record a connection fault")
        }
        wait(for: [legacyRetired], timeout: 2)
        XCTAssertEqual(values, ["one", "two"])
    }

    func testAsyncConnectCompletesHandshakeWhileMainThreadWaits() throws {
        let listener = try Socket.create()
        try listener.listen(on: 0)
        defer { listener.close() }
        let device = ServerDevice(serviceName: "test", displayName: "async connect")
        device.remoteServerAddress = "127.0.0.1"
        device.remoteServerPort = Int(listener.listeningPort)
        defer { device.disconnect() }
        let releasePeer = DispatchSemaphore(value: 0)
        let handshake = frame(-1, Data([17]))
        DispatchQueue.global().async {
            do {
                let peer = try listener.acceptClientConnection()
                defer { peer.close() }
                try peer.write(from: handshake)
                _ = releasePeer.wait(timeout: .now() + 4)
            } catch { XCTFail("handshake peer failed: \(error)") }
        }
        let connected = DispatchSemaphore(value: 0)
        let task = Task {
            do { try await device.connectAsync(timeout: 3) }
            catch { XCTFail("async connect failed: \(error)") }
            connected.signal()
        }
        defer { task.cancel(); releasePeer.signal() }
        XCTAssertEqual(connected.wait(timeout: .now() + 3), .success)
        XCTAssertTrue(device.isConnected)
        XCTAssertEqual(device.udpIdentifier, 17)
    }

    func testAsyncConnectCancellationDoesNotResurrectConnection() throws {
        let listener = try Socket.create()
        try listener.listen(on: 0)
        defer { listener.close() }
        let device = ServerDevice(serviceName: "test", displayName: "cancel connect")
        device.remoteServerAddress = "127.0.0.1"
        device.remoteServerPort = Int(listener.listeningPort)
        defer { device.disconnect() }
        let accepted = DispatchSemaphore(value: 0)
        let releasePeer = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do {
                let peer = try listener.acceptClientConnection()
                defer { peer.close() }
                accepted.signal()
                _ = releasePeer.wait(timeout: .now() + 4)
            } catch { XCTFail("cancel peer failed: \(error)") }
        }
        let cancelled = expectation(description: "connect cancellation completes")
        let task = Task {
            do { try await device.connectAsync(timeout: 3); XCTFail("no handshake was sent") }
            catch { XCTAssertTrue(error is CancellationError) }
            cancelled.fulfill()
        }
        defer { task.cancel(); releasePeer.signal() }
        XCTAssertEqual(accepted.wait(timeout: .now() + 2), .success)
        task.cancel()
        wait(for: [cancelled], timeout: 2)
        XCTAssertFalse(device.isConnected)
        XCTAssertNil(device.tcpClient)
        XCTAssertNil(device.tcpClientConnector)
    }

    func testCancelledAsyncSendBeforeSubmissionWritesNothing() throws {
        let (socket, remote) = try pair()
        defer { remote.close() }
        let device = ServerDevice(serviceName: "test", displayName: "cancel send")
        let client = try TCPClient(device: device, socket: socket)
        device.tcpClient = client
        defer { client.shutdown() }
        let finished = expectation(description: "cancelled send fails locally")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do { try await device.sendValue(.string("must not send"), identifier: 20); XCTFail("send must be cancelled") }
            catch { XCTAssertTrue(error is CancellationError) }
            finished.fulfill()
        }
        defer { task.cancel() }
        wait(for: [finished], timeout: 2)
        XCTAssertFalse(try waitForTCPInput(remote.socketfd))
        XCTAssertTrue(client.connected)
    }

    func testCancellingPartiallyWrittenAsyncFrameRetiresOnlyItsConnection() throws {
        let (socket, remote) = try pair()
        defer { remote.close() }
        var small: Int32 = 4096
        XCTAssertEqual(setsockopt(socket.socketfd, SOL_SOCKET, SO_SNDBUF, &small, socklen_t(MemoryLayout<Int32>.size)), 0)
        XCTAssertEqual(setsockopt(remote.socketfd, SOL_SOCKET, SO_RCVBUF, &small, socklen_t(MemoryLayout<Int32>.size)), 0)
        let device = ServerDevice(serviceName: "test", displayName: "cancel partial")
        let old = try TCPClient(device: device, socket: socket)
        device.tcpClient = old
        defer { old.shutdown() }
        let cancelled = expectation(description: "in-progress frame cancellation completes")
        let task = Task {
            do {
                try await device.sendValue(.data(Data(repeating: 9, count: 8 * 1024 * 1024)), identifier: 20)
                XCTFail("unread large frame cannot complete")
            } catch { XCTAssertTrue(error is CancellationError) }
            cancelled.fulfill()
        }
        defer { task.cancel() }
        // The peer sees bytes, proving cancellation occurs after writing starts.
        XCTAssertTrue(try waitForTCPInput(remote.socketfd))
        let cancelledAt = ProcessInfo.processInfo.systemUptime
        task.cancel()
        wait(for: [cancelled], timeout: 2)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - cancelledAt, 1)
        XCTAssertFalse(old.connected)
        XCTAssertNil(device.tcpClient)

        let (replacementSocket, replacementPeer) = try pair()
        defer { replacementPeer.close() }
        let replacement = try TCPClient(device: device, socket: replacementSocket)
        device.tcpClient = replacement
        defer { replacement.shutdown() }
        try device.send(value: .string("fresh"), identifier: 21)
        var bytes = Data()
        _ = try replacementPeer.read(into: &bytes)
        XCTAssertEqual(bytes, frame(21, Data("fresh".utf8)))
        XCTAssertTrue(replacement.connected)
    }

    func testReceiptAgeSurvivesSlowConsumerDelivery() throws {
        let (socket, remote) = try pair()
        defer { remote.close() }
        let device = ServerDevice(serviceName: "test", displayName: "receipt age")
        _ = device.attachElement(Element(identifier: 20, displayName: "status", proto: .tcp, dataType: .String))
        let client = try TCPClient(device: device, socket: socket)
        device.tcpClient = client
        defer { client.shutdown() }
        let first = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let secondCaptured = DispatchSemaphore(value: 0)
        let oldDelivery = expectation(description: "queued value keeps original receipt age")
        let observer = device.observeReceptions { event in
            if case .value(_, .string("one")) = event.kind {
                first.signal()
                _ = release.wait(timeout: .now() + 3)
            }
            if case .value(_, .string("two")) = event.kind {
                XCTAssertGreaterThanOrEqual(event.age, 0.08)
                oldDelivery.fulfill()
            }
        }
        defer { observer.cancel(); release.signal() }
        let fast = device.observeReceptions { event in
            if case .value(_, .string("two")) = event.kind { secondCaptured.signal() }
        }
        defer { fast.cancel() }
        client.run()
        try remote.write(from: frame(20, Data("one".utf8)))
        XCTAssertEqual(first.wait(timeout: .now() + 2), .success)
        try remote.write(from: frame(20, Data("two".utf8)))
        XCTAssertEqual(secondCaptured.wait(timeout: .now() + 2), .success)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { release.signal() }
        wait(for: [oldDelivery], timeout: 2)
    }

    func testUDPEnvelopeAndOptionalHeaderHaveGoldenBytes() throws {
        let element = Element(identifier: 42, displayName: "udp", proto: .udp, dataType: .Data)
        element.dataValue = Data([3, 4])
        XCTAssertEqual(element.encodeAsMessage(udpIdentifier: 99), Data([42, 2, 0, 0, 0, 99, 3, 4]))
        let original = ElementalController.requireHeaderIdentifier
        let oldHeader = ElementalController.headerIdentifier
        defer { ElementalController.requireHeaderIdentifier = original; ElementalController.headerIdentifier = oldHeader }
        ElementalController.headerIdentifier = 0x12345678
        ElementalController.requireHeaderIdentifier = true
        let expected = Data([0x12, 0x34, 0x56, 0x78, 42, 2, 0, 0, 0, 99, 3, 4])
        XCTAssertEqual(element.encodeAsMessage(udpIdentifier: 99), expected)
        let device = ServerDevice(serviceName: "test", displayName: "udp parser")
        let parsed = Message().process(data: expected, proto: .udp, device: device)
        XCTAssertEqual(parsed.elementIdentifier, 42)
        XCTAssertEqual(parsed.udpIdentifier, 99)
        XCTAssertEqual(parsed.elementValue, Data([3, 4]))
        XCTAssertTrue(parsed.remainingData.isEmpty)
    }

    func testConcurrentLegacyMutationCannotMismatchEncodedLengthAndPayload() {
        let element = Element(identifier: 42, displayName: "mutable sender", proto: .tcp, dataType: .Data)
        element.dataValue = Data([1])
        let workers = DispatchGroup()
        for worker in 0..<4 {
            workers.enter()
            DispatchQueue.global().async {
                defer { workers.leave() }
                for index in 0..<500 {
                    let size = (worker * 499 + index) % 4096 + 1
                    element.dataValue = Data(repeating: UInt8(worker), count: size)
                    let bytes = element.encodeAsMessage(udpIdentifier: 0)
                    let length = Int(bytes[1]) | (Int(bytes[2]) << 8) | (Int(bytes[3]) << 16) | (Int(bytes[4]) << 24)
                    XCTAssertEqual(length, bytes.count - 5)
                    let payload = bytes.dropFirst(5)
                    XCTAssertTrue(payload.allSatisfy { $0 == payload.first })
                }
            }
        }
        XCTAssertEqual(workers.wait(timeout: .now() + 4), .success)
    }

    func testInvalidFixedWidthPayloadRetiresWithoutCrashingLegacyDecoder() throws {
        let (socket, remote) = try pair()
        defer { remote.close() }
        let device = ServerDevice(serviceName: "test", displayName: "invalid numeric")
        _ = device.attachElement(Element(identifier: 20, displayName: "integer", proto: .tcp, dataType: .Int64))
        let client = try TCPClient(device: device, socket: socket)
        device.tcpClient = client
        defer { client.shutdown() }
        let retired = DispatchSemaphore(value: 0)
        let observation = device.observeReceptions { event in
            if case .value = event.kind { XCTFail("invalid numeric payload cannot become a value") }
            if case .disconnected = event.kind { retired.signal() }
        }
        defer { observation.cancel() }
        client.run()
        try remote.write(from: frame(20, Data([1])))
        XCTAssertEqual(retired.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(device.lastConnectionError as? ReceptionError, .invalidPayload)
        XCTAssertFalse(client.connected)
    }

    func testEmptyStringAndDataFramesReachSnapshotsAndLegacyCallbacks() throws {
        let (socket, remote) = try pair()
        defer { remote.close() }
        let device = ServerDevice(serviceName: "test", displayName: "empty values")
        let string = device.attachElement(Element(identifier: 20, displayName: "string", proto: .tcp, dataType: .String))
        let data = device.attachElement(Element(identifier: 21, displayName: "data", proto: .tcp, dataType: .Data))
        let client = try TCPClient(device: device, socket: socket)
        device.tcpClient = client
        defer { client.shutdown() }
        let legacy = expectation(description: "empty values delivered to original legacy objects")
        legacy.expectedFulfillmentCount = 2
        string.handler = { element, _ in
            XCTAssertTrue(element === string)
            XCTAssertEqual(element.stringValue, "")
            legacy.fulfill()
        }
        data.handler = { element, _ in
            XCTAssertTrue(element === data)
            XCTAssertEqual(element.dataValue, Data())
            legacy.fulfill()
        }
        let snapshots = DispatchSemaphore(value: 0)
        var values: [ElementValue] = []
        let observation = device.observeReceptions { event in
            if let value = event.value {
                values.append(value)
                if values.count == 2 { snapshots.signal() }
            }
        }
        defer { observation.cancel() }
        client.run()
        try remote.write(from: Data([20,0,0,0,0,21,0,0,0,0]))
        XCTAssertEqual(snapshots.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(values, [.string(""), .data(Data())])
        wait(for: [legacy], timeout: 2)
        XCTAssertTrue(client.connected)
    }

    func testHeadlessDeviceReceivesBeyondLegacyCapacityWithMainThreadBlocked() throws {
        let (socket, remote) = try pair()
        defer { remote.close() }
        let device = ServerDevice(serviceName: "test", displayName: "headless burst")
        device.legacyValueDeliveryEnabled = false
        let element = device.attachElement(Element(identifier: 20, displayName: "status", proto: .tcp, dataType: .String))
        element.handler = { _, _ in XCTFail("disabled legacy value callbacks must not execute") }
        let client = try TCPClient(device: device, socket: socket)
        device.tcpClient = client
        defer { client.shutdown() }
        let drained = DispatchSemaphore(value: 0)
        let count = 1500
        var received = 0
        let observer = device.observeReceptions(bufferLimit: 2048) { event in
            if case .value(identifier: 20, value: .string(let value)) = event.kind {
                XCTAssertEqual(value, "value-\(received)")
                received += 1
                if received == count { drained.signal() }
            }
        }
        defer { observer.cancel() }
        client.run()
        var burst = Data()
        for index in 0..<count { burst.append(frame(20, Data("value-\(index)".utf8))) }
        try remote.write(from: burst)
        XCTAssertEqual(drained.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(received, count)
        XCTAssertNil(element.stringValue)
        XCTAssertTrue(client.connected)
        XCTAssertNil(device.lastConnectionError)
    }

    func testPerElementOptOutKeepsCriticalBurstIndependentAndDisplayCallbackAvailable() throws {
        let (socket, remote) = try pair()
        defer { remote.close() }
        let device = ServerDevice(serviceName: "test", displayName: "mixed burst")
        device.legacyBufferLimit = 2
        let critical = device.attachElement(Element(identifier: 20, displayName: "critical", proto: .tcp, dataType: .String))
        critical.legacyValueDeliveryEnabled = false
        critical.handler = { _, _ in XCTFail("critical value must use independent consumer") }
        let display = device.attachElement(Element(identifier: 21, displayName: "display", proto: .tcp, dataType: .String))
        let displayed = expectation(description: "mixed display still receives legacy callback")
        display.handler = { element, _ in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertTrue(element === display)
            XCTAssertEqual(element.stringValue, "display")
            displayed.fulfill()
        }
        let client = try TCPClient(device: device, socket: socket)
        device.tcpClient = client
        defer { client.shutdown() }
        let drained = DispatchSemaphore(value: 0)
        var values = 0
        let observer = device.observeReceptions(bufferLimit: 2048) { event in
            if case .value = event.kind {
                values += 1
                if values == 1501 { drained.signal() }
            }
        }
        defer { observer.cancel() }
        client.run()
        var burst = Data()
        for index in 0..<1500 { burst.append(frame(20, Data("value-\(index)".utf8))) }
        burst.append(frame(21, Data("display".utf8)))
        try remote.write(from: burst)
        XCTAssertEqual(drained.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(client.connected)
        XCTAssertNil(device.lastConnectionError)
        wait(for: [displayed], timeout: 2)
        XCTAssertNil(critical.stringValue)
    }

    private func assign(_ value: ElementValue, to element: Element) {
        switch value {
        case .int8(let v): element.int8Value = v
        case .uint8(let v): element.uint8Value = v
        case .int16(let v): element.int16Value = v
        case .uint16(let v): element.uint16Value = v
        case .int32(let v): element.int32Value = v
        case .uint32(let v): element.uint32Value = v
        case .int64(let v): element.int64Value = v
        case .uint64(let v): element.uint64Value = v
        case .float(let v): element.floatValue = v
        case .double(let v): element.doubleValue = v
        case .string(let v): element.stringValue = v
        case .data(let v): element.dataValue = v
        case .bool(let v): element.boolValue = v
        case .tuple2(let x, let y): element.tuple2Value = (x, y)
        case .tuple3(let x, let y, let z): element.tuple3Value = (x, y, z)
        case .tuple4(let x, let y, let z, let w): element.tuple4Value = (x, y, z, w)
        case .tuple4x4(let a,let b,let c,let d,let e,let f,let g,let h,let i,let j,let k,let l,let m,let n,let o,let p): element.tuple4x4Value = (a,b,c,d,e,f,g,h,i,j,k,l,m,n,o,p)
        }
    }

    private func assertLegacyValue(_ element: Element, equals value: ElementValue) {
        switch value {
        case .int8(let v): XCTAssertEqual(element.int8Value, v)
        case .uint8(let v): XCTAssertEqual(element.uint8Value, v)
        case .int16(let v): XCTAssertEqual(element.int16Value, v)
        case .uint16(let v): XCTAssertEqual(element.uint16Value, v)
        case .int32(let v): XCTAssertEqual(element.int32Value, v)
        case .uint32(let v): XCTAssertEqual(element.uint32Value, v)
        case .int64(let v): XCTAssertEqual(element.int64Value, v)
        case .uint64(let v): XCTAssertEqual(element.uint64Value, v)
        case .float(let v): XCTAssertEqual(element.floatValue, v)
        case .double(let v): XCTAssertEqual(element.doubleValue, v)
        case .string(let v): XCTAssertEqual(element.stringValue, v)
        case .data(let v): XCTAssertEqual(element.dataValue, v)
        case .bool(let v): XCTAssertEqual(element.boolValue, v)
        case .tuple2(let x, let y): XCTAssertEqual(element.tuple2Value?.0, x); XCTAssertEqual(element.tuple2Value?.1, y)
        case .tuple3(let x, let y, let z): XCTAssertEqual(element.tuple3Value?.0, x); XCTAssertEqual(element.tuple3Value?.1, y); XCTAssertEqual(element.tuple3Value?.2, z)
        case .tuple4(let x, let y, let z, let w): XCTAssertEqual(element.tuple4Value?.0, x); XCTAssertEqual(element.tuple4Value?.1, y); XCTAssertEqual(element.tuple4Value?.2, z); XCTAssertEqual(element.tuple4Value?.3, w)
        case .tuple4x4(let a,let b,let c,let d,let e,let f,let g,let h,let i,let j,let k,let l,let m,let n,let o,let p):
            let expected = [a,b,c,d,e,f,g,h,i,j,k,l,m,n,o,p]
            guard let v = element.tuple4x4Value else { XCTFail("missing matrix"); return }
            XCTAssertEqual([v.0,v.1,v.2,v.3,v.4,v.5,v.6,v.7,v.8,v.9,v.10,v.11,v.12,v.13,v.14,v.15], expected)
        }
    }
}
