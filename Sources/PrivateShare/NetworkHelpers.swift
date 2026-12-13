import Foundation
import CoreImage
import AppKit

enum NetworkHelpers {
    static let transferPort: UInt16 = 8988
    static let serviceType = "_easyshare._tcp"
    static let servicePrefix = "EasyShare_"
    static let protocolMagic: UInt32 = 0x45534832 // "ESH2"

    static var deviceDisplayName: String {
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    }

    static func localIPv4Addresses() -> [(iface: String, ip: String)] {
        var results: [(String, String)] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return results }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostBuffer, socklen_t(hostBuffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: hostBuffer)
                    let name = String(cString: current.pointee.ifa_name)
                    if !ip.hasPrefix("127.") {
                        results.append((name, ip))
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return results.sorted { lhs, rhs in
            let lScore = lhs.0.hasPrefix("en") ? 0 : 1
            let rScore = rhs.0.hasPrefix("en") ? 0 : 1
            return lScore < rScore
        }
    }

    static func qrPayload(host: String, port: UInt16 = transferPort) -> String {
        "EASYSHARE|TCP|\(host)|\(port)|\(deviceDisplayName)"
    }

    static func generateQRCode(from string: String, size: CGFloat = 220) -> NSImage? {
        guard let data = string.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scale = size / output.extent.width
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let rep = NSCIImageRep(ciImage: scaled)
        let nsImage = NSImage(size: rep.size)
        nsImage.addRepresentation(rep)
        return nsImage
    }
}
