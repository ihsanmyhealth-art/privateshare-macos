import Foundation
import Network
import Combine
import AppKit

@MainActor
final class TransferManager: ObservableObject {
    @Published var peers: [DiscoveredPeer] = []
    @Published var records: [TransferRecord] = []
    @Published var isListening = false
    @Published var statusMessage = "Starting..."
    @Published var availableIPs: [(iface: String, ip: String)] = []
    @Published var selectedIP: String = ""

    private var listener: NWListener?
    private var browser: NWBrowser?
    private var peerMap: [String: DiscoveredPeer] = [:]
    private let webBridge = WebBridgeServer()

    init() {
        refreshNetworkInfo()
        setupWebBridgeCallbacks()
        startReceiver()
        startDiscovery()
    }

    func refreshNetworkInfo() {
        let ips = NetworkHelpers.localIPv4Addresses()
        availableIPs = ips
        if !ips.contains(where: { $0.ip == selectedIP }) {
            selectedIP = ips.first?.ip ?? ""
        }
    }

    func startReceiver() {
        stopReceiver()
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let port = NWEndpoint.Port(rawValue: NetworkHelpers.transferPort)!
            let newListener = try NWListener(using: params, on: port)

            let cleanHost = NetworkHelpers.deviceDisplayName.replacingOccurrences(of: " ", with: "_")
            newListener.service = NWListener.Service(
                name: "\(NetworkHelpers.servicePrefix)\(cleanHost)",
                type: NetworkHelpers.serviceType
            )

            newListener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.isListening = true
                        let ipLabel = self.selectedIP.isEmpty ? "LAN" : self.selectedIP
                        self.statusMessage = "Ready to receive on \(ipLabel):\(NetworkHelpers.transferPort)"
                    case .failed(let error):
                        self.isListening = false
                        self.statusMessage = "Listener error: \(error.localizedDescription)"
                    case .cancelled:
                        self.isListening = false
                    default:
                        break
                    }
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    self?.handleIncomingConnection(connection)
                }
            }

            newListener.start(queue: DispatchQueue.global(qos: .userInitiated))
            listener = newListener
            webBridge.start(port: WebBridgeServer.webPort)
        } catch {
            statusMessage = "Failed to bind port \(NetworkHelpers.transferPort): \(error.localizedDescription)"
        }
    }


    func updateStagedFiles(_ urls: [URL]) {
        webBridge.stagedFiles = urls
    }

    private func setupWebBridgeCallbacks() {
        webBridge.onIncomingFileStart = { [weak self] fileName, fileSize, remoteLabel in
            await MainActor.run {
                let rec = TransferRecord(
                    fileName: fileName,
                    sizeBytes: fileSize,
                    direction: .received,
                    status: .transferring,
                    progress: 0,
                    peerName: remoteLabel
                )
                self?.records.insert(rec, at: 0)
                self?.statusMessage = "Web receiving \(fileName)..."
                return rec.id
            }
        }
        webBridge.onIncomingFileProgress = { [weak self] recId, frac in
            await MainActor.run {
                if let pos = self?.records.firstIndex(where: { $0.id == recId }) {
                    self?.records[pos].progress = frac
                }
            }
        }
        webBridge.onIncomingFileCompleted = { [weak self] recId, safeName, savedPath in
            await MainActor.run {
                if let pos = self?.records.firstIndex(where: { $0.id == recId }) {
                    self?.records[pos].progress = 1.0
                    self?.records[pos].status = .completed
                    self?.records[pos].savedPath = savedPath
                }
                self?.statusMessage = "Web saved \(safeName) to Downloads/PrivateShare"
            }
        }
        webBridge.onIncomingFileFailed = { [weak self] recId, err in
            await MainActor.run {
                if let pos = self?.records.firstIndex(where: { $0.id == recId }) {
                    self?.records[pos].status = .failed
                    self?.records[pos].errorMessage = err
                }
                self?.statusMessage = "Web receive error: \(err)"
            }
        }
    }

    func stopReceiver() {
        listener?.cancel()
        listener = nil
        webBridge.stop()
        isListening = false
    }

    func startDiscovery() {
        stopDiscovery()
        peerMap.removeAll()
        peers = []

        let descriptor = NWBrowser.Descriptor.bonjour(type: NetworkHelpers.serviceType, domain: nil)
        let params = NWParameters()
        params.includePeerToPeer = true
        let newBrowser = NWBrowser(for: descriptor, using: params)

        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in
                self?.resolveBrowseResults(results)
            }
        }

        newBrowser.start(queue: DispatchQueue.global(qos: .utility))
        browser = newBrowser
    }

    func stopDiscovery() {
        browser?.cancel()
        browser = nil
    }

    private func resolveBrowseResults(_ results: Set<NWBrowser.Result>) {
        let ownServiceName = "\(NetworkHelpers.servicePrefix)\(NetworkHelpers.deviceDisplayName.replacingOccurrences(of: " ", with: "_"))"
        var activeKeys = Set<String>()

        for result in results {
            guard case let .service(name, _, _, _) = result.endpoint else { continue }
            if name == ownServiceName { continue }
            activeKeys.insert(name)

            if peerMap[name] == nil {
                let displayName = name
                    .replacingOccurrences(of: NetworkHelpers.servicePrefix, with: "")
                    .replacingOccurrences(of: "_", with: " ")
                resolveEndpoint(result.endpoint, key: name, displayName: displayName)
            }
        }

        peerMap = peerMap.filter { activeKeys.contains($0.key) }
        peers = Array(peerMap.values).sorted { $0.name < $1.name }
    }

    private func resolveEndpoint(_ endpoint: NWEndpoint, key: String, displayName: String) {
        let conn = NWConnection(to: endpoint, using: .tcp)
        conn.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                if let remoteEndpoint = conn.currentPath?.remoteEndpoint,
                   case let .hostPort(host, port) = remoteEndpoint {
                    var ipString = "\(host)"
                    if let pct = ipString.firstIndex(of: "%") {
                        ipString = String(ipString[..<pct])
                    }
                    let portNum = port.rawValue
                    Task { @MainActor in
                        guard let self else { return }
                        if !self.availableIPs.contains(where: { $0.ip == ipString }) {
                            self.peerMap[key] = DiscoveredPeer(
                                id: key,
                                name: displayName.isEmpty ? "Android Peer" : displayName,
                                host: ipString,
                                port: portNum
                            )
                            self.peers = Array(self.peerMap.values).sorted { $0.name < $1.name }
                        }
                    }
                }
                conn.cancel()
            } else if case .failed = state {
                conn.cancel()
            }
        }
        conn.start(queue: DispatchQueue.global(qos: .utility))
    }

    func sendFiles(_ urls: [URL], toHost host: String, port: UInt16 = NetworkHelpers.transferPort, peerName: String) {
        let validURLs = urls.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? true }
        guard !validURLs.isEmpty else { return }

        var recordIndices: [UUID] = []
        for url in validURLs {
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            let rec = TransferRecord(
                fileName: url.lastPathComponent,
                sizeBytes: size,
                direction: .sent,
                status: .transferring,
                progress: 0,
                peerName: peerName
            )
            records.insert(rec, at: 0)
            recordIndices.append(rec.id)
        }

        statusMessage = "Connecting to \(peerName) (\(host))..."

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try Self.performTcpSend(
                    host: host,
                    port: port,
                    urls: validURLs,
                    onProgress: { idx, frac in
                        let id = recordIndices[idx]
                        Task { @MainActor in
                            if let pos = self?.records.firstIndex(where: { $0.id == id }) {
                                self?.records[pos].progress = frac
                            }
                        }
                    },
                    onCompleted: { idx in
                        let id = recordIndices[idx]
                        Task { @MainActor in
                            if let pos = self?.records.firstIndex(where: { $0.id == id }) {
                                self?.records[pos].progress = 1.0
                                self?.records[pos].status = .completed
                            }
                        }
                    }
                )
                Task { @MainActor in
                    self?.statusMessage = "Sent \(validURLs.count) file(s) to \(peerName)"
                }
            } catch {
                Task { @MainActor in
                    self?.statusMessage = "Send failed: \(error.localizedDescription)"
                    for id in recordIndices {
                        if let pos = self?.records.firstIndex(where: { $0.id == id }),
                           self?.records[pos].status != .completed {
                            self?.records[pos].status = .failed
                            self?.records[pos].errorMessage = error.localizedDescription
                        }
                    }
                }
            }
        }
    }

    nonisolated private static func performTcpSend(
        host: String,
        port: UInt16,
        urls: [URL],
        onProgress: @escaping (Int, Double) -> Void,
        onCompleted: @escaping (Int) -> Void
    ) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "PrivateShare", code: 1, userInfo: [NSLocalizedDescriptionKey: "Socket creation failed"]) }
        defer { close(fd) }

        var noDelay: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
            throw NSError(domain: "PrivateShare", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid IPv4 address: \(host)"])
        }

        let connectRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connectRes == 0 else {
            throw NSError(domain: "PrivateShare", code: 3, userInfo: [NSLocalizedDescriptionKey: "Connection refused or timed out (\(host):\(port))"])
        }

        // Header: magic + count
        var header = Data()
        header.appendBigEndian(NetworkHelpers.protocolMagic)
        header.appendBigEndian(Int32(urls.count))
        try writeAll(fd: fd, data: header)

        let chunkSize = 64 * 1024
        for (idx, url) in urls.enumerated() {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }

            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let fileSize = (attrs[.size] as? Int64) ?? 0
            let fileName = url.lastPathComponent

            var meta = Data()
            try meta.appendJavaUTF(fileName)
            meta.appendBigEndian(fileSize)
            try writeAll(fd: fd, data: meta)

            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }

            var sent: Int64 = 0
            while true {
                let chunk = try handle.read(upToCount: chunkSize) ?? Data()
                if chunk.isEmpty { break }
                try writeAll(fd: fd, data: chunk)
                sent += Int64(chunk.count)
                if fileSize > 0 {
                    onProgress(idx, min(1.0, Double(sent) / Double(fileSize)))
                }
            }
            onProgress(idx, 1.0)
            onCompleted(idx)
        }

        // Wait for 0x06 ACK
        var ack: UInt8 = 0
        _ = read(fd, &ack, 1)
    }

    private func handleIncomingConnection(_ connection: NWConnection) {
        let remoteLabel: String = {
            if case let .hostPort(host, _) = connection.endpoint {
                var s = "\(host)"
                if let pct = s.firstIndex(of: "%") { s = String(s[..<pct]) }
                return s
            }
            return "Android Peer"
        }()

        connection.start(queue: DispatchQueue.global(qos: .userInitiated))

        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let magicData = try await Self.receiveExact(connection: connection, length: 4)
                let magic = magicData.readBigEndianUInt32()
                guard magic == NetworkHelpers.protocolMagic else {
                    connection.cancel()
                    return
                }

                let countData = try await Self.receiveExact(connection: connection, length: 4)
                let fileCount = Int(countData.readBigEndianInt32())
                guard fileCount > 0 && fileCount <= 5000 else {
                    connection.cancel()
                    return
                }

                let downloadsDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
                    .appendingPathComponent("PrivateShare", isDirectory: true)
                try FileManager.default.createDirectory(at: downloadsDir, withIntermediateDirectories: true)

                for _ in 0..<fileCount {
                    let utfLenData = try await Self.receiveExact(connection: connection, length: 2)
                    let utfLen = Int(utfLenData.readBigEndianUInt16())
                    let nameData = try await Self.receiveExact(connection: connection, length: utfLen)
                    let rawName = String(data: nameData, encoding: .utf8) ?? "received_file"
                    let safeName = (rawName as NSString).lastPathComponent

                    let sizeData = try await Self.receiveExact(connection: connection, length: 8)
                    let fileSize = sizeData.readBigEndianInt64()

                    let recId = await MainActor.run { () -> UUID in
                        let rec = TransferRecord(
                            fileName: safeName,
                            sizeBytes: fileSize,
                            direction: .received,
                            status: .transferring,
                            progress: 0,
                            peerName: remoteLabel
                        )
                        self?.records.insert(rec, at: 0)
                        self?.statusMessage = "Receiving \(safeName)..."
                        return rec.id
                    }

                    let destURL = Self.uniqueDestinationURL(in: downloadsDir, preferredName: safeName)
                    FileManager.default.createFile(atPath: destURL.path, contents: nil)
                    let handle = try FileHandle(forWritingTo: destURL)

                    var remaining = fileSize
                    var received: Int64 = 0
                    while remaining > 0 {
                        let toRead = Int(min(remaining, 64 * 1024))
                        let chunk = try await Self.receiveExact(connection: connection, length: toRead)
                        try handle.write(contentsOf: chunk)
                        remaining -= Int64(chunk.count)
                        received += Int64(chunk.count)
                        if fileSize > 0 {
                            let frac = min(1.0, Double(received) / Double(fileSize))
                            await MainActor.run {
                                if let pos = self?.records.firstIndex(where: { $0.id == recId }) {
                                    self?.records[pos].progress = frac
                                }
                            }
                        }
                    }
                    try handle.close()

                    await MainActor.run {
                        if let pos = self?.records.firstIndex(where: { $0.id == recId }) {
                            self?.records[pos].progress = 1.0
                            self?.records[pos].status = .completed
                            self?.records[pos].savedPath = destURL.path
                        }
                        self?.statusMessage = "Saved \(safeName) to Downloads/PrivateShare"
                    }
                }

                // Send 0x06 ACK
                let ack = Data([0x06])
                connection.send(content: ack, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            } catch {
                await MainActor.run {
                    self?.statusMessage = "Receive error: \(error.localizedDescription)"
                }
                connection.cancel()
            }
        }
    }

    nonisolated private static func receiveExact(connection: NWConnection, length: Int) async throws -> Data {
        if length == 0 { return Data() }
        var buffer = Data()
        buffer.reserveCapacity(length)

        while buffer.count < length {
            let needed = length - buffer.count
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                connection.receive(minimumIncompleteLength: 1, maximumLength: needed) { data, _, isComplete, error in
                    if let error {
                        cont.resume(throwing: error)
                    } else if let data, !data.isEmpty {
                        cont.resume(returning: data)
                    } else if isComplete {
                        cont.resume(throwing: NSError(domain: "PrivateShare", code: 4, userInfo: [NSLocalizedDescriptionKey: "Unexpected EOF"]))
                    } else {
                        cont.resume(returning: Data())
                    }
                }
            }
            buffer.append(chunk)
        }
        return buffer
    }

    nonisolated private static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let written = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if written <= 0 {
                    throw NSError(domain: "PrivateShare", code: 5, userInfo: [NSLocalizedDescriptionKey: "Socket write failed"])
                }
                offset += written
            }
        }
    }

    nonisolated private static func uniqueDestinationURL(in dir: URL, preferredName: String) -> URL {
        var candidate = dir.appendingPathComponent(preferredName)
        let stem = (preferredName as NSString).deletingPathExtension
        let ext = (preferredName as NSString).pathExtension
        var counter = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            let nextName = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            candidate = dir.appendingPathComponent(nextName)
            counter += 1
        }
        return candidate
    }
}

private extension Data {
    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    mutating func appendJavaUTF(_ string: String) throws {
        let utf8 = Data(string.utf8)
        guard utf8.count <= Int(UInt16.max) else {
            throw NSError(domain: "PrivateShare", code: 6, userInfo: [NSLocalizedDescriptionKey: "Filename too long"])
        }
        appendBigEndian(UInt16(utf8.count))
        append(utf8)
    }

    func readBigEndianUInt16() -> UInt16 {
        withUnsafeBytes { $0.load(as: UInt16.self).bigEndian }
    }

    func readBigEndianUInt32() -> UInt32 {
        withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
    }

    func readBigEndianInt32() -> Int32 {
        withUnsafeBytes { $0.load(as: Int32.self).bigEndian }
    }

    func readBigEndianInt64() -> Int64 {
        withUnsafeBytes { $0.load(as: Int64.self).bigEndian }
    }
}
