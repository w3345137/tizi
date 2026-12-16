import Foundation

typealias JSONObject = [String: Any]

struct Preferences: Codable, Equatable {
    var source: String = "verge"
    var node: String = ""
    var tun: Bool = false
    var mode: String? = "rule"
    var rulePolicy: String = "whitelist"
    var rules: String = ""
    var file: String = ""
    var marker: String? = nil
    var openaiNode: String = ""
    var googleNode: String = ""
    var bypass: [String] = []

    enum CodingKeys: String, CodingKey {
        case source, node, tun, mode, rules, file, marker
        case openaiNode = "openai_node"
        case googleNode = "google_node"
        case rulePolicy = "rule_policy"
        case bypass
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = (try? c.decode(String.self, forKey: .source)) ?? "verge"
        node = (try? c.decode(String.self, forKey: .node)) ?? ""
        tun = (try? c.decode(Bool.self, forKey: .tun)) ?? false
        mode = try? c.decode(String.self, forKey: .mode)
        rules = (try? c.decode(String.self, forKey: .rules)) ?? ""
        rulePolicy = (try? c.decode(String.self, forKey: .rulePolicy)) ?? "whitelist"
        file = (try? c.decode(String.self, forKey: .file)) ?? ""
        marker = try? c.decode(String.self, forKey: .marker)
        openaiNode = (try? c.decode(String.self, forKey: .openaiNode)) ?? ""
        googleNode = (try? c.decode(String.self, forKey: .googleNode)) ?? ""
        bypass = (try? c.decode([String].self, forKey: .bypass)) ?? []
    }

    func toDictionary() -> JSONObject {
        var dict: JSONObject = [
            "source": source,
            "node": node,
            "tun": tun,
            "mode": mode ?? "rule",
            "rule_policy": rulePolicy,
            "rules": rules,
            "file": file,
            "openai_node": openaiNode,
            "google_node": googleNode,
        ]
        if let marker { dict["marker"] = marker }
        if !bypass.isEmpty { dict["bypass"] = bypass }
        return dict
    }
}

struct NodeEntry: Identifiable, Hashable {
    var id: String { runtimeName }
    let name: String
    let runtimeName: String
    let source: String
    let sourceID: String
    let sourceName: String
    let type: String
    let server: String
    let port: Int
    let apexVirtual: Bool

    var shortProtocol: String {
        switch type.lowercased() {
        case "shadowsocks", "ss": return "SS"
        case "shadowsocksr", "ssr": return "SSR"
        case "vmess": return "VMess"
        case "vless": return "VLESS"
        case "trojan": return "Trojan"
        case "hysteria": return "Hy"
        case "hysteria2": return "Hy2"
        case "tuic": return "TUIC"
        case "wireguard": return "WG"
        case "socks5": return "SOCKS5"
        case "http": return "HTTP"
        case "anytls": return "AnyTLS"
        case "极速版": return "极速版"
        default: return type.isEmpty ? "PROXY" : type.uppercased()
        }
    }

    var regionBadge: String {
        let s = name.uppercased()
        if s.contains("美国") || s.contains("US") || s.contains("洛杉矶") || s.contains("圣何塞") || s.contains("西雅图") || s.contains("硅谷") || s.contains("COMCAST") { return "🇺🇸" }
        if s.contains("香港") || s.contains("HK") { return "🇭🇰" }
        if s.contains("日本") || s.contains("JP") || s.contains("东京") || s.contains("大阪") { return "🇯🇵" }
        if s.contains("新加坡") || s.contains("SG") || s.contains("狮城") { return "🇸🇬" }
        if s.contains("台湾") || s.contains("TW") || s.contains("台北") { return "🇹🇼" }
        if s.contains("韩国") || s.contains("KR") || s.contains("首尔") { return "🇰🇷" }
        if s.contains("英国") || s.contains("UK") || s.contains("伦敦") { return "🇬🇧" }
        if s.contains("德国") || s.contains("DE") || s.contains("法兰克福") { return "🇩🇪" }
        if s.contains("泰国") || s.contains("TH") { return "🇹🇭" }
        if s.contains("马来西亚") || s.contains("MY") { return "🇲🇾" }
        if s.contains("越南") || s.contains("VN") { return "🇻🇳" }
        if s.contains("菲律宾") || s.contains("PH") { return "🇵🇭" }
        if s.contains("土耳其") || s.contains("TR") { return "🇹🇷" }
        if s.contains("阿根廷") || s.contains("AR") { return "🇦🇷" }
        if s.contains("加拿大") || s.contains("CA") { return "🇨🇦" }
        if s.contains("澳大利亚") || s.contains("澳洲") || s.contains("AU") { return "🇦🇺" }
        if s.contains("荷兰") || s.contains("NL") { return "🇳🇱" }
        if s.contains("法国") || s.contains("FR") { return "🇫🇷" }
        if s.contains("印度") || s.contains("IN") { return "🇮🇳" }
        return "🌐"
    }

    static func parse(_ dict: JSONObject) -> NodeEntry? {
        guard let name = dict["name"] as? String,
              let runtimeName = dict["runtime_name"] as? String else { return nil }
        return NodeEntry(
            name: name,
            runtimeName: runtimeName,
            source: dict["source"] as? String ?? "verge",
            sourceID: dict["source_id"] as? String ?? "verge",
            sourceName: dict["source_name"] as? String ?? "本地基线",
            type: dict["type"] as? String ?? "",
            server: dict["server"] as? String ?? "",
            port: dict["port"] as? Int ?? 0,
            apexVirtual: dict["apex_virtual"] as? Bool ?? false
        )
    }
}

struct QuotaInfo: Equatable {
    let name: String
    let planName: String
    let upload: Int64
    let download: Int64
    let used: Int64
    let total: Int64
    let remaining: Int64
    let expire: Int64?
    let updatedAt: String
    let source: String

    var usedFraction: Double {
        guard total > 0 else { return 0 }
        return min(1.0, max(0.0, Double(used) / Double(total)))
    }

    var remainingFraction: Double {
        guard total > 0 else { return 0 }
        return min(1.0, max(0.0, Double(remaining) / Double(total)))
    }

    var expireText: String? {
        guard let expire, expire > 0 else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(expire))
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: date)
    }

    static func parse(_ dict: JSONObject?) -> QuotaInfo? {
        guard let dict else { return nil }
        let total = (dict["total"] as? NSNumber)?.int64Value ?? 0
        let remaining = (dict["remaining"] as? NSNumber)?.int64Value ?? 0
        if total <= 0 && remaining <= 0 { return nil }
        let upload = (dict["upload"] as? NSNumber)?.int64Value ?? 0
        let download = (dict["download"] as? NSNumber)?.int64Value ?? 0
        let used = (dict["used"] as? NSNumber)?.int64Value ?? (upload + download)
        return QuotaInfo(
            name: dict["name"] as? String ?? "",
            planName: dict["plan_name"] as? String ?? "",
            upload: upload,
            download: download,
            used: used,
            total: total,
            remaining: remaining,
            expire: (dict["expire"] as? NSNumber)?.int64Value,
            updatedAt: dict["updated_at"] as? String ?? "",
            source: dict["source"] as? String ?? ""
        )
    }
}

struct SubscriptionUserInfo: Equatable {
    let upload: Int64
    let download: Int64
    let total: Int64
    let expire: Int64?

    var used: Int64 { upload + download }
    var remaining: Int64 { max(0, total - used) }
    var usedFraction: Double {
        guard total > 0 else { return 0 }
        return min(1.0, max(0.0, Double(used) / Double(total)))
    }

    var expireText: String? {
        guard let expire, expire > 0 else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(expire))
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: date)
    }

    static func parse(_ dict: JSONObject?) -> SubscriptionUserInfo? {
        guard let dict else { return nil }
        let up = (dict["upload"] as? NSNumber)?.int64Value ?? 0
        let down = (dict["download"] as? NSNumber)?.int64Value ?? 0
        let total = (dict["total"] as? NSNumber)?.int64Value ?? 0
        let exp = (dict["expire"] as? NSNumber)?.int64Value
        if total == 0 && up == 0 && down == 0 && exp == nil { return nil }
        return SubscriptionUserInfo(upload: up, download: down, total: total, expire: exp)
    }
}

struct SubscriptionItem: Identifiable, Equatable {
    let id: String
    let name: String
    let url: String
    let useProxy: Bool
    let updatedAt: String
    let nodeCount: Int
    let userInfo: SubscriptionUserInfo?
    let lastError: String?

    var isRemote: Bool { !url.isEmpty }

    static func parse(_ dict: JSONObject) -> SubscriptionItem? {
        guard let id = dict["id"] as? String else { return nil }
        return SubscriptionItem(
            id: id,
            name: dict["name"] as? String ?? id,
            url: dict["url"] as? String ?? "",
            useProxy: dict["use_proxy"] as? Bool ?? true,
            updatedAt: dict["updated_at"] as? String ?? "",
            nodeCount: dict["node_count"] as? Int ?? 0,
            userInfo: SubscriptionUserInfo.parse(dict["userinfo"] as? JSONObject),
            lastError: dict["last_error"] as? String
        )
    }
}

struct RankRow: Identifiable, Equatable {
    var id: String { "\(source):\(name)" }
    let source: String
    let sourceLabel: String
    let name: String
    let codexMs: Int?
    let agyMs: Int?
    let testedAt: String?
    let score: Int?
    let codexHttp: Int?
    let agyHttp: Int?
    let error: String?

    var isQualified: Bool { codexMs != nil && agyMs != nil }

    var combinedMs: Int? {
        guard let c = codexMs, let a = agyMs else { return nil }
        return (c + a) / 2
    }

    var hasAnyPass: Bool { codexMs != nil || agyMs != nil }

    var bestSingleMs: Int? {
        if let c = codexMs, let a = agyMs { return min(c, a) }
        return codexMs ?? agyMs
    }

    static func parse(_ dict: JSONObject, source: String, sourceLabel: String) -> RankRow? {
        guard let name = dict["name"] as? String else { return nil }
        return RankRow(
            source: source,
            sourceLabel: sourceLabel,
            name: name,
            codexMs: dict["codex_ms"] as? Int,
            agyMs: dict["agy_ms"] as? Int,
            testedAt: dict["tested_at"] as? String,
            score: dict["score"] as? Int,
            codexHttp: dict["codex_http"] as? Int,
            agyHttp: dict["agy_http"] as? Int,
            error: dict["error"] as? String
        )
    }
}

struct RankProgress: Equatable {
    let total: Int
    let completed: Int
    let current: String?

    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1.0, max(0.0, Double(completed) / Double(total)))
    }
}

struct ConnectionItem: Identifiable, Equatable {
    let id: String
    let host: String
    let inbound: String
    let sniffHost: String
    let dnsMode: String
    let remote: String
    let destinationIP: String
    var isWeChat: Bool {
        let app = process.lowercased()
        return app == "weixin" || app == "wechat" || app.hasPrefix("wechatappex") || app.hasPrefix("wechat helper")
    }
    var returnState: String {
        if chains.contains("REJECT") || chains.contains("REJECT-DROP") { return "已拦截" }
        if download > 0 { return "已收包" }
        return upload > 0 ? "待回包" : "暂无收发"
    }
    var pathSummary: String {
        let original = destinationIP.isEmpty ? "域名" : (destinationIP.contains(":") ? "IPv6" : "IPv4")
        return "\(network.uppercased()) · \(original) → \(remote.isEmpty ? "远端未知" : remote) · \(returnState)"
    }
    var detail: String {
        ["入口 " + inbound, "原目标 " + destinationIP, "远端 " + remote, "DNS " + dnsMode,
         "嗅探 " + sniffHost, chains.joined(separator: " ← "), start].joined(separator: "\n")
    }
    let destinationPort: String
    let network: String
    let process: String
    let rule: String
    let rulePayload: String
    let chains: [String]
    let upload: Int64
    let download: Int64
    let start: String

    var displayHost: String {
        if !host.isEmpty { return "\(host):\(destinationPort)" }
        return destinationIP.contains(":") ? "[\(destinationIP)]:\(destinationPort)" : "\(destinationIP):\(destinationPort)"
    }

    var primaryChain: String {
        chains.first ?? "未知"
    }

    var isDirect: Bool {
        chains.contains("DIRECT") || primaryChain == "DIRECT"
    }

    var ruleSummary: String {
        if rulePayload.isEmpty { return rule }
        return "\(rule)(\(rulePayload))"
    }

    static func parse(_ dict: JSONObject) -> ConnectionItem? {
        guard let id = dict["id"] as? String else { return nil }
        let meta = dict["metadata"] as? JSONObject ?? [:]
        return ConnectionItem(
            id: id,
            host: meta["host"] as? String ?? "",
            inbound: meta["inboundName"] as? String ?? "",
            sniffHost: meta["sniffHost"] as? String ?? "",
            dnsMode: meta["dnsMode"] as? String ?? "",
            remote: meta["remoteDestination"] as? String ?? "",
            destinationIP: meta["destinationIP"] as? String ?? "",
            destinationPort: meta["destinationPort"] as? String ?? "",
            network: meta["network"] as? String ?? "tcp",
            process: meta["process"] as? String ?? "",
            rule: dict["rule"] as? String ?? "",
            rulePayload: dict["rulePayload"] as? String ?? "",
            chains: dict["chains"] as? [String] ?? [],
            upload: (dict["upload"] as? NSNumber)?.int64Value ?? 0,
            download: (dict["download"] as? NSNumber)?.int64Value ?? 0,
            start: dict["start"] as? String ?? ""
        )
    }
}

enum DashboardSection: String, CaseIterable, Identifiable {
    case overview = "总览"
    case rules = "分流"
    case connections = "连接"

    var id: Self { self }
}

enum PolicyTarget: String, CaseIterable, Identifiable {
    case defaultPolicy = "当前节点"
    case openaiPolicy = "AI · OpenAI"
    case googlePolicy = "AI · Google"

    var id: Self { self }

    var shortTitle: String {
        switch self {
        case .defaultPolicy: return "默认出口"
        case .openaiPolicy: return "OpenAI"
        case .googlePolicy: return "Google"
        }
    }
}

struct ToastMessage: Equatable {
    enum Kind {
        case info, success, warning, error
    }
    let id = UUID()
    let text: String
    let kind: Kind
}

func formatBytes(_ bytes: Int64) -> String {
    guard bytes > 0 else { return "0 KB" }
    return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

func formatRate(_ bytesPerSec: Int64) -> String {
    if bytesPerSec <= 0 { return "0 B/s" }
    if bytesPerSec < 1024 { return "\(bytesPerSec) B/s" }
    if bytesPerSec < 1024 * 1024 {
        return String(format: "%.0f KB/s", Double(bytesPerSec) / 1024.0)
    }
    return String(format: "%.1f MB/s", Double(bytesPerSec) / (1024.0 * 1024.0))
}

func formatCompactRate(_ bytesPerSec: Int64) -> String {
    if bytesPerSec <= 0 { return "0K" }
    if bytesPerSec < 1024 { return "\(bytesPerSec)B" }
    if bytesPerSec < 1024 * 1024 {
        return String(format: "%.0fK", Double(bytesPerSec) / 1024.0)
    }
    return String(format: "%.1fM", Double(bytesPerSec) / (1024.0 * 1024.0))
}

func formatSeconds(_ ms: Int?) -> String {
    guard let ms else { return "未通过" }
    return String(format: "%.2fs", Double(ms) / 1000.0)
}

func formatCompactSeconds(_ ms: Int?) -> String {
    guard let ms else { return "—" }
    return String(format: "%.1fs", Double(ms) / 1000.0)
}

func formatQuotaGB(_ bytes: Int64) -> String {
    guard bytes > 0 else { return "0 GB" }
    let gib = Double(bytes) / 1_073_741_824.0
    if gib >= 100 && abs(gib - gib.rounded()) < 0.05 {
        return String(format: "%.0f GB", gib)
    }
    if gib >= 1.0 {
        return String(format: "%.1f GB", gib)
    }
    let mib = Double(bytes) / 1_048_576.0
    return String(format: "%.0f MB", mib)
}
