import XCTest
import Socket
@testable import ElementalController
#if os(Linux)
import Glibc
#else
import Darwin
#endif

final class UDPAndServiceLifecycleTests: XCTestCase {
    private func pair() throws -> (Socket, Socket) {
        let listener = try Socket.create()
        try listener.listen(on: 0)
        defer { listener.close() }
        let peer = try Socket.create()
        try peer.connect(to: "127.0.0.1", port: listener.listeningPort, timeout: 1000)
        return (try listener.acceptClientConnection(), peer)
    }

    private func udpFrame(_ value: String, deviceID: UInt8) -> Data {
        let payload = Data(value.utf8)
        let length = UInt32(payload.count)
        return Data([20, UInt8(truncatingIfNeeded: length), UInt8(truncatingIfNeeded: length >> 8),
                     UInt8(truncatingIfNeeded: length >> 16), UInt8(truncatingIfNeeded: length >> 24), deviceID]) + payload
    }

    private func boundPort(_ service: UDPService) -> Int? {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let descriptor = service.socket?.socketfd {
                var address = sockaddr_in()
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                let result = withUnsafeMutablePointer(to: &address) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        getsockname(descriptor, $0, &length)
                    }
                }
                if result == 0, address.sin_port != 0 { return Int(UInt16(bigEndian: address.sin_port)) }
            }
            Thread.sleep(forTimeInterval: 0.001)
        }
        return nil
    }

    func testUDPDiscardsUnknownIncompleteAndRetiredDatagramsBeforeValidReception() throws {
        let service = Service()
        service.setup(serviceName: "test", displayName: "UDP lifecycle")
        defer { service.stopService() }
        var created: [ClientDevice] = []
        service.events.deviceConnected.handler = { _, device in
            device.legacyValueDeliveryEnabled = false
            _ = device.attachElement(Element(identifier: 20, displayName: "status", proto: .udp, dataType: .String))
            created.append(device as! ClientDevice)
        }
        let (oldSocket, oldPeer) = try pair()
        defer { oldPeer.close() }
        try service.clientDeviceConnectedOn(socket: oldSocket)
        let old = try XCTUnwrap(created.first)
        let retiredID = old.udpIdentifier
        old.tcpClient?.disconnect()
        XCTAssertFalse(old.isConnected)
        XCTAssertNil(service.getDeviceForUDPIdentififer(udpIdentifier: retiredID))

        let (newSocket, newPeer) = try pair()
        defer { newPeer.close() }
        try service.clientDeviceConnectedOn(socket: newSocket)
        let current = try XCTUnwrap(created.last)
        XCTAssertNotEqual(current.udpIdentifier, retiredID)
        XCTAssertTrue(current.isConnected)
        let received = DispatchSemaphore(value: 0)
        var receptions: [Reception] = []
        let observation = current.observeReceptions { event in
            if case .value = event.kind {
                receptions.append(event)
                received.signal()
            }
        }
        defer { observation.cancel() }
        let udp = UDPService(service: service)
        try udp.listenForConnections(onPort: 0)
        defer { udp.shutdown() }
        let port = try XCTUnwrap(boundPort(udp), "UDP listener must bind an ephemeral port")
        let sender = try Socket.create(type: .datagram, proto: .udp)
        defer { sender.close() }
        let address = try XCTUnwrap(Socket.createAddress(for: "127.0.0.1", on: Int32(port)))
        _ = try sender.write(from: udpFrame("retired", deviceID: retiredID), to: address)
        _ = try sender.write(from: udpFrame("unknown", deviceID: 254), to: address)
        // The next datagram claims five payload bytes but supplies only one.
        _ = try sender.write(from: Data([20,5,0,0,0,current.udpIdentifier,65]), to: address)
        _ = try sender.write(from: Data([20]), to: address)
        _ = try sender.write(from: udpFrame("fresh", deviceID: current.udpIdentifier), to: address)
        // Main is blocked throughout UDP parsing and independent delivery.
        XCTAssertEqual(received.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(receptions.map { $0.value }, [.string("fresh")])
        XCTAssertEqual(receptions.first?.transport, .udp)
        XCTAssertEqual(receptions.first?.generation, current.connectionGeneration)
        XCTAssertTrue(current.isConnected)
    }

    func testIntentionalServiceStopPublishesOneIndependentDisconnection() throws {
        let service = Service()
        service.setup(serviceName: "test", displayName: "local stop")
        defer { service.stopService() }
        var device: Device?
        var observation: ReceptionObservation?
        let disconnected = DispatchSemaphore(value: 0)
        var disconnectCount = 0
        service.events.deviceConnected.handler = { _, connected in
            device = connected
            observation = connected.observeReceptions { event in
                if case .disconnected = event.kind { disconnectCount += 1; disconnected.signal() }
            }
        }
        defer { observation?.cancel() }
        let (socket, peer) = try pair()
        defer { peer.close() }
        try service.clientDeviceConnectedOn(socket: socket)
        XCTAssertTrue(try XCTUnwrap(device).isConnected)
        DispatchQueue.global().async { service.stopService() }
        XCTAssertEqual(disconnected.wait(timeout: .now() + 3), .success)
        XCTAssertFalse(try XCTUnwrap(device).isConnected)
        XCTAssertNil(device?.tcpClient)
        XCTAssertTrue(service.devices.isEmpty)
        service.stopService()
        XCTAssertEqual(disconnectCount, 1)
    }

    func testStoppedTCPServiceCannotInstallListenerFromLaterWorker() throws {
        let service = Service()
        service.setup(serviceName: "test", displayName: "cancel listener")
        let listener = TCPService(parentServer: service)
        listener.shutdown()
        try listener.listenForConnections(onPort: 0)
        let checked = expectation(description: "cancelled startup stays retired")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
            XCTAssertNil(listener.listenerSocket)
            XCTAssertFalse(listener.isListening)
            XCTAssertFalse(listener.continueRunning)
            XCTAssertNil(service.udpService)
            checked.fulfill()
        }
        wait(for: [checked], timeout: 2)
    }
}
