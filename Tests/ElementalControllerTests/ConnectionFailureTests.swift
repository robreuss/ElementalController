import XCTest
@testable import ElementalController

final class ConnectionFailureTests: XCTestCase {
    func testFailedConnectorNotifiesDeviceFailureHandler() {
        let failure = expectation(description: "The device reports its failed TCP connection")
        failure.assertForOverFulfill = true
        let device = ServerDevice(serviceName: "ConnectionTest", displayName: "Invalid endpoint test")
        device.events.connectFailed.handler = { failedDevice in
            XCTAssertTrue(failedDevice === device)
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertFalse(failedDevice.isConnected)
            failure.fulfill()
        }
        device.events.connected.handler = { _ in XCTFail("An invalid endpoint cannot connect") }

        // Port zero is rejected by BlueSocket before any network traffic. This
        // exercises the connector's error path without firewall/timing assumptions.
        let connector = TCPClientConnector(device: device)
        connector.connectTo(address: "127.0.0.1", port: 0)
        wait(for: [failure], timeout: 5)
    }
}
