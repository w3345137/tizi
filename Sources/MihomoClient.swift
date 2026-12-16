import Foundation
import Darwin

enum MihomoError: LocalizedError {
    case socketUnavailable
    case connectionFailed(Int32)
    case httpStatus(Int, String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .socketUnavailable: return "独立内核未就绪"
        case .connectionFailed(let code): return "无法连接内核套接字 (errno=\(code))"
        case .httpStatus(let code, let body): return body.isEmpty ? "内核返回 HTTP \(code)" : "HTTP \(code): \(body)"
        case .invalidResponse: return "内核返回数据格式异常"
        }
    }
}

/// Pure Swift POSIX AF_UNIX HTTP/1.1 client for Mihomo external-controller-unix.
/// Zero Ruby / curl process spawning for high-frequency control, latency probing, connections, and traffic streaming.
final class MihomoClient: @unchecked Sendable {
    let socketPath: String

    init(socketPath: String) {
        self.socketPath = socketPath
    }

    static var defaultSocketPath: String {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return support.appendingPathComponent("Tizi/control.sock").path
    }

    static var defaultTunSocketPath: String {
        "/var/run/local.bin.tizi.tun.\(getuid()).sock"
    }

    // MARK: - Low-level Unix Socket HTTP

    private func connectUnix(path: String, timeoutSeconds: Int) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MihomoError.connectionFailed(errno) }

        var nosig: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        path.withCString { cstr in
            withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                let len = min(Int(strlen(cstr)) + 1, raw.count)
                raw.copyBytes(from: UnsafeRawBufferPointer(start: cstr, count: len))
            }
        }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard res == 0 else {
            let err = errno
            Darwin.close(fd)
            throw MihomoError.connectionFailed(err)
        }
        return fd
    }

    private func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw MihomoError.connectionFailed(errno)
                }
                if n == 0 { break }
                offset += n
            }
        }
    }

    private func decodeChunked(_ body: Data) -> Data {
        var result = Data()
        var idx = body.startIndex
        let crlf = Data([0x0D, 0x0A])
        while idx < body.endIndex {
            guard let lineEnd = body.range(of: crlf, in: idx..<body.endIndex) else { break }
            let sizeLine = String(data: body[idx..<lineEnd.lowerBound], encoding: .ascii)?
                .split(separator: ";").first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let chunkSize = Int(sizeLine, radix: 16) else { break }
            idx = lineEnd.upperBound
            if chunkSize == 0 { break }
            let end = min(body.endIndex, idx + chunkSize)
            result.append(body[idx..<end])
            idx = end
            if idx + 2 <= body.endIndex && body[idx] == 0x0D && body[idx + 1] == 0x0A {
                idx += 2
            }
        }
        return result
    }

    func request(
        method: String,
        path: String,
        body: Data? = nil,
        timeoutSeconds: Int = 10,
        overrideSocket: String? = nil
    ) throws -> (Int, Data) {
        let sock = overrideSocket ?? socketPath
        guard FileManager.default.fileExists(atPath: sock) else {
            throw MihomoError.socketUnavailable
        }
        let fd = try connectUnix(path: sock, timeoutSeconds: timeoutSeconds)
        defer { Darwin.close(fd) }

        var req = "\(method) \(path) HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n"
        if let body {
            req += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\n"
        }
        req += "\r\n"
        var reqData = Data(req.utf8)
        if let body { reqData.append(body) }
        try writeAll(fd: fd, data: reqData)

        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw MihomoError.connectionFailed(errno)
            }
            if n == 0 { break }
            raw.append(buf, count: n)
        }

        let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let range = raw.range(of: sep) else {
            throw MihomoError.invalidResponse
        }
        let headerStr = String(data: raw[raw.startIndex..<range.lowerBound], encoding: .utf8) ?? ""
        let headerLines = headerStr.components(separatedBy: "\r\n")
        let statusParts = (headerLines.first ?? "").split(separator: " ")
        guard statusParts.count >= 2, let statusCode = Int(statusParts[1]) else {
            throw MihomoError.invalidResponse
        }
        let isChunked = headerLines.dropFirst().contains {
            $0.lowercased().hasPrefix("transfer-encoding:") && $0.lowercased().contains("chunked")
        }
        let rawBody = Data(raw[range.upperBound..<raw.endIndex])
        let decoded = isChunked ? decodeChunked(rawBody) : rawBody
        return (statusCode, decoded)
    }

    static let helperSocket = "/var/run/local.bin.tizi.helper.sock"

    private func helperRequest(method: String, path: String, payload: JSONObject?, timeout: Int) throws -> JSONObject {
        let fd = try connectUnix(path: Self.helperSocket, timeoutSeconds: timeout)
        defer { Darwin.close(fd) }
        var message: JSONObject = ["command": "tun.api", "method": method, "path": path]
        message["body"] = payload
        try writeAll(fd: fd, data: JSONSerialization.data(withJSONObject: message))
        guard Darwin.shutdown(fd, SHUT_WR) == 0 else { throw MihomoError.connectionFailed(errno) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw MihomoError.connectionFailed(errno) }
            if n == 0 { break }
            data.append(buffer, count: n)
        }
        guard let reply = try JSONSerialization.jsonObject(with: data) as? JSONObject else { throw MihomoError.invalidResponse }
        guard reply["ok"] as? Bool == true, let result = reply["result"] as? JSONObject else {
            throw MihomoError.httpStatus(503, reply["error"] as? String ?? "TUN 助手请求失败")
        }
        return result
    }

    func jsonRequest(
        method: String,
        path: String,
        payload: JSONObject? = nil,
        timeoutSeconds: Int = 10,
        overrideSocket: String? = nil
    ) throws -> JSONObject {
        if (overrideSocket ?? socketPath) == Self.helperSocket {
            return try helperRequest(method: method, path: path, payload: payload, timeout: timeoutSeconds)
        }
        let body = payload.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        let (code, data) = try request(method: method, path: path, body: body, timeoutSeconds: timeoutSeconds, overrideSocket: overrideSocket)
        guard (200...299).contains(code) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw MihomoError.httpStatus(code, text)
        }
        if data.isEmpty { return [:] }
        return (try? JSONSerialization.jsonObject(with: data) as? JSONObject) ?? [:]
    }

    // MARK: - High-level Mihomo API

    func fetchConfigs() throws -> JSONObject {
        try jsonRequest(method: "GET", path: "/configs", timeoutSeconds: 4)
    }

    func fetchVersion() throws -> String {
        let obj = try jsonRequest(method: "GET", path: "/version", timeoutSeconds: 4)
        return obj["version"] as? String ?? ""
    }

    func fetchProxies() throws -> JSONObject {
        let obj = try jsonRequest(method: "GET", path: "/proxies", timeoutSeconds: 5)
        return obj["proxies"] as? JSONObject ?? [:]
    }

    func measureDelay(proxyName: String, timeoutMs: Int = 5000, url: String = "https://www.gstatic.com/generate_204") -> Int? {
        let encoded = proxyName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? proxyName
        let encodedURL = url.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? url
        let path = "/proxies/\(encoded)/delay?timeout=\(timeoutMs)&url=\(encodedURL)"
        guard let obj = try? jsonRequest(method: "GET", path: path, timeoutSeconds: max(6, timeoutMs / 1000 + 2)),
              let delay = obj["delay"] as? Int, delay > 0 else {
            return nil
        }
        return delay
    }

    func fetchConnections() throws -> (uploadTotal: Int64, downloadTotal: Int64, connections: [ConnectionItem]) {
        let obj = try jsonRequest(method: "GET", path: "/connections", timeoutSeconds: 5)
        guard obj["connections"] != nil else { throw MihomoError.invalidResponse }
        let up = (obj["uploadTotal"] as? NSNumber)?.int64Value ?? 0
        let down = (obj["downloadTotal"] as? NSNumber)?.int64Value ?? 0
        let rawList = obj["connections"] as? [JSONObject] ?? []
        let items = rawList.compactMap { ConnectionItem.parse($0) }
        return (up, down, items)
    }

    func closeConnection(id: String) throws {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        _ = try jsonRequest(method: "DELETE", path: "/connections/\(encoded)", timeoutSeconds: 4)
    }

    func closeAllConnections() throws {
        _ = try jsonRequest(method: "DELETE", path: "/connections", timeoutSeconds: 4)
    }

    func updateGeoDatabase() throws {
        _ = try jsonRequest(method: "POST", path: "/configs/geo", payload: [:], timeoutSeconds: 60)
    }

    // MARK: - Streaming /traffic Reader

    /// Streams real-time (up, down) byte rates from Mihomo `/traffic` over Unix socket.
    /// Returns a cancellation closure.
    func startTrafficStream(onSample: @escaping (Int64, Int64) -> Void) -> () -> Void {
        let cancelled = LockedFlag()
        let queue = DispatchQueue(label: "tizi.traffic.stream", qos: .utility)
        queue.async { [weak self] in
            guard let self else { return }
            if self.socketPath == Self.helperSocket {
                var previous: (up: Int64, down: Int64, time: TimeInterval)?
                while !cancelled.value {
                    if let totals = try? self.jsonRequest(method: "GET", path: "/totals", timeoutSeconds: 4),
                       let up = totals["uploadTotal"] as? NSNumber, let down = totals["downloadTotal"] as? NSNumber {
                        let now = ProcessInfo.processInfo.systemUptime
                        if let last = previous, now > last.time {
                            let elapsed = now - last.time
                            onSample(Int64(Double(max(0, up.int64Value - last.up)) / elapsed),
                                     Int64(Double(max(0, down.int64Value - last.down)) / elapsed))
                        }
                        previous = (up.int64Value, down.int64Value, now)
                    } else {
                        previous = nil
                        onSample(0, 0)
                    }
                    Thread.sleep(forTimeInterval: 1)
                }
                return
            }
            while !cancelled.value {
                guard FileManager.default.fileExists(atPath: self.socketPath),
                      let fd = try? self.connectUnix(path: self.socketPath, timeoutSeconds: 5) else {
                    Thread.sleep(forTimeInterval: 2.0)
                    continue
                }
                let req = Data("GET /traffic HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)
                if (try? self.writeAll(fd: fd, data: req)) == nil {
                    Darwin.close(fd)
                    Thread.sleep(forTimeInterval: 2.0)
                    continue
                }
                var pending = Data()
                var headerSkipped = false
                var buf = [UInt8](repeating: 0, count: 4096)
                let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])

                while !cancelled.value {
                    let n = Darwin.read(fd, &buf, buf.count)
                    if n < 0 {
                        if errno == EINTR { continue }
                        if errno == EAGAIN || errno == EWOULDBLOCK { continue }
                        break
                    }
                    if n == 0 { break }
                    pending.append(buf, count: n)

                    if !headerSkipped {
                        if let range = pending.range(of: sep) {
                            pending.removeSubrange(pending.startIndex..<range.upperBound)
                            headerSkipped = true
                        } else {
                            continue
                        }
                    }

                    while let nl = pending.firstIndex(of: 0x0A) {
                        let lineData = pending[pending.startIndex..<nl]
                        pending.removeSubrange(pending.startIndex...nl)
                        if let line = String(data: lineData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                           line.hasPrefix("{"),
                           let d = line.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: d) as? JSONObject {
                            let up = (obj["up"] as? NSNumber)?.int64Value ?? 0
                            let down = (obj["down"] as? NSNumber)?.int64Value ?? 0
                            onSample(up, down)
                        }
                    }
                }
                Darwin.close(fd)
                if !cancelled.value {
                    Thread.sleep(forTimeInterval: 1.5)
                }
            }
        }
        return { cancelled.set(true) }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false
    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }
    func set(_ newValue: Bool) {
        lock.lock()
        _value = newValue
        lock.unlock()
    }
}
