import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var manager = TransferManager()
    @State private var queuedFiles: [URL] = []
    @State private var manualHostIP: String = ""
    @State private var isDropTargeted = false
    @State private var webQrMode = false

    var body: some View {
        HStack(spacing: 0) {
            // Left Column: Receive & QR Pairing
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .foregroundStyle(.blue)
                    Text("Receive on This Mac")
                        .font(.headline)
                    Spacer()
                    Circle()
                        .fill(manager.isListening ? Color.green : Color.red)
                        .frame(width: 9, height: 9)
                }

                if !manager.availableIPs.isEmpty {
                    Picker("Network IP", selection: $manager.selectedIP) {
                        ForEach(manager.availableIPs, id: \.ip) { item in
                            Text("\(item.ip) (\(item.iface))").tag(item.ip)
                        }
                    }
                    .labelsHidden()
                }

                Picker("QR Type", selection: $webQrMode) {
                    Text("App QR (Android)").tag(false)
                    Text("Web Browser QR").tag(true)
                }
                .pickerStyle(.segmented)

                let qrString = webQrMode
                    ? "http://\(manager.selectedIP):\(WebBridgeServer.webPort)"
                    : NetworkHelpers.qrPayload(host: manager.selectedIP)

                if !manager.selectedIP.isEmpty,
                   let qr = NetworkHelpers.generateQRCode(from: qrString) {
                    VStack(spacing: 8) {
                        Image(nsImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 190, height: 190)
                            .padding(10)
                            .background(Color.white)
                            .cornerRadius(12)

                        Text(webQrMode ? "Scan with iPhone / Browser Camera" : "Scan in Android PrivateShare")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Text(webQrMode
                             ? "http://\(manager.selectedIP):\(WebBridgeServer.webPort)"
                             : "\(manager.selectedIP):\(NetworkHelpers.transferPort)")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                } else {
                    Text("Connect Mac and Android to the same Wi-Fi or Hotspot.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Button {
                    let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
                        .appendingPathComponent("PrivateShare", isDirectory: true)
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(dir)
                } label: {
                    Label("Open Downloads/PrivateShare", systemImage: "folder")
                        .frame(maxWidth: .infinity)
                }

                Spacer()

                HStack {
                    Text(manager.statusMessage)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button {
                        manager.refreshNetworkInfo()
                        manager.startDiscovery()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("Refresh Network & Scan")
                }
            }
            .padding(16)
            .frame(width: 270)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            // Right Column: Send & Transfer History
            VStack(alignment: .leading, spacing: 14) {
                Text("Send Files to Android")
                    .font(.headline)

                // Dropzone / File Picker
                VStack(spacing: 8) {
                    Image(systemName: "arrow.up.doc")
                        .font(.title2)
                        .foregroundStyle(.blue)
                    Text(queuedFiles.isEmpty
                         ? "Drag & drop files here, or click Choose Files"
                         : "\(queuedFiles.count) file(s) ready to send")
                        .font(.subheadline)
                    if !queuedFiles.isEmpty {
                        Text(queuedFiles.map { $0.lastPathComponent }.joined(separator: ", "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    HStack {
                        Button("Choose Files...") {
                            pickFiles()
                        }
                        if !queuedFiles.isEmpty {
                            Button("Clear") {
                                queuedFiles.removeAll()
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(14)
                .background(isDropTargeted ? Color.blue.opacity(0.12) : Color.secondary.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [5]))
                        .foregroundStyle(isDropTargeted ? Color.blue : Color.secondary.opacity(0.4))
                )
                .cornerRadius(10)
                .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                    for provider in providers {
                        _ = provider.loadObject(ofClass: URL.self) { url, _ in
                            if let url {
                                DispatchQueue.main.async {
                                    if !queuedFiles.contains(url) {
                                        queuedFiles.append(url)
                                    }
                                }
                            }
                        }
                    }
                    return true
                }

                // Nearby Android Peers
                VStack(alignment: .leading, spacing: 6) {
                    Text("Nearby Devices (Wi-Fi / Hotspot)")
                        .font(.subheadline.weight(.medium))

                    if manager.peers.isEmpty {
                        Text("No receivers auto-discovered yet. Tap 'Receive Mode' on Android or enter IP below.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(manager.peers) { peer in
                            HStack {
                                Image(systemName: "iphone")
                                VStack(alignment: .leading) {
                                    Text(peer.name).font(.subheadline.weight(.medium))
                                    Text("\(peer.host):\(peer.port)").font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Send") {
                                    manager.sendFiles(queuedFiles, toHost: peer.host, port: peer.port, peerName: peer.name)
                                }
                                .disabled(queuedFiles.isEmpty)
                            }
                            .padding(8)
                            .background(Color.secondary.opacity(0.08))
                            .cornerRadius(8)
                        }
                    }

                    HStack {
                        TextField("Direct Android IP (e.g. 192.168.1.45)", text: $manualHostIP)
                            .textFieldStyle(.roundedBorder)
                        Button("Send to IP") {
                            let host = manualHostIP.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !host.isEmpty else { return }
                            manager.sendFiles(queuedFiles, toHost: host, peerName: host)
                        }
                        .disabled(queuedFiles.isEmpty || manualHostIP.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                Divider()

                // Transfer Activity
                Text("Transfers")
                    .font(.subheadline.weight(.medium))

                if manager.records.isEmpty {
                    Text("No transfers yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                } else {
                    List(manager.records) { rec in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Image(systemName: rec.direction == .sent ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                                    .foregroundStyle(rec.direction == .sent ? .blue : .green)
                                Text(rec.fileName)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                Spacer()
                                Text(ByteCountFormatter.string(fromByteCount: rec.sizeBytes, countStyle: .file))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if rec.status == .transferring {
                                ProgressView(value: rec.progress)
                            } else if rec.status == .failed {
                                Text(rec.errorMessage ?? "Failed")
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                            } else {
                                HStack {
                                    Text(rec.direction == .sent ? "Sent to \(rec.peerName)" : "Received from \(rec.peerName)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    if let path = rec.savedPath {
                                        Button("Reveal") {
                                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                                        }
                                        .buttonStyle(.link)
                                        .font(.caption2)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .listStyle(.inset)
                }
            }
            .padding(16)
            .frame(minWidth: 430, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 720, minHeight: 510)
        .onChange(of: queuedFiles) { newFiles in
            manager.updateStagedFiles(newFiles)
        }
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if panel.runModal() == .OK {
            for url in panel.urls where !queuedFiles.contains(url) {
                queuedFiles.append(url)
            }
        }
    }
}
