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

enum TCPFrameWriteError: Error { case timedOut, failed(Int32) }

/// A whole-frame deadline, including partial writes, on an O_NONBLOCK socket.
/// Callers serialize complete frames and handle read readiness separately.
func writeTCPFrame(_ data: Data, descriptor: Int32, timeout: TimeInterval = 0.2, cancelled: () -> Bool = { false }) throws {
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
        guard let base = bytes.baseAddress else { return }
        var offset = 0
        while offset < bytes.count {
            if cancelled() { throw CancellationError() }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw TCPFrameWriteError.timedOut }
            #if os(Linux)
            let count = Glibc.send(descriptor, base.advanced(by: offset), bytes.count-offset, Int32(MSG_DONTWAIT | MSG_NOSIGNAL))
            #else
            let count = Darwin.send(descriptor, base.advanced(by: offset), bytes.count-offset, Int32(MSG_DONTWAIT))
            #endif
            if count > 0 { offset += count; continue }
            let code = errno
            if count < 0 && code == EINTR { continue }
            guard count < 0 && (code == EAGAIN || code == EWOULDBLOCK) else { throw TCPFrameWriteError.failed(code) }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw TCPFrameWriteError.timedOut }
            var descriptor = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
            let result = poll(&descriptor, 1, Int32(max(1, min(25, ceil(remaining*1000)))))
            if result < 0 && errno != EINTR { throw TCPFrameWriteError.failed(errno) }
        }
    }
}

func closeTCPSocket(_ socket: Socket) {
    #if os(Linux)
    _ = Glibc.shutdown(socket.socketfd, Int32(SHUT_RDWR))
    #else
    _ = Darwin.shutdown(socket.socketfd, SHUT_RDWR)
    #endif
    socket.close()
}

func waitForTCPInput(_ descriptor: Int32) throws -> Bool {
    var item = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
    let result = poll(&item, 1, 100)
    if result < 0 {
        if errno == EINTR { return false }
        throw TCPFrameWriteError.failed(errno)
    }
    return result > 0
}

/// Empty Data means retry; nil is actual EOF, not a read timeout.
func readTCPChunk(_ descriptor: Int32, capacity: Int) throws -> Data? {
    var bytes = [UInt8](repeating: 0, count: capacity)
    #if os(Linux)
    let count = Glibc.recv(descriptor, &bytes, capacity, 0)
    #else
    let count = Darwin.recv(descriptor, &bytes, capacity, 0)
    #endif
    if count == 0 { return nil }
    if count > 0 { return Data(bytes.prefix(count)) }
    if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { return Data() }
    throw TCPFrameWriteError.failed(errno)
}
