import SwiftUI

struct NetworkCard: View {
    @ObservedObject var controller: Controller
    @State private var confirmRepair = false

    private var snapshot: JSONObject { controller.health }
    private func value(_ key: String) -> String { snapshot[key] as? String ?? "未核对" }
    private func enabled(_ key: String) -> Bool { snapshot[key] as? Bool == true }
    private var expectedV6: Bool { (snapshot["ipv6_entry"] as? Bool) ?? false }
    private var mismatch: Bool { controller.hasConfigMismatch }
    private var policy: String { (snapshot["policy"] as? String) == "dual" ? "dual" : "ipv4" }
    private var statusColor: Color {
        if mismatch || snapshot["failure"] != nil { return TiziPalette.mutedRose }
        return TiziPalette.sage
    }

    private func row(_ label: String, _ text: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(text).monospacedDigit()
        }
        .font(.caption2)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TintedMiniIcon(systemName: "network", tint: statusColor)
                Text("TUN IPv6 与双端核对").font(.caption.weight(.semibold))
                Spacer()
                Text(controller.checkingHealth ? "核对中…" : (mismatch ? "待核对" : value("consistency")))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(statusColor)
                Button("核对") { controller.scheduleHealth() }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(controller.checkingHealth || controller.busy)
            }

            if let error = snapshot["failure"] as? String {
                Text(error).font(.caption2).foregroundStyle(TiziPalette.mutedRose)
            }

            if controller.liveTun {
                HStack(spacing: 8) {
                    Text("IPv6 模式").font(.caption2).foregroundStyle(.secondary)
                    Picker("IPv6 模式", selection: Binding(
                        get: { policy },
                        set: { controller.setDNSPolicy($0) }
                    )) {
                        Text("仅 IPv4（推荐）").tag("ipv4")
                        Text("双栈接管 IPv6").tag("dual")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(controller.checkingHealth || controller.busy || !controller.liveTun || controller.helperVersion != "7" || mismatch)
                }

                let v4Label = enabled("v4_entry") ? "IPv4 已路由" : "IPv4 未确认"
                let v6Label = (!expectedV6 && !enabled("v6_entry")) ? "IPv6 已关闭"
                    : (enabled("v6_entry") == expectedV6 ? "IPv6 已路由" : "IPv6 待核对")
                row("虚拟入口", "\(v4Label) · \(v6Label)")
                if let geo = snapshot["geo"] as? Bool {
                    row("两端 Geo 文件", geo ? "一致" : "存在差异")
                }
                if let version = snapshot["generation"] as? String {
                    row("TUN 配置版本", String(version.prefix(8)))
                }
            }

            Text("默认仅保留 IPv4 入口（utun478），不自动切网重载；如在双栈网络遇到浏览器走 IPv6 绕过代理，可手动切至双栈接管。")
                .font(.caption2)
                .foregroundStyle(.secondary)

            if mismatch {
                HStack {
                    Text(enabled("pending") ? "上次变更未完成核对，请重新应用。" : "两端配置或入口存在差异。")
                        .font(.caption2)
                        .foregroundStyle(TiziPalette.mutedRose)
                    Spacer()
                    Button("重新应用…") { confirmRepair = true }
                        .buttonStyle(.borderedProminent)
                        .tint(TiziPalette.warmOchre)
                        .controlSize(.mini)
                        .disabled(controller.busy || !controller.online || (controller.liveTun && controller.helperOutdated))
                        .alert("重新应用保存的配置？", isPresented: $confirmRepair) {
                            Button("取消", role: .cancel) {}
                            Button("重新应用") { controller.repairConfiguration() }
                        } message: {
                            Text("按保存的节点、模式和分流规则热更新当前内核。接管方式需单独切换。")
                        }
                }
            }
        }
        .padding(10)
        .lightModernCard(cornerRadius: 11)
    }
}
