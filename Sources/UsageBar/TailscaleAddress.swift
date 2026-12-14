import Foundation
import Darwin

enum TailscaleAddress {
    static func local() -> String? {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return nil }
        defer { freeifaddrs(addresses) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let interface = entry.pointee
            guard String(cString: interface.ifa_name).hasPrefix("en"),
                  interface.ifa_flags & UInt32(IFF_UP) != 0,
                  let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var value = sockaddr_in()
            memcpy(&value, address, MemoryLayout<sockaddr_in>.size)
            let ip = String(cString: inet_ntoa(value.sin_addr))
            let parts = ip.split(separator: ".").compactMap { Int($0) }
            if parts.count == 4 && (parts[0] == 10 || (parts[0] == 192 && parts[1] == 168)
                || (parts[0] == 172 && (16...31).contains(parts[1]))) { return ip }
        }
        return nil
    }

    // 取本机 Tailscale IPv4 (100.64.0.0/10)；取不到返回 nil。
    static func current() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            let a = p.pointee.ifa_addr
            if a?.pointee.sa_family == UInt8(AF_INET) {
                var addr = sockaddr_in()
                memcpy(&addr, a, MemoryLayout<sockaddr_in>.size)
                let ip = String(cString: inet_ntoa(addr.sin_addr))
                if ip.hasPrefix("100.") {
                    let second = Int(ip.split(separator: ".")[1]) ?? 0
                    if (64...127).contains(second) { return ip }  // 100.64/10
                }
            }
            ptr = p.pointee.ifa_next
        }
        return nil
    }
}
