import Foundation
import SystemConfiguration

struct Failure: LocalizedError {
    let text: String
    var errorDescription: String? { text }
    init(_ text: String) { self.text = text }
}

let defaultBypassList: [String] = [
    "127.0.0.1",
    "localhost",
    "*.local",
    "169.254/16",
    "10.0.0.0/8",
    "172.16.0.0/12",
    "192.168.0.0/16",
    "fc00::/7",
    "fe80::/10",
    "*.lan",
    "<local>",
]

func loadBypassList(folder: URL) -> [String] {
    let path = folder.appendingPathComponent("bypass.json")
    guard let data = try? Data(contentsOf: path),
          let raw = try? JSONSerialization.jsonObject(with: data) as? [String] else {
        return defaultBypassList
    }
    let cleaned = raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    return cleaned.isEmpty ? defaultBypassList : cleaned
}

func releaseService(
    prefs: SCPreferences,
    saved: [String: Any],
    overrides: [String: Any]
) throws {
    guard let oldID = saved["id"] as? String,
          let service = SCNetworkServiceCopy(prefs, oldID as CFString),
          let proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies) else {
        throw Failure("原网络服务暂不可用，已保留代理备份")
    }
    var config = SCNetworkProtocolGetConfiguration(proto) as? [String: Any] ?? [:]
    let original = saved["values"] as? [String: Any] ?? [:]
    let savedBypass = saved["overridesBypass"] as? [String]

    // Preserve a proxy type if another client has changed its endpoint.
    let groups: [[String]] = [
        ["HTTPEnable", "HTTPProxy", "HTTPPort"],
        ["HTTPSEnable", "HTTPSProxy", "HTTPSPort"],
        ["SOCKSEnable", "SOCKSProxy", "SOCKSPort"],
        ["ProxyAutoConfigEnable"],
        ["ProxyAutoDiscoveryEnable"],
    ]
    for keys in groups {
        if keys.allSatisfy({ (config[$0] as? NSObject)?.isEqual(overrides[$0]) == true }) {
            for key in keys { config[key] = original[key] }
        }
    }
    if let currentBypass = config["ExceptionsList"] as? [String] {
        let expected = savedBypass ?? (overrides["ExceptionsList"] as? [String] ?? defaultBypassList)
        if currentBypass == expected || currentBypass == saved["pendingBypass"] as? [String] {
            config["ExceptionsList"] = original["ExceptionsList"]
        }
    }
    guard SCNetworkProtocolSetConfiguration(proto, config as CFDictionary),
          SCPreferencesCommitChanges(prefs), SCPreferencesApplyChanges(prefs) else {
        throw Failure("恢复系统代理失败，已保留备份")
    }
    SCPreferencesSynchronize(prefs)
    guard let serviceAfter = SCNetworkServiceCopy(prefs, oldID as CFString),
          let protoAfter = SCNetworkServiceCopyProtocol(serviceAfter, kSCNetworkProtocolTypeProxies),
          ((SCNetworkProtocolGetConfiguration(protoAfter) as? [String: Any] ?? [:]) as NSDictionary).isEqual(to: config) else {
        throw Failure("原代理配置读回不符，已保留备份")
    }
}

// Invoked with user authorization. Manages primary service proxy settings with ExceptionsList & auto-migration.
func configure() throws {
    let args = CommandLine.arguments
    guard args.count >= 3, ["take", "release"].contains(args[1]), let uid = UInt32(args[2]), uid > 0 else {
        throw Failure("参数错误")
    }
    let port = args.count >= 4 ? (Int(args[3]) ?? 17897) : 17897
    let fm = FileManager.default
    let folder = URL(fileURLWithPath: "/Library/Application Support/local.bin.tizi/\(uid)")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let backup = folder.appendingPathComponent("proxy.plist")

    guard let prefs = SCPreferencesCreate(nil, "梯子" as CFString, nil), SCPreferencesLock(prefs, true) else {
        throw Failure("无法锁定网络配置")
    }
    defer { SCPreferencesUnlock(prefs) }

    guard let store = SCDynamicStoreCreate(nil, "梯子" as CFString, nil, nil) else {
        throw Failure("系统网络状态不可用")
    }
    let global = (SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString)
        ?? SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv6" as CFString)) as? [String: Any]
    let take = args[1] == "take"
    let bypassList = loadBypassList(folder: folder)

    let overrides: [String: Any] = [
        "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": port,
        "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": port,
        "SOCKSEnable": 1, "SOCKSProxy": "127.0.0.1", "SOCKSPort": port,
        "ProxyAutoConfigEnable": 0,
        "ProxyAutoDiscoveryEnable": 0,
        "ExceptionsList": bypassList,
    ]

    var snapshots: [String: [String: Any]] = [:]
    if fm.fileExists(atPath: backup.path) {
        guard let file = NSDictionary(contentsOf: backup) as? [String: Any] else {
            throw Failure("代理备份无法读取")
        }
        if let legacyID = file["id"] as? String { snapshots[legacyID] = file }
        else if let services = file["services"] as? [String: [String: Any]] { snapshots = services }
        else { throw Failure("无法识别代理备份") }
    }
    func persist() throws {
        if snapshots.isEmpty {
            if fm.fileExists(atPath: backup.path) { try fm.removeItem(at: backup) }
        } else if !(["services": snapshots] as NSDictionary).write(to: backup, atomically: true) {
            throw Failure("无法保存各网络服务的代理备份")
        }
    }
    func restore(_ id: String) throws {
        guard let saved = snapshots[id] else { return }
        try releaseService(prefs: prefs, saved: saved, overrides: overrides)
        snapshots.removeValue(forKey: id)
        try persist()
    }
    if !take {
        var failures: [String] = []
        for id in Array(snapshots.keys) {
            do { try restore(id) } catch { failures.append(error.localizedDescription) }
        }
        if !failures.isEmpty { throw Failure(failures.joined(separator: "；")) }
        return
    }

    guard let id = global?["PrimaryService"] as? String else { throw Failure("找不到活动网络服务") }
    for previousID in Array(snapshots.keys) where previousID != id {
        if SCNetworkServiceCopy(prefs, previousID as CFString) != nil { try restore(previousID) }
    }
    guard let service = SCNetworkServiceCopy(prefs, id as CFString),
          let proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies) else {
        throw Failure("找不到活动网络代理配置")
    }
    var config = SCNetworkProtocolGetConfiguration(proto) as? [String: Any] ?? [:]
    if snapshots[id] == nil {
        snapshots[id] = ["id": id, "values": config.filter { overrides[$0.key] != nil },
                         "overridesBypass": bypassList]
    }
    snapshots[id]?["pendingBypass"] = bypassList
    try persist()
    config.merge(overrides) { _, newValue in newValue }
    guard SCNetworkProtocolSetConfiguration(proto, config as CFDictionary),
          SCPreferencesCommitChanges(prefs),
          SCPreferencesApplyChanges(prefs) else {
        throw Failure("系统代理写入失败，原配置已备份")
    }
    snapshots[id]?["overridesBypass"] = bypassList
    snapshots[id]?.removeValue(forKey: "pendingBypass")
    try persist()
}

do {
    try configure()
} catch {
    FileHandle.standardError.write(Data(error.localizedDescription.utf8))
    exit(1)
}
