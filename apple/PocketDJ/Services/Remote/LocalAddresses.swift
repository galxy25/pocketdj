#if os(iOS) || os(macOS)
import Foundation

/// This device's IPv4 addresses, for `pocketdj remote … --host` when the network hides devices.
enum LocalAddresses {
    static func current() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var found: [(name: String, address: String)] = []
        var next = head
        while let p = next {
            next = p.pointee.ifa_next
            guard let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  p.pointee.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            found.append((String(cString: p.pointee.ifa_name), String(cString: buf)))
        }
        return usable(found)
    }

    /// Wi-Fi / Ethernet first, then a phone's own hotspot (bridge, 172.20.10.x), then Tailscale (100.64/10).
    /// Everything else (loopback, cellular, self-assigned, VM bridges, other VPNs) can't be reached by a remote.
    static func usable(_ all: [(name: String, address: String)]) -> [String] {
        func rank(_ name: String, _ a: String) -> Int? {
            let o = a.split(separator: ".").compactMap { Int($0) }
            guard o.count == 4, o[0] != 127, !(o[0] == 169 && o[1] == 254) else { return nil }
            if name.hasPrefix("en") { return 0 }
            if name.hasPrefix("bridge"), a.hasPrefix("172.20.10.") { return 1 }
            if name.hasPrefix("utun"), o[0] == 100, (64...127).contains(o[1]) { return 2 }
            return nil
        }
        var seen = Set<String>()
        return all.compactMap { e in rank(e.name, e.address).map { ($0, e.address) } }
            .sorted { $0.0 < $1.0 }.map(\.1).filter { seen.insert($0).inserted }
    }
}
#endif
