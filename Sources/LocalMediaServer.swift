import Foundation
import Darwin

/// Embedded lightweight HTTP/1.1 server on 127.0.0.1 serving:
/// - `/app/*` from the bundled `web` folder
/// - `/media/<base64url(path)>.ext` from local iOS files with full HTTP 206 Range streaming
final class LocalMediaServer {
    private let webRoot: URL
    private var serverFd: Int32 = -1
    private(set) var port: UInt16 = 0
    private var running = false
    private let acceptQueue = DispatchQueue(label: "app.amverge.http.accept", qos: .userInitiated)
    private let clientQueue = DispatchQueue(label: "app.amverge.http.clients", qos: .userInitiated, attributes: .concurrent)

    init(webRoot: URL) {
        self.webRoot = webRoot
    }

    func start() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "LocalMediaServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create socket"])
        }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "LocalMediaServer", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to bind 127.0.0.1"])
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = getsockname(fd, $0, &addrLen)
            }
        }
        self.port = UInt16(bigEndian: boundAddr.sin_port)

        guard Darwin.listen(fd, 64) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "LocalMediaServer", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to listen"])
        }

        self.serverFd = fd
        self.running = true

        acceptQueue.async { [weak self] in
            self?.acceptLoop()
        }
        return self.port
    }

    func stop() {
        running = false
        if serverFd >= 0 {
            Darwin.close(serverFd)
            serverFd = -1
        }
    }

    private func acceptLoop() {
        while running && serverFd >= 0 {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFd = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(serverFd, $0, &clientLen)
                }
            }
            if clientFd < 0 {
                if !running { break }
                continue
            }
            var yes: Int32 = 1
            setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            clientQueue.async { [weak self] in
                self?.handleClient(clientFd)
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        defer { Darwin.close(fd) }

        var reqData = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while reqData.count < 65536 {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            reqData.append(buf, count: n)
            if reqData.range(of: Data("\r\n\r\n".utf8)) != nil { break }
        }
        guard let reqStr = String(data: reqData, encoding: .utf8) else { return }
        let lines = reqStr.components(separatedBy: "\r\n")
        guard let firstLine = lines.first else { return }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return }

        let method = String(parts[0]).uppercased()
        var rawPath = String(parts[1])
        if let qIdx = rawPath.firstIndex(of: "?") {
            rawPath = String(rawPath[..<qIdx])
        }

        var rangeHeader: String?
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("range:") {
                rangeHeader = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                break
            }
        }

        if method == "OPTIONS" {
            sendEmpty(fd, status: "204 No Content")
            return
        }

        if rawPath == "/" || rawPath == "/app" || rawPath == "/app/" {
            serveFile(fd, url: webRoot.appendingPathComponent("index.html"), rangeHeader: rangeHeader, headOnly: method == "HEAD")
            return
        }

        if rawPath.hasPrefix("/app/") {
            let rel = String(rawPath.dropFirst(5)).removingPercentEncoding ?? String(rawPath.dropFirst(5))
            let target = webRoot.appendingPathComponent(rel)
            if FileManager.default.fileExists(atPath: target.path) {
                serveFile(fd, url: target, rangeHeader: rangeHeader, headOnly: method == "HEAD")
            } else {
                serveFile(fd, url: webRoot.appendingPathComponent("index.html"), rangeHeader: rangeHeader, headOnly: method == "HEAD")
            }
            return
        }

        if rawPath.hasPrefix("/media/") {
            var token = String(rawPath.dropFirst(7))
            if let dot = token.lastIndex(of: ".") {
                token = String(token[..<dot])
            }
            if let decodedPath = decodeBase64Url(token) {
                let target = URL(fileURLWithPath: decodedPath)
                if FileManager.default.fileExists(atPath: target.path) {
                    serveFile(fd, url: target, rangeHeader: rangeHeader, headOnly: method == "HEAD")
                    return
                }
            }
            sendEmpty(fd, status: "404 Not Found")
            return
        }

        // Fallback to webRoot
        let cleanRel = rawPath.hasPrefix("/") ? String(rawPath.dropFirst()) : rawPath
        let direct = webRoot.appendingPathComponent(cleanRel)
        if FileManager.default.fileExists(atPath: direct.path) {
            serveFile(fd, url: direct, rangeHeader: rangeHeader, headOnly: method == "HEAD")
        } else {
            sendEmpty(fd, status: "404 Not Found")
        }
    }

    private func serveFile(_ fd: Int32, url: URL, rangeHeader: String?, headOnly: Bool) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = (attrs[.size] as? NSNumber)?.int64Value else {
            sendEmpty(fd, status: "404 Not Found")
            return
        }

        let mime = mimeType(for: url.pathExtension.lowercased())
        var start: Int64 = 0
        var end: Int64 = max(0, fileSize - 1)
        var isRange = false

        if let rh = rangeHeader, rh.lowercased().hasPrefix("bytes=") {
            let spec = String(rh.dropFirst(6)).split(separator: ",").first.map(String.init) ?? ""
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            if bounds.count == 2 {
                if !bounds[0].isEmpty, let s = Int64(bounds[0]) {
                    start = s
                    if !bounds[1].isEmpty, let e = Int64(bounds[1]) {
                        end = min(e, max(0, fileSize - 1))
                    }
                    isRange = true
                } else if !bounds[1].isEmpty, let suffix = Int64(bounds[1]) {
                    start = max(0, fileSize - suffix)
                    end = max(0, fileSize - 1)
                    isRange = true
                }
            }
        }

        if start >= fileSize && fileSize > 0 {
            sendEmpty(fd, status: "416 Range Not Satisfiable")
            return
        }

        let contentLength = fileSize == 0 ? 0 : (end - start + 1)
        var header = isRange ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        header += "Content-Type: \(mime)\r\n"
        header += "Accept-Ranges: bytes\r\n"
        header += "Content-Length: \(contentLength)\r\n"
        if isRange {
            header += "Content-Range: bytes \(start)-\(end)/\(fileSize)\r\n"
        }
        header += "Access-Control-Allow-Origin: *\r\n"
        header += "Cache-Control: no-cache\r\n"
        header += "Connection: close\r\n\r\n"

        sendAll(fd, data: Data(header.utf8))
        if headOnly || contentLength <= 0 { return }

        guard let fh = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? fh.close() }
        try? fh.seek(toOffset: UInt64(start))

        var remaining = contentLength
        let chunkSize = 65536
        while remaining > 0 {
            let toRead = Int(min(Int64(chunkSize), remaining))
            guard let chunk = try? fh.read(upToCount: toRead), !chunk.isEmpty else { break }
            if !sendAll(fd, data: chunk) { break }
            remaining -= Int64(chunk.count)
        }
    }

    private func sendEmpty(_ fd: Int32, status: String) {
        let resp = "HTTP/1.1 \(status)\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        sendAll(fd, data: Data(resp.utf8))
    }

    @discardableResult
    private func sendAll(_ fd: Int32, data: Data) -> Bool {
        return data.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return true }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    private func decodeBase64Url(_ s: String) -> String? {
        var b64 = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem > 0 { b64 += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func mimeType(for ext: String) -> String {
        switch ext {
        case "html": return "text/html; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "ttf": return "font/ttf"
        case "json": return "application/json; charset=utf-8"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "mkv": return "video/x-matroska"
        case "webm": return "video/webm"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        default: return "application/octet-stream"
        }
    }
}
