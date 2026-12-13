import Foundation
import CommonCrypto

/// Lightweight HTTP + RFC-6455 Binary WebSocket server on port 8989.
/// - Serves an embedded mobile/desktop Web UI at http://<mac-ip>:8989/
/// - Accepts binary ESH2 WebSocket uploads at ws://<mac-ip>:8989/ws
/// - Lets browsers download files staged in the Mac's queue via /api/files and /download?i=<idx>
final class WebBridgeServer {
    static let webPort: UInt16 = 8989
    private static let wsGuid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    private var listenFd: Int32 = -1
    private var isRunning = false
    private let lock = NSLock()
    private var _stagedFiles: [URL] = []

    var stagedFiles: [URL] {
        get { lock.withLock { _stagedFiles } }
        set { lock.withLock { _stagedFiles = newValue } }
    }

    var onIncomingFileStart: ((String, Int64, String) async -> UUID)?
    var onIncomingFileProgress: ((UUID, Double) async -> Void)?
    var onIncomingFileCompleted: ((UUID, String, String) async -> Void)?
    var onIncomingFileFailed: ((UUID, String) async -> Void)?

    func start(port: UInt16 = WebBridgeServer.webPort) {
        stop()
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, listen(fd, 16) == 0 else {
            close(fd)
            return
        }

        listenFd = fd
        isRunning = true

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while let self, self.isRunning {
                var clientAddr = sockaddr_in()
                var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFd = withUnsafeMutablePointer(to: &clientAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        accept(fd, $0, &addrLen)
                    }
                }
                if clientFd < 0 {
                    if !self.isRunning { break }
                    continue
                }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                inet_ntop(AF_INET, &clientAddr.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN))
                let remoteIp = String(cString: buf)

                DispatchQueue.global(qos: .userInitiated).async {
                    self.handleClient(fd: clientFd, remoteIp: remoteIp)
                }
            }
        }
    }

    func stop() {
        isRunning = false
        if listenFd >= 0 {
            close(listenFd)
            listenFd = -1
        }
    }

    private func handleClient(fd: Int32, remoteIp: String) {
        defer { close(fd) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        guard let requestLine = readAsciiLine(fd: fd) else { return }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let path = String(parts[1])

        var headers: [String: String] = [:]
        while let line = readAsciiLine(fd: fd), !line.isEmpty {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        if headers["upgrade"]?.lowercased() == "websocket", let wsKey = headers["sec-websocket-key"] {
            let acceptKey = computeWebSocketAccept(key: wsKey)
            let handshake =
                "HTTP/1.1 101 Switching Protocols\r\n" +
                "Upgrade: websocket\r\n" +
                "Connection: Upgrade\r\n" +
                "Sec-WebSocket-Accept: \(acceptKey)\r\n\r\n"
            _ = writeAll(fd: fd, data: Data(handshake.utf8))
            handleWebSocketEsh2(fd: fd, remoteIp: remoteIp)
        } else if path.hasPrefix("/api/files") {
            let files = stagedFiles
            let items: [String] = files.enumerated().map { idx, url in
                let name = url.lastPathComponent
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
                return "{\"index\":\(idx),\"name\":\"\(name)\",\"size\":\(size)}"
            }
            let body = Data("[\(items.joined(separator: ","))]".utf8)
            writeHttpResponse(fd: fd, status: "200 OK", contentType: "application/json; charset=utf-8", body: body)
        } else if path.hasPrefix("/download") {
            let idxStr = path.components(separatedBy: "i=").last?.components(separatedBy: "&").first ?? "-1"
            let idx = Int(idxStr) ?? -1
            let files = stagedFiles
            guard idx >= 0 && idx < files.count else {
                writeHttpResponse(fd: fd, status: "404 Not Found", contentType: "text/plain", body: Data("File not found".utf8))
                return
            }
            let url = files[idx]
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }

            guard let handle = try? FileHandle(forReadingFrom: url) else {
                writeHttpResponse(fd: fd, status: "404 Not Found", contentType: "text/plain", body: Data("Cannot open file".utf8))
                return
            }
            defer { try? handle.close() }

            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            let encoded = url.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "download.bin"
            var header = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n"
            if size > 0 { header += "Content-Length: \(size)\r\n" }
            header += "Content-Disposition: attachment; filename*=UTF-8''\(encoded)\r\nConnection: close\r\n\r\n"
            guard writeAll(fd: fd, data: Data(header.utf8)) else { return }

            while true {
                let chunk = (try? handle.read(upToCount: 64 * 1024)) ?? Data()
                if chunk.isEmpty { break }
                if !writeAll(fd: fd, data: chunk) { break }
            }
        } else {
            let body = Data(Self.embeddedHtml.utf8)
            writeHttpResponse(fd: fd, status: "200 OK", contentType: "text/html; charset=utf-8", body: body)
        }
    }

    private func handleWebSocketEsh2(fd: Int32, remoteIp: String) {
        let reader = WebSocketByteReader(fd: fd)
        let sem = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) { [weak self] in
            defer { sem.signal() }
            do {
                let magicData = try reader.readExact(4)
                let magic = magicData.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
                guard magic == NetworkHelpers.protocolMagic else { return }

                let countData = try reader.readExact(4)
                let fileCount = Int(countData.withUnsafeBytes { $0.load(as: Int32.self).bigEndian })
                guard fileCount > 0 && fileCount <= 5000 else { return }

                let downloadsDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
                    .appendingPathComponent("PrivateShare", isDirectory: true)
                try FileManager.default.createDirectory(at: downloadsDir, withIntermediateDirectories: true)

                for _ in 0..<fileCount {
                    let utfLenData = try reader.readExact(2)
                    let utfLen = Int(utfLenData.withUnsafeBytes { $0.load(as: UInt16.self).bigEndian })
                    let nameData = try reader.readExact(utfLen)
                    let rawName = String(data: nameData, encoding: .utf8) ?? "received_file"
                    let safeName = (rawName as NSString).lastPathComponent

                    let sizeData = try reader.readExact(8)
                    let fileSize = sizeData.withUnsafeBytes { $0.load(as: Int64.self).bigEndian }

                    let recId = await self?.onIncomingFileStart?(safeName, fileSize, "Web (\(remoteIp))") ?? UUID()
                    let destURL = Self.uniqueDestinationURL(in: downloadsDir, preferredName: safeName)
                    FileManager.default.createFile(atPath: destURL.path, contents: nil)
                    let handle = try FileHandle(forWritingTo: destURL)

                    do {
                        var remaining = fileSize
                        var received: Int64 = 0
                        while remaining > 0 {
                            let toRead = Int(min(remaining, 64 * 1024))
                            let chunk = try reader.readExact(toRead)
                            try handle.write(contentsOf: chunk)
                            remaining -= Int64(chunk.count)
                            received += Int64(chunk.count)
                            if fileSize > 0 {
                                await self?.onIncomingFileProgress?(recId, min(1.0, Double(received) / Double(fileSize)))
                            }
                        }
                        try handle.close()
                        await self?.onIncomingFileCompleted?(recId, safeName, destURL.path)
                    } catch {
                        try? handle.close()
                        await self?.onIncomingFileFailed?(recId, error.localizedDescription)
                        throw error
                    }
                }

                // Send 1-byte RFC-6455 binary frame containing 0x06 ACK
                _ = self?.writeAll(fd: fd, data: Data([0x82, 0x01, 0x06]))
            } catch {
                // Connection closed or failed
            }
        }
        sem.wait()
    }

    private func readAsciiLine(fd: Int32) -> String? {
        var bytes: [UInt8] = []
        var ch: UInt8 = 0
        while true {
            let n = Darwin.read(fd, &ch, 1)
            if n <= 0 { return bytes.isEmpty ? nil : String(bytes: bytes, encoding: .utf8) }
            if ch == 10 { break }
            if ch != 13 { bytes.append(ch) }
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    private func computeWebSocketAccept(key: String) -> String {
        let combined = Data((key.trimmingCharacters(in: .whitespacesAndNewlines) + Self.wsGuid).utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        combined.withUnsafeBytes {
            _ = CC_SHA1($0.baseAddress, CC_LONG(combined.count), &digest)
        }
        return Data(digest).base64EncodedString()
    }

    private func writeHttpResponse(fd: Int32, status: String, contentType: String, body: Data) {
        let header =
            "HTTP/1.1 \(status)\r\n" +
            "Content-Type: \(contentType)\r\n" +
            "Content-Length: \(body.count)\r\n" +
            "Cache-Control: no-store\r\n" +
            "Connection: close\r\n\r\n"
        _ = writeAll(fd: fd, data: Data(header.utf8))
        _ = writeAll(fd: fd, data: body)
    }

    @discardableResult
    private func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return false }
            var offset = 0
            while offset < data.count {
                let written = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if written <= 0 { return false }
                offset += written
            }
            return true
        }
    }

    private static func uniqueDestinationURL(in dir: URL, preferredName: String) -> URL {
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

    private static let embeddedHtml = """
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8" />
<meta name="viewport" content="width=device-width, initial-scale=1.0" />
<title>PrivateShare Mac Web Bridge</title>
<style>
  :root { color-scheme: dark; }
  body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; background: #0f172a; color: #f8fafc; margin: 0; padding: 16px; }
  .wrap { max-width: 560px; margin: 0 auto; }
  .card { background: #1e293b; border: 1px solid #334155; border-radius: 16px; padding: 18px; margin-bottom: 16px; }
  h1 { font-size: 1.25rem; margin: 0 0 6px; }
  p { color: #94a3b8; font-size: 0.9rem; margin: 0 0 14px; }
  .btn { display: block; width: 100%; background: #3b82f6; color: #fff; border: none; border-radius: 12px; padding: 14px; font-size: 1rem; font-weight: 600; cursor: pointer; text-align: center; box-sizing: border-box; text-decoration: none; }
  .btn:disabled { opacity: 0.5; cursor: not-allowed; }
  .btn-sec { background: #334155; margin-top: 8px; }
  input[type=file] { display: none; }
  .prog-bg { width: 100%; height: 10px; background: #0f172a; border-radius: 999px; overflow: hidden; margin-top: 12px; }
  .prog-bar { height: 100%; width: 0%; background: #22c55e; transition: width 0.1s; }
  .status { font-size: 0.85rem; color: #cbd5e1; margin-top: 10px; word-break: break-word; }
  .item { display: flex; justify-content: space-between; align-items: center; padding: 10px 0; border-bottom: 1px solid #334155; gap: 8px; }
  .item:last-child { border-bottom: none; }
  .dl { background: #10b981; color: #052e16; padding: 6px 12px; border-radius: 8px; font-weight: 600; font-size: 0.85rem; text-decoration: none; white-space: nowrap; }
</style>
</head>
<body>
<div class="wrap">
  <div class="card">
    <h1>PrivateShare Direct to Mac</h1>
    <p>Connected directly to macOS over local Wi-Fi (ESH2 Binary WebSocket).</p>
    <label class="btn" for="picker">Select Files to Send to Mac</label>
    <input id="picker" type="file" multiple />
    <div id="fileList" class="status">No files selected.</div>
    <button id="sendBtn" class="btn btn-sec" disabled>Send Selected Files</button>
    <div class="prog-bg"><div id="bar" class="prog-bar"></div></div>
    <div id="status" class="status">Ready.</div>
  </div>

  <div class="card">
    <h1>Available from Mac</h1>
    <p>Files queued in the Mac app appear here for instant download.</p>
    <div id="macFiles" class="status">Checking...</div>
    <button class="btn btn-sec" onclick="refreshMacFiles()">Refresh List</button>
  </div>
</div>

<script>
const picker = document.getElementById('picker');
const sendBtn = document.getElementById('sendBtn');
const fileList = document.getElementById('fileList');
const statusEl = document.getElementById('status');
const bar = document.getElementById('bar');
let chosen = [];

picker.addEventListener('change', () => {
  chosen = Array.from(picker.files || []);
  if (!chosen.length) {
    fileList.textContent = 'No files selected.';
    sendBtn.disabled = true;
    return;
  }
  const totalMb = (chosen.reduce((a, f) => a + f.size, 0) / (1024 * 1024)).toFixed(2);
  fileList.textContent = chosen.length + ' file(s) selected (' + totalMb + ' MB)';
  sendBtn.disabled = false;
});

function encodeUtfHeader(name, size) {
  const nameBytes = new TextEncoder().encode(name);
  const buf = new ArrayBuffer(2 + nameBytes.length + 8);
  const view = new DataView(buf);
  view.setUint16(0, nameBytes.length, false);
  new Uint8Array(buf, 2, nameBytes.length).set(nameBytes);
  view.setBigUint64(2 + nameBytes.length, BigInt(size), false);
  return new Uint8Array(buf);
}

sendBtn.addEventListener('click', async () => {
  if (!chosen.length) return;
  sendBtn.disabled = true;
  bar.style.width = '0%';
  statusEl.textContent = 'Connecting WebSocket...';
  const proto = location.protocol === 'https:' ? 'wss://' : 'ws://';
  const ws = new WebSocket(proto + location.host + '/ws');
  ws.binaryType = 'arraybuffer';

  ws.onerror = () => {
    statusEl.textContent = 'WebSocket error. Make sure PrivateShare is open on Mac.';
    sendBtn.disabled = false;
  };

  ws.onopen = async () => {
    try {
      const totalBytes = chosen.reduce((a, f) => a + f.size, 0) || 1;
      let sentBytes = 0;

      const magicHdr = new ArrayBuffer(8);
      const mv = new DataView(magicHdr);
      mv.setUint32(0, 0x45534832, false);
      mv.setInt32(4, chosen.length, false);
      ws.send(magicHdr);

      const CHUNK = 64 * 1024;
      for (let i = 0; i < chosen.length; i++) {
        const f = chosen[i];
        statusEl.textContent = 'Sending (' + (i + 1) + '/' + chosen.length + '): ' + f.name;
        ws.send(encodeUtfHeader(f.name, f.size));

        let offset = 0;
        while (offset < f.size) {
          while (ws.bufferedAmount > 2 * 1024 * 1024) {
            await new Promise(r => setTimeout(r, 10));
          }
          const slice = await f.slice(offset, offset + CHUNK).arrayBuffer();
          ws.send(slice);
          offset += slice.byteLength;
          sentBytes += slice.byteLength;
          bar.style.width = Math.min(100, Math.round((sentBytes / totalBytes) * 100)) + '%';
        }
      }
      statusEl.textContent = 'Waiting for Mac to save...';
    } catch (err) {
      statusEl.textContent = 'Send failed: ' + err;
      sendBtn.disabled = false;
    }
  };

  ws.onmessage = () => {
    bar.style.width = '100%';
    statusEl.textContent = 'Sent ' + chosen.length + ' file(s) to Mac ~/Downloads/PrivateShare!';
    sendBtn.disabled = false;
    ws.close();
  };
});

async function refreshMacFiles() {
  const box = document.getElementById('macFiles');
  try {
    const res = await fetch('/api/files');
    const list = await res.json();
    if (!list.length) {
      box.textContent = 'No files queued on Mac. Drag files into the Mac window to download them here.';
      return;
    }
    box.innerHTML = list.map(f =>
      '<div class="item"><span>' + f.name + ' (' + (f.size / 1048576).toFixed(2) + ' MB)</span>' +
      '<a class="dl" href="/download?i=' + f.index + '">Download</a></div>'
    ).join('');
  } catch (e) {
    box.textContent = 'Unable to load file list.';
  }
}
refreshMacFiles();
</script>
</body>
</html>
"""
}

private final class WebSocketByteReader {
    private let fd: Int32
    private var buffer = Data()
    private var cursor = 0

    init(fd: Int32) {
        self.fd = fd
    }

    func readExact(_ count: Int) throws -> Data {
        if count == 0 { return Data() }
        while (buffer.count - cursor) < count {
            if cursor > 0 {
                buffer.removeFirst(cursor)
                cursor = 0
            }
            try readNextFrame()
        }
        let end = cursor + count
        let slice = buffer.subdata(in: cursor..<end)
        cursor = end
        return slice
    }

    private func readSocketExact(_ count: Int) throws -> Data {
        var out = Data(count: count)
        var offset = 0
        while offset < count {
            let n = out.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: offset), count - offset)
            }
            if n <= 0 {
                throw NSError(domain: "PrivateShareWS", code: 1, userInfo: [NSLocalizedDescriptionKey: "WebSocket EOF"])
            }
            offset += n
        }
        return out
    }

    private func readNextFrame() throws {
        while true {
            let hdr = try readSocketExact(2)
            let b0 = hdr[0]
            let b1 = hdr[1]
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            var payloadLen = UInt64(b1 & 0x7F)
            if payloadLen == 126 {
                let ext = try readSocketExact(2)
                payloadLen = UInt64(ext.withUnsafeBytes { $0.load(as: UInt16.self).bigEndian })
            } else if payloadLen == 127 {
                let ext = try readSocketExact(8)
                payloadLen = ext.withUnsafeBytes { $0.load(as: UInt64.self).bigEndian }
            }
            let maskKey = masked ? try readSocketExact(4) : Data()

            if opcode == 0x8 {
                throw NSError(domain: "PrivateShareWS", code: 2, userInfo: [NSLocalizedDescriptionKey: "WebSocket Closed"])
            }

            var payload = try readSocketExact(Int(payloadLen))
            let count = payload.count
            if masked && count > 0 {
                payload.withUnsafeMutableBytes { pBuf in
                    maskKey.withUnsafeBytes { mBuf in
                        guard let p = pBuf.bindMemory(to: UInt8.self).baseAddress,
                              let m = mBuf.bindMemory(to: UInt8.self).baseAddress else { return }
                        for i in 0..<count {
                            p[i] ^= m[i & 3]
                        }
                    }
                }
            }

            if opcode == 0x9 {
                // Ping -> Pong
                var pong = Data([0x8A, UInt8(payload.count)])
                pong.append(payload)
                _ = pong.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return 0 }
                    return Darwin.write(fd, base, pong.count)
                }
                continue
            }

            if opcode == 0x2 || opcode == 0x0 {
                buffer.append(payload)
                return
            }
        }
    }
}
