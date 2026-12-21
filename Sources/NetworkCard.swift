import SwiftUI

struct NetworkCard: View {
    @ObservedObject var controller: Controller
    @State private var expanded = false
    @State private var confirmRepair = false
    private var snapshot: JSONObject { controller.health }
    private func value(_ key: String) -> String { snapshot[key] as? String ?? "待检测" }
    private func enabled(_ key: String) -> Bool { snapshot[key] as? Bool == true }
    private var expectedV6: Bool { (snapshot["ipv6_entry"] as? Bool) ?? true }
    private var ipv4OnlyActive: Bool { !expectedV6 && !enabled("v6_entry") }
    private var mismatch: Bool {
        enabled("pending") || (!snapshot.isEmpty && !["仅本地","双端一致"].contains(value("consistency")))
            || (controller.liveTun && !snapshot.isEmpty && (!enabled("v4_entry") || enabled("v6_entry") != expectedV6))
            || (value("intent") == "tun" && !controller.liveTun)
            || (value("intent") == "system" && !controller.usingTizi)
    }
    private var dns: String {
        guard controller.liveTun else { return "未接管" }
        guard let aaaa = snapshot["aaaa"] as? Bool else { return "未核对" }
        return aaaa ? "A + AAAA" : "仅 A"
    }
    private var title: String {
        if controller.checkingHealth { return "检测中…" }
        if snapshot["failure"] != nil { return "读取失败" }
        if mismatch { return "接管状态待核对" }
        if value("kind") == "待确认" { return "网络待确认" }
        return value("consistency")
    }
    private var color: Color {
        if mismatch || value("kind") == "待确认" || snapshot["failure"] != nil { return TiziPalette.mutedRose }
        return TiziPalette.sage
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "waveform.path.ecg").foregroundStyle(color)
            Text("网络健康").fontWeight(.medium)
            Text(title).foregroundStyle(color).lineLimit(1)
            Spacer()
            Button("重新检测") { controller.scheduleHealth() }
                .disabled(controller.checkingHealth || controller.busy)
            Button("详情", systemImage: "chevron.down") { expanded.toggle() }
                .popover(isPresented: $expanded, arrowEdge: .trailing) { details }
        }
        .font(.caption).buttonStyle(.plain)
        .padding(.horizontal, 9).padding(.vertical, 5)
        .lightModernCard(cornerRadius: 8, tint: color)
    }

    private func row(_ label: String, _ text: String) -> some View {
        HStack { Text(label).foregroundStyle(.secondary); Spacer(); Text(text).monospacedDigit() }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("网络健康").font(.headline)
                Spacer()
                Text(value("interface")).foregroundStyle(.secondary)
                Button("检测") { controller.scheduleHealth() }.disabled(controller.checkingHealth)
            }
            if let error = snapshot["failure"] as? String { Text(error).foregroundStyle(TiziPalette.mutedRose) }
            row("物理出口", value("kind"))
            row("IPv4", "TCP " + value("tcp4") + " · UDP " + value("udp4"))
            row("IPv6", "TCP " + value("tcp6") + " · UDP " + value("udp6"))
            if controller.liveTun {
                let v6Label = ipv4OnlyActive ? "IPv6 已关闭（纯 IPv4）"
                    : (enabled("v6_entry") == expectedV6 ? (enabled("v6_entry") ? "IPv6 已路由" : "IPv6 已关闭") : "IPv6 待核对")
                row("虚拟入口", (enabled("v4_entry") ? "IPv4 已路由" : "IPv4 未确认") + " · " + v6Label)
                if let counts = snapshot["responses"] as? [Int], counts.count == 2 {
                    row("有回包的活跃连接", ipv4OnlyActive ? "IPv4 入口 \(counts[0])" : "IPv4 入口 \(counts[0]) · IPv6 入口 \(counts[1])")
                }
                row("DNS 应答配置", dns)
                if snapshot["geo"] != nil { row("两端 Geo 文件", enabled("geo") ? "一致" : "存在差异") }
            }
            row("规则、模式和节点", value("consistency"))
            if let version = snapshot["generation"] as? String { row("TUN 配置版本", String(version.prefix(8))) }
            if mismatch {
                Text(enabled("pending") ? "上次变更未完成核对，请检查后重新应用。" : "请核对接管方式和两端配置。").foregroundStyle(TiziPalette.mutedRose)
                Button("重新应用保存的配置…") { confirmRepair = true }
                    .disabled(controller.busy || !controller.online || (controller.liveTun && controller.helperOutdated))
                    .alert("重新应用保存的配置？", isPresented: $confirmRepair) {
                        Button("取消", role: .cancel) {}
                        Button("重新应用") { controller.repairConfiguration() }
                    } message: { Text("按保存的节点、模式和分流规则热更新当前内核。接管方式需单独切换。") }
            }
            Divider()
            Picker("TUN DNS", selection: Binding(get: { snapshot["policy"] as? String ?? "dual" },
                                                 set: { controller.setDNSPolicy($0) })) {
                Text("保持双栈").tag("dual")
                Text("优先 IPv4").tag("ipv4")
                Text("自适应").tag("auto")
            }
            .pickerStyle(.segmented)
            .disabled(controller.checkingHealth || controller.busy || !controller.liveTun || controller.helperVersion != "7" || controller.liveMode != "rule" || mismatch)
            if controller.liveTun && controller.liveMode == "rule" && !mismatch && ipv4OnlyActive {
                Text("纯 IPv4 入口已启用 · 已卸载虚拟 IPv6 路由，恢复双栈时自动挂回").foregroundStyle(TiziPalette.sage)
            }
            Text("优先 IPv4 会暂停内置 DNS 的 AAAA 应答。仅 IPv6 网络请切回保持双栈。")
            Text("白名单下，优先 IPv4 和自适应连续两轮确认仅有 IPv4 后，自动卸载虚拟 IPv6 入口（utun479），避免应用误判支持 IPv6。")
            Text("自适应每 5 分钟复查。连续两轮验证 IPv4 可用且 IPv6 探测均失败后暂停 AAAA，确认 IPv6 恢复后重新开启并挂回双栈入口。")
            Text("物理网卡探测阿里与 Cloudflare 公共 DNS 的 TCP 443 和 UDP 53。每项任一目标响应即为已往返。")
                .foregroundStyle(.secondary)
            if controller.helperVersion != "7" { Text("助手 v7 支持按需卸载虚拟 IPv6 入口、配置核对和 DNS 自适应。").foregroundStyle(TiziPalette.warmOchre) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .font(.caption).controlSize(.small).padding(16).frame(width: 356)
    }
}
