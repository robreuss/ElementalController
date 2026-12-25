import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Bonjour can advertise Ethernet, Wi-Fi and transient link-local addresses.
/// Prefer a usable local IPv4 subnet over an unrelated or link-local endpoint.
func preferredIPv4Endpoint(_ addresses: [Data], networks: [(UInt32, UInt32)]? = nil) -> String? {
    let local = networks ?? localIPv4Networks()
    var choices: [(rank: Int, host: String)] = []
    for data in addresses where data.count >= MemoryLayout<sockaddr_in>.size {
        var address = sockaddr_in()
        _ = withUnsafeMutableBytes(of: &address) { data.copyBytes(to: $0, count: MemoryLayout<sockaddr_in>.size) }
        guard Int32(address.sin_family) == AF_INET else { continue }
        let raw = address.sin_addr.s_addr
        let linkLocal = UInt32(bigEndian: raw) & 0xffff0000 == 0xa9fe0000
        let onSubnet = local.contains { raw & $0.1 == $0.0 & $0.1 }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &address.sin_addr, &buffer, socklen_t(buffer.count)) != nil else { continue }
        choices.append((rank: (linkLocal ? 2 : 0) + (onSubnet ? 0 : 1), host: String(cString: buffer)))
    }
    return choices.enumerated().min { a,b in
        a.element.rank == b.element.rank ? a.offset < b.offset : a.element.rank < b.element.rank
    }?.element.host
}

private func localIPv4Networks() -> [(UInt32, UInt32)] {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0, let start = first else { return [] }
    defer { freeifaddrs(first) }
    var result: [(UInt32, UInt32)] = []
    var next: UnsafeMutablePointer<ifaddrs>? = start
    while let item = next {
        defer { next = item.pointee.ifa_next }
        guard let address = item.pointee.ifa_addr, let mask = item.pointee.ifa_netmask,
              Int32(address.pointee.sa_family) == AF_INET,
              item.pointee.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
        let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
        let netmask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
        result.append((ip, netmask))
    }
    return result
}
