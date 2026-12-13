import Foundation

struct DiscoveredPeer: Identifiable, Hashable {
    let id: String
    let name: String
    let host: String
    let port: UInt16
}

enum TransferDirection {
    case sent, received
}

enum TransferStatus {
    case transferring, completed, failed
}

struct TransferRecord: Identifiable {
    let id = UUID()
    let fileName: String
    let sizeBytes: Int64
    let direction: TransferDirection
    var status: TransferStatus
    var progress: Double
    let peerName: String
    var savedPath: String?
    var errorMessage: String?
}
