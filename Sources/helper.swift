import Foundation
import Darwin

import CryptoKit

let helperVersion = "7"
let socketPath = "/var/run/local.bin.tizi.helper.sock"
let installDir = "/Library/PrivilegedHelperTools/local.bin.tizi.helper"
let uidPath = installDir + "/allowed-uid"
let logPath = "/var/log/local.bin.tizi.helper.log"
let requestDir = "/Library/Application Support/local.bin.tizi/requests"
let tunDevice = "utun478"
let maxLogBytes: UInt64 = 1_048_576

let logLock = NSLock()
let opQueue = DispatchQueue(label: "local.bin.tizi.helper.op")

func logLine(_ text: String) {
    logLock.lock()
    defer { logLock.unlock() }
    let fm = FileManager.default
    if let attrs = try? fm.attributesOfItem(atPath: logPath),
       let size = attrs[.size] as? NSNumber,
       size.uint64Value > maxLogBytes {
        let rotated = logPath + ".1"
        try? fm.removeItem(atPath: rotated)
        try? fm.moveItem(atPath: logPath, toPath: rotated)
    }
    let stamp = ISO8601DateFormatter().string(from: Date())
    guard let data = "\(stamp) \(text)\n".data(using: .utf8) else { return }
    if let handle = FileHandle(forWritingAtPath: logPath) {
        handle.seekToEndOfFile()
        handle.write(data)
        handle.closeFile()
    } else {
        fm.createFile(atPath: logPath, contents: data)
        logPath.withCString { _ = chmod($0, 0o600) }
    }
}

func rootOwned(_ path: String) -> Bool {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
          let owner = attrs[.ownerAccountID] as? NSNumber,
          let perms = attrs[.posixPermissions] as? NSNumber else { return false }
    return owner.uint32Value == 0 && (perms.uint16Value & 0o022) == 0
}

func allowedUID() -> uid_t {
    guard let raw = try? String(contentsOfFile: uidPath, encoding: .utf8),
          let value = uid_t(raw.trimmingCharacters(in: .whitespacesAndNewlines)) else { return 0 }
    return value
}

func run(_ path: String, _ args: [String]) -> (Int32, String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = args
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do { try process.run() } catch { return (-1, error.localizedDescription) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

func respond(_ fd: Int32, _ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
    data.withUnsafeBytes { bytes in
        guard let base = bytes.baseAddress else { return }
        var offset = 0
        while offset < bytes.count {
            let written = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
            if written < 0 && errno == EINTR { continue }
            if written <= 0 { break }
            offset += written
        }
    }
}

func readAll(_ fd: Int32, limit: Int) -> Data? {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 65536)
    while true {
        let count = Darwin.read(fd, &buffer, buffer.count)
        if count < 0 {
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { break }
            return nil
        }
        if count == 0 { break }
        data.append(buffer, count: count)
        if data.count > limit { return nil }
    }
    return data
}

func failure(_ fd: Int32, _ text: String) {
    logLine("failure: \(text)")
    respond(fd, ["ok": false, "error": text])
}

func writeBypassList(_ bypass: [String], peer: uid_t) {
    let dir = "/Library/Application Support/local.bin.tizi/\(peer)"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let path = dir + "/bypass.json"
    let cleaned = bypass.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    if let data = try? JSONSerialization.data(withJSONObject: cleaned, options: [.withoutEscapingSlashes]) {
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        path.withCString { _ = chmod($0, 0o600) }
    }
}

func controllerSocket(_ peer: uid_t) -> String {
    let path = "/Library/Application Support/local.bin.tizi/\(peer)/tun/control.sock"
    let legacy = "/var/run/local.bin.tizi.tun.\(peer).sock"
    return !FileManager.default.fileExists(atPath: path) && FileManager.default.fileExists(atPath: legacy) ? legacy : path
}

// Construct the upstream URL from a small set of operations. Never forward an arbitrary URL or body.
func handleTunAPI(_ fd: Int32, peer: uid_t, request: [String: Any]) {
    guard let method = request["method"] as? String, let path = request["path"] as? String else {
        failure(fd, "缺少操作参数")
        return
    }
    let body = request["body"] as? [String: Any]
    let group = String(path.dropFirst("/proxies/".count)).removingPercentEncoding ?? ""
    let groupPath = path.hasPrefix("/proxies/") && !group.isEmpty && group != "." && group != ".." &&
        !group.contains("/") && !group.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    var target = path
    var payload: [String: String]?
    if method == "GET" && (["/configs", "/rules", "/proxies", "/version", "/connections"].contains(path) || groupPath) {
        // Read-only inspection.
    } else if method == "GET" && path == "/totals" {
        target = "/connections"
    } else if method == "PATCH", path == "/configs", let mode = body?["mode"] as? String,
              ["rule", "direct", "global"].contains(mode) {
        payload = ["mode": mode]
    } else if method == "PUT", groupPath, let name = body?["name"] as? String {
        payload = ["name": name]
    } else if method == "DELETE", path == "/connections" ||
                (path.hasPrefix("/connections/") && UUID(uuidString: String(path.dropFirst("/connections/".count))) != nil) {
        // The UI supports closing one or all connections.
    } else {
        failure(fd, "不支持的 TUN 操作")
        return
    }
    if groupPath {
        target = "/proxies/" + (group.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
    }
    var args = ["-qgfsS", "--max-time", "10", "--noproxy", "*", "--unix-socket", controllerSocket(peer), "-X", method]
    if let payload, let data = try? JSONSerialization.data(withJSONObject: payload),
       let string = String(data: data, encoding: .utf8) {
        args += ["-H", "Content-Type: application/json", "--data-binary", string]
    }
    let (status, output) = run("/usr/bin/curl", args + ["http://localhost" + target])
    guard status == 0 else { failure(fd, "TUN 内核拒绝请求或不可用"); return }
    if let payload {
        let url = URL(fileURLWithPath: "/Library/Application Support/local.bin.tizi/\(peer)/tun/current/config.json")
        do {
            let data = try Data(contentsOf: url)
            guard var config = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                failure(fd, "无法读取 TUN 启动配置")
                return
            }
            if let mode = payload["mode"] { config["mode"] = mode }
            if let name = payload["name"], var groups = config["proxy-groups"] as? [[String: Any]],
               let index = groups.firstIndex(where: { $0["name"] as? String == group }),
               let names = groups[index]["proxies"] as? [String], names.contains(name) {
                groups[index]["proxies"] = [name] + names.filter { $0 != name }
                config["proxy-groups"] = groups
            }
            try JSONSerialization.data(withJSONObject: config, options: [.withoutEscapingSlashes]).write(to: url, options: .atomic)
        } catch { failure(fd, "TUN 已响应，但保存启动配置失败"); return }
    }
    var result: [String: Any] = [:]
    if !output.isEmpty {
        guard let json = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any] else {
            failure(fd, "TUN 响应无效")
            return
        }
        result = path == "/totals" ? json.filter { ["uploadTotal", "downloadTotal"].contains($0.key) } : json
    }
    respond(fd, ["ok": true, "result": result])
}

// The revision travels in the same atomically replaced JSON file as the configuration.
// Reads and compare-and-swap operations share opQueue, including after a client timeout.
func tunRecord(_ peer: uid_t) -> [String: Any]? {
    let file = "/Library/Application Support/local.bin.tizi/\(peer)/tun/current/config.json"
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: file)) else { return nil }
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
}

func revision(_ peer: uid_t) -> String {
    tunRecord(peer)?["x-tizi-generation"] as? String ?? "legacy"
}

func tunSnapshot(_ peer: uid_t) -> [String: Any] {
    let base = "/Library/Application Support/local.bin.tizi/\(peer)"
    let config = tunRecord(peer)
    var geo: [String: String] = [:]
    for name in ["geoip.dat", "geosite.dat", "Country.mmdb"] {
        let file = URL(fileURLWithPath: base + "/tun/current/" + name)
        if let bytes = try? Data(contentsOf: file, options: .mappedIfSafe) {
            geo[name] = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
    }
    let dns = config?["dns"] as? [String: Any]
    let listeners = config?["listeners"] as? [[String: Any]] ?? []
    let hasIPv6 = listeners.contains { ($0["name"] as? String) == "tizi-ipv6" }
    return ["ok": true, "generation": revision(peer), "geo": geo,
            "aaaa": dns?["ipv6"] as? Bool == true && dns?["enable"] as? Bool == true,
            "ipv6_entry": hasIPv6,
            "owned": FileManager.default.fileExists(atPath: base + "/proxy.plist")]
}

func validTunInputs(_ config: [String: Any]) -> Bool {
    guard let tun = config["tun"] as? [String: Any],
          Set(tun.keys).isSubset(of: ["enable","device","stack","auto-route","auto-detect-interface",
             "strict-route","route-exclude-address","dns-hijack","inet6-address","mtu"]),
          tun["auto-route"] as? Bool == true, tun["auto-detect-interface"] as? Bool == true,
          (tun["inet6-address"] as? [String]) == [],
          config["ipv6"] is Bool,
          let proxies = config["proxies"] as? [[String: Any]] else { return false }
    if let dns = config["dns"] as? [String: Any], dns["listen"] != nil { return false }
    for name in ["proxy-providers","rule-providers"] where config[name] != nil {
        guard let providers = config[name] as? [String: Any], providers.isEmpty else { return false }
    }
    // Do not let imported nodes cause file reads or run external plugins as root.
    func safe(_ value: Any) -> Bool {
        if let dict = value as? [String: Any] {
            let denied = ["private-key-path","certificate","private-key-file","ca","ca-path","path-file",
                          "plugin","plugin-opts","file","script","client-cert","client-key","ca-cert"]
            return dict.allSatisfy { key, v in
                if denied.contains(key.lowercased()) { return false }
                if key == "private-key", let str = v as? String, Data(base64Encoded: str)?.count != 32 { return false }
                return safe(v)
            }
        }
        if let list = value as? [Any] { return list.allSatisfy(safe) }
        return true
    }
    return safe(proxies)
}

func handle(_ fd: Int32, peer: uid_t) {
    defer { Darwin.close(fd) }
    guard peer == 0 || peer == allowedUID() else {
        failure(fd, "未授权的调用者")
        return
    }
    guard let data = readAll(fd, limit: 2_097_152),
          let object = try? JSONSerialization.jsonObject(with: data),
          let request = object as? [String: Any],
          let command = request["command"] as? String else {
        failure(fd, "请求格式错误")
        return
    }

    // Never spam the helper log on frequent liveness pings.
    if command == "ping" {
        respond(fd, ["ok": true, "version": helperVersion])
        return
    }

    if command == "tun.api" {
        if request["method"] as? String == "GET" { handleTunAPI(fd, peer: peer, request: request) }
        else { opQueue.sync { handleTunAPI(fd, peer: peer, request: request) } }
        return
    }
    if command == "tun.state" {
        opQueue.sync { respond(fd, tunSnapshot(peer)) }
        return
    }
    logLine("uid=\(peer) command=\(command)")

    // Serialize all mutating operations to prevent concurrent network/TUN state races.
    opQueue.sync {
        switch command {
        case "proxy.take", "proxy.release":
            let action = command.hasSuffix("take") ? "take" : "release"
            if action == "take", let bypass = request["bypass"] as? [String] {
                writeBypassList(bypass, peer: peer)
            }
            var args = [action, String(peer)]
            if let port = request["port"] as? Int, port >= 1024 && port <= 65535 {
                args.append(String(port))
            }
            let (status, output) = run(installDir + "/network", args)
            if status == 0 {
                respond(fd, ["ok": true, "output": output])
            } else {
                failure(fd, output.isEmpty ? "系统代理操作失败" : output)
            }

        case "tun.geo":
            let files = ["geoip.dat","geosite.dat","Country.mmdb"]
            guard let hashes = request["geo"] as? [String: String],
                  request["expected"] as? String == revision(peer), hashes.count == files.count,
                  files.allSatisfy({ hashes[$0]?.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil }) else {
                failure(fd, "Geo 版本或摘要无效")
                return
            }
            let args = ["geo",String(peer)] + files.compactMap { hashes[$0] }
            let (status, _) = run(installDir + "/tun.sh", args)
            if status == 0 { respond(fd, ["ok": true]) }
            else { failure(fd, "TUN Geo 更新未通过双端校验，请核对网络健康") }

        case "tun.start", "tun.reload":
            guard var config = request["config"] as? [String: Any] else {
                failure(fd, "缺少 TUN 配置")
                return
            }
            let allowed: Set<String> = [
                "proxies", "proxy-groups", "proxy-providers", "rule-providers",
                "rules", "dns", "sniffer", "ipv6", "tun", "log-level",
                "unified-delay", "tcp-concurrent", "mode", "external-controller-unix",
            ]
            guard Set(config.keys).isSubset(of: allowed) else {
                failure(fd, "TUN 配置包含不允许的字段")
                return
            }
            guard validTunInputs(config) else {
                failure(fd, "TUN 不支持外部提供器、文件型节点或自定义监听配置")
                return
            }
            guard let token = request["generation"] as? String, UUID(uuidString: token) != nil else {
                failure(fd, "缺少配置版本")
                return
            }
            if command == "tun.reload" {
                if revision(peer) == token { respond(fd, ["ok":true]); return }
                guard request["expected"] as? String == revision(peer) else {
                    failure(fd, "TUN 配置版本已改变")
                    return
                }
            }
            config["x-tizi-generation"] = token
            let privateSocket = "/Library/Application Support/local.bin.tizi/\(peer)/tun/control.sock"
            config["external-controller-unix"] = command == "tun.start" ? privateSocket : controllerSocket(peer)
            guard let tun = config["tun"] as? [String: Any],
                  (tun["enable"] as? Bool) == true,
                  (tun["device"] as? String) == tunDevice else {
                failure(fd, "TUN 配置未启用或设备名不符")
                return
            }
            if config["ipv6"] as? Bool == true {
                let localRanges = ["::1/128", "fc00::/7", "fe80::/10", "ff00::/8"]
                let exclusions = (tun["route-exclude-address"] as? [String] ?? []).filter { $0.contains(":") }
                // The privileged listener shape is fixed here, never supplied by a client.
                config["listeners"] = [[
                    "name": "tizi-ipv6", "type": "tun", "device": "utun479",
                    "stack": "gvisor", "auto-route": true, "auto-detect-interface": false,
                    "inet6-address": ["fdfe:dcba:9876::1/126"],
                    "route-address": ["::/1", "8000::/1"],
                    "route-exclude-address": Array(Set(localRanges + exclusions)).sorted(),
                    "dns-hijack": ["any:53"]
                ] as [String: Any]]
            } else {
                config.removeValue(forKey: "listeners")
            }
            guard let payload = try? JSONSerialization.data(withJSONObject: config, options: [.withoutEscapingSlashes]), payload.count <= 1_572_864 else {
                failure(fd, "TUN 配置过大")
                return
            }
            do {
                try FileManager.default.createDirectory(atPath: requestDir, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            } catch {
                failure(fd, "无法创建请求目录")
                return
            }
            let configPath = requestDir + "/" + UUID().uuidString + ".json"
            do {
                try payload.write(to: URL(fileURLWithPath: configPath), options: .atomic)
                configPath.withCString { _ = chmod($0, 0o600) }
            } catch {
                failure(fd, "无法写入 TUN 配置")
                return
            }
            defer { try? FileManager.default.removeItem(atPath: configPath) }
            let (valid, validation) = run(installDir + "/mihomo-user", ["-t", "-d", installDir, "-f", configPath])
            guard valid == 0 else {
                failure(fd, validation.isEmpty ? "TUN 配置校验失败" : validation)
                return
            }
            let (status, output) = run(installDir + "/tun.sh", [command == "tun.start" ? "start" : "reload", String(peer), configPath])
            if status == 0 {
                respond(fd, ["ok": true, "output": output])
            } else {
                failure(fd, output.isEmpty ? "TUN 启动失败" : output)
            }

        case "tun.stop", "tun.rollback":
            if command == "tun.rollback" {
                guard let token = request["expected"] as? String, UUID(uuidString: token) != nil, token == revision(peer) else {
                    failure(fd, "过期的回滚请求")
                    return
                }
            }
            let (status, output) = run(installDir + "/tun.sh", [command == "tun.stop" ? "stop" : "rollback", String(peer)])
            if status == 0 {
                respond(fd, ["ok": true, "output": output])
            } else {
                failure(fd, output.isEmpty ? "TUN 停止失败" : output)
            }

        default:
            failure(fd, "未知命令")
        }
    }
}

umask(0o077)
signal(SIGPIPE, SIG_IGN)

for name in ["tizi-helper", "network", "tun.sh", "mihomo-user", "geoip.dat", "geosite.dat", "Country.mmdb"] {
    guard rootOwned(installDir + "/" + name) else {
        logLine("拒绝启动：\(name) 不属于 root 或可被组/其他用户写入")
        exit(1)
    }
}

let legacyController = "/var/run/local.bin.tizi.tun.\(allowedUID()).sock"
var legacyInfo = stat()
if lstat(legacyController, &legacyInfo) == 0 && (legacyInfo.st_mode & S_IFMT) == S_IFSOCK {
    guard chown(legacyController, 0, 0) == 0 && chmod(legacyController, 0o600) == 0 else { exit(1) }
}

socketPath.withCString { _ = unlink($0) }
let server = socket(AF_UNIX, SOCK_STREAM, 0)
guard server >= 0 else {
    logLine("无法创建 socket：\(errno)")
    exit(1)
}

var address = sockaddr_un()
address.sun_family = sa_family_t(AF_UNIX)
address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
socketPath.withCString { path in
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
        let length = min(Int(strlen(path)) + 1, raw.count)
        raw.copyBytes(from: UnsafeRawBufferPointer(start: path, count: length))
    }
}

let bound = withUnsafePointer(to: &address) { pointer in
    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
guard bound == 0 else {
    logLine("bind 失败：\(errno)")
    exit(1)
}

let ownerUID = allowedUID()
socketPath.withCString {
    if ownerUID > 0 {
        _ = chown($0, ownerUID, 0)
        _ = chmod($0, 0o600)
    } else {
        _ = chown($0, 0, 0)
        _ = chmod($0, 0o600)
    }
}
guard listen(server, 16) == 0 else {
    logLine("listen 失败：\(errno)")
    exit(1)
}
logLine("listening v\(helperVersion) uid=\(ownerUID)")

while true {
    let client = accept(server, nil, nil)
    if client < 0 {
        if errno == EINTR { continue }
        logLine("accept 失败：\(errno)")
        continue
    }
    var uid: uid_t = 0
    var gid: gid_t = 0
    guard getpeereid(client, &uid, &gid) == 0 else {
        Darwin.close(client)
        continue
    }
    var timeout = timeval(tv_sec: 30, tv_usec: 0)
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    DispatchQueue.global().async {
        handle(client, peer: uid)
    }
}
