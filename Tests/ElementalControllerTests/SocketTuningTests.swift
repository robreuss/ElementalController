import XCTest
import Socket
@testable import ElementalController
#if os(Linux)
import Glibc
#else
import Darwin
#endif
final class SocketTuningTests: XCTestCase {
    func testDisablesNagleOnControlSocket() throws {
        let socket = try Socket.create()
        defer { socket.close() }
        XCTAssertTrue(configureLowLatencyTCP(socket))
        var enabled: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        XCTAssertEqual(getsockopt(socket.socketfd, Int32(IPPROTO_TCP), TCP_NODELAY, &enabled, &length), 0)
        XCTAssertNotEqual(enabled, 0)
    }
}
