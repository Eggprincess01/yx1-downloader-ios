import Foundation
import Darwin

enum NetworkDiscovery {
    /// 從本機 Wi-Fi (en0) IP 與子網路遮罩推算閘道器候選 IP，並加上常見行車記錄器預設 IP
    static func candidateHostIPs() -> [String] {
        var candidates: [String] = []

        if let (ip, mask) = getWiFiIPv4AndMask() {
            let network = ip & mask
            let gateway1 = network | 1
            let gateway254 = network | 254
            candidates.append(ipv4ToString(gateway1))
            candidates.append(ipv4ToString(gateway254))
        }

        let commonDefaults = [
            "192.72.1.1",
            "192.168.1.254",
            "192.168.0.1",
            "192.168.1.1",
            "192.168.42.1",
            "192.168.169.1"
        ]
        for ip in commonDefaults where !candidates.contains(ip) {
            candidates.append(ip)
        }
        return candidates
    }

    private static func getWiFiIPv4AndMask() -> (UInt32, UInt32)? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let interface = current.pointee
            let addrFamily = interface.ifa_addr.pointee.sa_family
            if addrFamily == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                if name == "en0" {
                    let addr = interface.ifa_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                    let mask = interface.ifa_netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                    return (UInt32(bigEndian: addr), UInt32(bigEndian: mask))
                }
            }
            ptr = interface.ifa_next
        }
        return nil
    }

    private static func ipv4ToString(_ ip: UInt32) -> String {
        let b1 = (ip >> 24) & 0xFF
        let b2 = (ip >> 16) & 0xFF
        let b3 = (ip >> 8) & 0xFF
        let b4 = ip & 0xFF
        return "\(b1).\(b2).\(b3).\(b4)"
    }
}
