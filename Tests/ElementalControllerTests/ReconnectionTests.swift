import XCTest
import Socket
@testable import ElementalController
#if os(Linux)
import Glibc
import NetService
#else
import Darwin
#endif

final class ReconnectionTests: XCTestCase {
    private final class DiscoveryFixture: Browser {
        var starts = 0
        override func startBrowsing() { starts += 1; isBrowsing = true }
        override func stopBrowsing() {
            // This fixture never starts either discovery backend. Remove its
            // synthetic state before exercising the real retry cancellation;
            // Linux NetService.stop requires a backend serviceRef to exist.
            netService?.delegate = nil
            netService = nil
            isBrowsing = false
            super.stopBrowsing()
        }
    }

    func testResolveFailureRetriesAndExplicitStopCancelsRetry() {
        let retrying = DiscoveryFixture()
        retrying.browseFor(serviceName: "test")
        let unresolved = NetService(domain: "local.", type: "_test._tcp.", name: "unresolved")
        retrying.netService = unresolved
        retrying.resolvingService = true
        retrying.netService(unresolved, didNotResolve: ["code": -72007])
        XCTAssertFalse(retrying.isBrowsing)

        let stopped = DiscoveryFixture()
        stopped.browseFor(serviceName: "test")
        let cancelled = NetService(domain: "local.", type: "_test._tcp.", name: "cancelled")
        stopped.netService = cancelled
        stopped.resolvingService = true
        stopped.netService(cancelled, didNotResolve: ["code": -72007])
        stopped.stopBrowsing()
        let checked = expectation(description: "discovery recovery timer")
        DispatchQueue.main.asyncAfter(deadline: .now()+1.2) {
            XCTAssertEqual(retrying.starts, 2)
            XCTAssertTrue(retrying.isBrowsing)
            XCTAssertEqual(stopped.starts, 1)
            XCTAssertFalse(stopped.isBrowsing)
            retrying.stopBrowsing()
            checked.fulfill()
        }
        wait(for: [checked], timeout: 3)
    }

    private func pair() throws -> (Socket, Socket) {
        let listener = try Socket.create()
        try listener.listen(on: 0)
        defer { listener.close() }
        let remote = try Socket.create()
        var size: Int32 = 4096
        XCTAssertEqual(setsockopt(remote.socketfd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size)), 0)
        try remote.connect(to: "127.0.0.1", port: listener.listeningPort, timeout: 1000)
        return (try listener.acceptClientConnection(), remote)
    }

    func testUnresponsiveReaderHasWholeFrameDeadlineAndDisconnectsOnce() throws {
        let (socket, remote) = try pair()
        defer { remote.close() }
        var size: Int32 = 4096
        XCTAssertEqual(setsockopt(socket.socketfd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size)), 0)
        let device = ServerDevice(serviceName: "test", displayName: "blocked reader")
        device.isConnected = true
        let client = try TCPClient(device: device, socket: socket)
        device.tcpClient = client
        let lost = expectation(description: "one disconnection on main")
        lost.assertForOverFulfill = true
        device.events.deviceDisconnected.handler = { _ in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertFalse(device.isConnected)
            lost.fulfill()
        }
        // Fill the peer's receive window without reading any of it.
        XCTAssertThrowsError(try writeTCPFrame(Data(repeating: 1, count: 8*1024*1024), descriptor: socket.socketfd, timeout: 0.05))
        let element = Element(identifier: 31, displayName: "status", proto: .tcp, dataType: .Data)
        element.dataValue = Data(repeating: 2, count: 8*1024*1024)
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertThrowsError(try client.send(element: element))
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime-start, 3)
        client.disconnect() // Read and write failure paths may race.
        wait(for: [lost], timeout: 2)
        XCTAssertFalse(client.connected)
    }

    func testEOFAndExplicitDisconnectDoNotDuplicateCallbacks() throws {
        let (socket, remote) = try pair()
        let device = ServerDevice(serviceName: "test", displayName: "EOF")
        device.isConnected = true
        let client = try TCPClient(device: device, socket: socket)
        device.tcpClient = client
        let lost = expectation(description: "EOF is observable")
        lost.assertForOverFulfill = true
        device.events.deviceDisconnected.handler = { _ in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertFalse(device.isConnected)
            lost.fulfill()
        }
        client.run(); remote.close()
        wait(for: [lost], timeout: 2)
        device.disconnect(); client.disconnect()
    }

    func testApplicationHandlersExistBeforeReadingEarlyClientFrame() throws {
        let (socket, remote) = try pair()
        defer { remote.close() }
        let service = Service()
        service.setup(serviceName: "test", displayName: "startup")
        let received = expectation(description: "immediate application frame is handled")
        service.events.deviceConnected.handler = { _,device in
            let element = device.attachElement(Element(identifier: 30, displayName: "command", proto: .tcp, dataType: .Data))
            element.handler = { element,_ in
                XCTAssertEqual(element.dataValue, Data([1,2,3]))
                received.fulfill()
            }
        }
        let frame = Element(identifier: 30, displayName: "command", proto: .tcp, dataType: .Data)
        frame.dataValue = Data([1,2,3])
        try remote.write(from: frame.encodeAsMessage(udpIdentifier: 0))
        DispatchQueue.global().async {
            do { try service.clientDeviceConnectedOn(socket: socket) }
            catch { XCTFail("startup failed: \(error)") }
        }
        wait(for: [received], timeout: 3)
        for device in service.devices.values { device.tcpClient?.shutdown() }
    }

    func testFragmentedAndCoalescedFramesSurviveNonblockingReader() throws {
        let (socket, remote) = try pair()
        defer { remote.close() }
        let device = ServerDevice(serviceName: "test", displayName: "framing")
        device.isConnected = true
        let client = try TCPClient(device: device, socket: socket)
        device.tcpClient = client
        let received = expectation(description: "two complete frames")
        received.expectedFulfillmentCount = 2
        var values: [Data] = []
        let element = device.attachElement(Element(identifier: 12, displayName: "data", proto: .tcp, dataType: .Data))
        element.handler = { element,_ in values.append(element.dataValue!); received.fulfill() }
        let frame = Element(identifier: 12, displayName: "data", proto: .tcp, dataType: .Data)
        frame.dataValue = Data([3,4,5]); let first = frame.encodeAsMessage(udpIdentifier: 0)
        frame.dataValue = Data([6,7]); let second = frame.encodeAsMessage(udpIdentifier: 0)
        client.run()
        try remote.write(from: Data(first.prefix(2)))
        DispatchQueue.global().asyncAfter(deadline: .now()+0.02) {
            do { try remote.write(from: Data(first.dropFirst(2))+second) }
            catch { XCTFail("fragment send failed: \(error)") }
        }
        wait(for: [received], timeout: 2)
        XCTAssertEqual(values, [Data([3,4,5]),Data([6,7])])
        client.shutdown()
    }

    func testExplicitDisconnectCancelsAConnectorBeforeItCanResurrectDevice() {
        let device = ServerDevice(serviceName: "test", displayName: "cancel")
        let connector = TCPClientConnector(device: device)
        device.tcpClientConnector = connector
        device.events.connectFailed.handler = { _ in XCTFail("cancelled attempts must be silent") }
        connector.cancel()
        connector.connectTo(address: "127.0.0.1", port: 0)
        XCTAssertFalse(device.isConnected)
    }

    func testBonjourPrefersSharedLANOverPrivateCableAndLinkLocal() {
        func address(_ ip: String) -> Data {
            var value = sockaddr_in(); value.sin_family = sa_family_t(AF_INET)
            XCTAssertEqual(inet_pton(AF_INET, ip, &value.sin_addr), 1)
            return withUnsafeBytes(of: &value) { Data($0) }
        }
        func raw(_ ip: String) -> UInt32 {
            var value = in_addr(); _ = inet_pton(AF_INET, ip, &value); return value.s_addr
        }
        let candidates = [address("169.254.36.244"), address("10.77.0.2"), address("192.168.86.122")]
        XCTAssertEqual(preferredIPv4Endpoint(candidates, networks: [(raw("192.168.86.105"),raw("255.255.255.0"))]), "192.168.86.122")
        XCTAssertEqual(preferredIPv4Endpoint(candidates, networks: [(raw("10.77.0.1"),raw("255.255.255.252"))]), "10.77.0.2")
        XCTAssertEqual(preferredIPv4Endpoint([address("169.254.36.244")], networks: []), "169.254.36.244")
        XCTAssertNil(preferredIPv4Endpoint([Data([1,2])], networks: []))
    }
}
