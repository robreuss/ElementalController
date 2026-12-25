import Foundation
import Socket
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Control/telemetry packets should not wait for TCP's small-packet coalescing.
@discardableResult func configureLowLatencyTCP(_ socket: Socket) -> Bool {
    var enabled: Int32 = 1
    return setsockopt(socket.socketfd, Int32(IPPROTO_TCP), TCP_NODELAY,
                      &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
}
