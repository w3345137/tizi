import AppKit
import SwiftUI

// MARK: - 精简 3 页签莫兰迪轻现代主看板（516pt 紧凑固定宽度，切页零高度跳动）
// 总览（控制 + 农夫山泉剩余额度 + 全量节点与 Codex/反重力综合测速榜）| 分流 | 连接
// 订阅管理与系统设置为返回式子页，彻底消除总览 / 节点 / 订阅 / 测速的重复界面。

struct DashboardView: View {
    @ObservedObject var controller: Controller

    // Local view filters & drafts
    @State private var confirmApexTest = false
    @State private var resumeApexTest = true
    @State private var showLinkPopover = false
    @State private var selectedSourceFilter = "all"
    @State private var nodeSearch = ""
    @State private var qualifiedOnly = false
    @State private var showHistory = false
    @State private var connSearch = ""
    @State private var connFilter: ConnFilter = .all

    // Subscription form
    @State private var addingSub = false
    @State private var subNameDraft = ""
    @State private var subURLDraft = ""
    @State private var subUseProxy = true

    // Rules draft
    @State private var rulePolicy = "whitelist"
    @State private var rulesDraft = ""
    @State private var editingRules = false
    @State private var ruleSearch = ""
    @State private var rulesDirty = false
    @State private var rulesError: String? = nil

    // Bypass draft
    @State private var bypassDraft = ""
    @State private var bypassDirty = false

    private enum ConnFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case proxy = "代理"
        case direct = "直连"
        var id: Self { self }
    }

    private var uniformBodyHeight: CGFloat {
        let visibleHeight = NSScreen.main?.visibleFrame.height ?? 800
        return min(476, max(380, visibleHeight - 200))
    }

    private var inSubpage: Bool {
        controller.showingSystemSettings || controller.showingSubscriptions
    }

    var body: some View {
        VStack(spacing: 0) {
            if !inSubpage {
                Picker("功能", selection: $controller.selectedSection) {
                    ForEach(DashboardSection.allCases) { section in
                        Text(section.rawValue).tag(section)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .onChange(of: controller.selectedSection) { _, _ in
                    controller.updateConnectionPolling()
                }

                Divider().opacity(0.6)
            }

            Group {
                if controller.showingSystemSettings {
                    systemSettingsPage
                } else if controller.showingSubscriptions {
                    subscriptionsSubpage
                } else {
                    switch controller.selectedSection {
                    case .overview: overviewPage
                    case .rules: rulesPage
                    case .connections: connectionsPage
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: uniformBodyHeight, alignment: .top)

            if let toast = controller.toast {
                TiziToastBanner(toast: toast) {
                    controller.dismissToast()
                }
                .padding(.horizontal, 11)
                .padding(.bottom, 6)
            }

            Divider().opacity(0.6)
            footerBar
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
        }
        .frame(width: 516)
        .alert("逐条切换极速版线路进行测速？", isPresented: $confirmApexTest) {
            Button("取消", role: .cancel) {}
            Button("开始测速") { controller.startApexRanking(resume: resumeApexTest, sharedSwitch: true) }
        } message: {
            Text("测速会切换极速版的共享线路，其他使用 7890 的应用也会受影响。梯子检测到自己的业务依赖该线路时会跳过测速。")
        }
        .onAppear {
            rulePolicy = controller.prefs.rulePolicy
            rulesDraft = controller.prefs.rules
            let bp = controller.prefs.bypass.isEmpty ? controller.defaultBypass : controller.prefs.bypass
            bypassDraft = bp.joined(separator: "\n")
        }
        .onChange(of: controller.prefs.rulePolicy) { _, value in
            if !rulesDirty { rulePolicy = value }
        }
        .onChange(of: controller.prefs.rules) { _, newValue in
            if !rulesDirty { rulesDraft = newValue }
        }
    }

    private func requestApexTest(resume: Bool) {
        if controller.followsApex {
            resumeApexTest = resume
            confirmApexTest = true
        } else {
            controller.startApexRanking(resume: resume)
        }
    }

    // MARK: - 1. 总览页签（控制 + 额度 + 统一节点与 AI 综合测速榜）

    private var overviewAccentColor: Color {
        if !controller.online { return TiziPalette.mutedRose }
        if controller.liveTun { return TiziPalette.dustyTeal }
        if controller.usingTizi { return TiziPalette.sage }
        return TiziPalette.warmOchre
    }

    private var overviewLinkLabel: String {
        if !controller.online { return "内核离线" }
        if controller.liveTun { return "TUN 接管" }
        if controller.usingTizi { return "系统代理" }
        return "旁路运行"
    }

    private var overviewPage: some View {
        VStack(spacing: 6) {
            // 1) 紧凑页头
            HStack(spacing: 8) {
                LightModernHeaderIcon(
                    systemName: controller.liveTun ? "shield.lefthalf.filled" : "point.3.connected.trianglepath.dotted",
                    tint: overviewAccentColor
                )
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("梯子")
                            .font(.system(size: 14, weight: .semibold))
                        Button {
                            showLinkPopover.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(overviewAccentColor)
                                    .frame(width: 6, height: 6)
                                Text(overviewLinkLabel)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.primary)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .lightModernPill(cornerRadius: 99)
                        }
                        .buttonStyle(.plain)
                        .help("查看代理端口与内核详情")
                        .popover(isPresented: $showLinkPopover, arrowEdge: .bottom) {
                            linkDetailPopover
                        }
                    }
                    Text(controller.online
                         ? "当前出口 · \(controller.displayCurrentNodeName)"
                         : "独立代理内核未运行")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)

                Menu {
                    Button("常规毫秒测延迟（免费）") {
                        controller.probeAllDelays()
                    }
                    Divider()
                    Button("农夫山泉 AI 双端实测（断点续测）") {
                        requestApexTest(resume: true)
                    }
                    Button("农夫山泉全量重新实测") {
                        requestApexTest(resume: false)
                    }
                    Divider()
                    Button("Clash Verge / 订阅节点 AI 双端实测") {
                        controller.startAIRanking(onlyFastestTopN: 6, resume: true)
                    }
                } label: {
                    Label(controller.testingAI ? "实测中…" : (controller.probingDelays ? "测延迟…" : "测速"), systemImage: "bolt.fill")
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .fixedSize()
                .disabled(!controller.online || controller.busy || controller.testingAI)

                HeaderIconButton(
                    systemName: "arrow.clockwise",
                    help: "刷新内核、节点与额度状态",
                    disabled: controller.busy
                ) {
                    controller.refreshFullStatus()
                }

                HeaderIconButton(
                    systemName: "square.stack.3d.up",
                    help: "管理订阅与导入配置"
                ) {
                    controller.showingSystemSettings = false
                    controller.showingSubscriptions = true
                }

                HeaderIconButton(
                    systemName: "gearshape",
                    tint: controller.helperOutdated ? TiziPalette.warmOchre : .secondary,
                    help: "系统设置与特权助手"
                ) {
                    controller.showingSubscriptions = false
                    controller.showingSystemSettings = true
                }
            }

            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("接管方式").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    Picker("接管方式", selection: Binding(
                        get: { controller.captureMode },
                        set: { controller.setCaptureMode($0) }
                    )) {
                        if controller.captureMode == "both" {
                            Text("并用中").tag("both")
                        }
                        Text("关闭").tag("off")
                        Text("系统代理").tag("system")
                        Text("TUN").tag("tun")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(controller.busy || (!controller.online && controller.captureMode == "off"))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity)
                .lightModernCard(cornerRadius: 9)
                VStack(alignment: .leading, spacing: 4) {
                    Text("分流模式").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    Picker("分流模式", selection: Binding(
                        get: { controller.liveMode },
                        set: { controller.setMode($0) }
                    )) {
                        Text("直连").tag("direct")
                        Text("规则").tag("rule")
                        Text("全局").tag("global")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(!controller.online || controller.busy)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity)
                .lightModernCard(cornerRadius: 9)
            }

            // 3) 农夫山泉剩余额度条（仅异常时显示配置待核对横幅）
            quotaStripCard
            if controller.hasConfigMismatch {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(TiziPalette.warmOchre)
                    Text("配置与运行状态待核对")
                        .font(.caption2)
                        .lineLimit(1)
                    Spacer()
                    Button("去核对") {
                        controller.showingSubscriptions = false
                        controller.showingSystemSettings = true
                        controller.scheduleHealth()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(TiziPalette.warmOchre)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .lightModernCard(cornerRadius: 8, tint: TiziPalette.warmOchre)
            }

            // 4) 条件提示条（助手可升级 / AI 实测进度）
            if controller.helperOutdated {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.caption)
                        .foregroundStyle(TiziPalette.warmOchre)
                    Text("助手 v7 支持按需卸载虚拟 IPv6 入口、配置对账和条件回滚")
                        .font(.caption2)
                        .lineLimit(1)
                    Spacer()
                    Button("去升级") {
                        controller.showingSubscriptions = false
                        controller.showingSystemSettings = true
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(TiziPalette.warmOchre)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .lightModernCard(cornerRadius: 8, tint: TiziPalette.warmOchre)
            }

            if controller.testingAI {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        ProgressView().controlSize(.mini)
                        Text(controller.rankProgress?.current.map { "正在 AI 双端实测：\($0)" } ?? "正在初始化隔离测试内核…")
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                        Spacer()
                        if let prog = controller.rankProgress {
                            Text("\(prog.completed) / \(prog.total)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let prog = controller.rankProgress, prog.total > 0 {
                        GeometryReader { proxy in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.primary.opacity(0.09))
                                Capsule()
                                    .fill(TiziPalette.mutedIndigo)
                                    .frame(width: max(6, proxy.size.width * prog.fraction))
                            }
                        }
                        .frame(height: 4)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .lightModernCard(cornerRadius: 9, tint: TiziPalette.mutedIndigo)
            }

            // 5) 统一全量节点 & Codex/反重力综合测速榜（占满剩余全部高度）
            unifiedNodesCard
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // 农夫山泉紧凑单行剩余额度条
    private var quotaStripCard: some View {
        let quota = controller.apexQuota
        return HStack(spacing: 8) {
            Text("农夫山泉")
                .font(.caption.weight(.semibold))
            if controller.followsApex {
                if controller.apexRunning {
                    Text("极速版在线")
                        .font(.caption2)
                        .foregroundStyle(TiziPalette.sage)
                } else {
                    Button("打开极速版") { controller.openApexApp() }
                        .font(.caption2)
                        .buttonStyle(.plain)
                        .foregroundStyle(TiziPalette.slateBlue)
                }
            } else {
                Text("独立直连")
                    .font(.caption2)
                    .foregroundStyle(TiziPalette.sage)
            }
            if let q = quota {
                if q.total > 0 {
                    ProgressView(value: q.remainingFraction)
                        .tint(q.remainingFraction < 0.15 ? TiziPalette.mutedRose : TiziPalette.sage)
                        .frame(maxWidth: .infinity)
                } else {
                    Spacer(minLength: 4)
                }
                HStack(spacing: 3) {
                    Text("剩余 " + formatQuotaGB(q.remaining)).fontWeight(.semibold)
                    if q.total > 0 { Text("/ " + formatQuotaGB(q.total)).foregroundStyle(.secondary) }
                }
                .font(.caption2.monospacedDigit())
                .lineLimit(1)
            } else {
                Spacer(minLength: 4)
                Text("暂无额度数据").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .lightModernCard(cornerRadius: 8)
        .help([quota?.planName, quota?.expireText.map { "到期 " + $0 }].compactMap { $0 }.joined(separator: " · "))
    }

    // MARK: - 统一节点 & AI 双端测速榜单（Codex + 反重力综合快的在前）

    private var availableSources: [(id: String, title: String, count: Int)] {
        var counts: [String: Int] = [:]
        var titles: [String: String] = [:]
        var order: [String] = []
        for n in controller.allNodes {
            if counts[n.sourceID] == nil {
                order.append(n.sourceID)
                titles[n.sourceID] = (n.sourceID == "verge") ? "Clash Verge" : n.sourceName
            }
            counts[n.sourceID, default: 0] += 1
        }
        // Put 农夫山泉 right after 全部 so it's 1 click away
        order.sort { a, b in
            if a == "farm" { return true }
            if b == "farm" { return false }
            return a < b
        }
        var list: [(String, String, Int)] = [("all", "全部", controller.allNodes.count)]
        for id in order {
            list.append((id, titles[id] ?? id, counts[id] ?? 0))
        }
        return list
    }

    private var qualifiedNodeCount: Int {
        controller.allNodes.filter { entry in
            if selectedSourceFilter != "all" && entry.sourceID != selectedSourceFilter { return false }
            return controller.rankRow(for: entry)?.isQualified == true
        }.count
    }

    private var filteredAndSortedNodes: [NodeEntry] {
        let q = nodeSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = controller.allNodes.filter { entry in
            if entry.source == "farm" && selectedSourceFilter == "all" && q.isEmpty &&
                !controller.farmTop.contains(entry.name) && !controller.isNodeSelected(entry) { return false }
            if selectedSourceFilter != "all" && entry.sourceID != selectedSourceFilter { return false }
            if qualifiedOnly && controller.rankRow(for: entry)?.isQualified != true { return false }
            if q.isEmpty { return true }
            return entry.name.lowercased().contains(q)
                || entry.sourceName.lowercased().contains(q)
                || entry.shortProtocol.lowercased().contains(q)
        }

        // 严格按「Codex + 反重力双端综合速度快的放前面」排序：
        // Tier 0: 双端均通过 -> 按综合平均耗时 (codex + agy) / 2 由小到大
        // Tier 1: 单端通过 -> 按通过端耗时由小到大
        // Tier 2: 未跑 AI 但常规延迟连通 -> 按常规延迟由低到高
        // Tier 3: 双端未通过 / 测速报错 / 未测
        return filtered.sorted { a, b in
            let ka = nodeSortKey(a)
            let kb = nodeSortKey(b)
            if ka.tier != kb.tier { return ka.tier < kb.tier }
            if ka.primary != kb.primary { return ka.primary < kb.primary }
            if ka.secondary != kb.secondary { return ka.secondary < kb.secondary }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    private func nodeSortKey(_ entry: NodeEntry) -> (tier: Int, primary: Int, secondary: Int) {
        let rank = controller.rankRow(for: entry)
        let delay = controller.delays[entry.runtimeName] ?? -1
        if let combined = rank?.combinedMs {
            return (0, combined, rank?.score ?? combined)
        }
        if let single = rank?.bestSingleMs {
            return (1, single, delay > 0 ? delay : Int.max)
        }
        if delay > 0 {
            return (2, delay, Int.max)
        }
        // Distinguish untested (3) from failed AI test (4)
        if rank != nil {
            return (4, Int.max, Int.max)
        }
        return (3, Int.max, Int.max)
    }

    private var unifiedNodesCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            // 筛选条：来源胶囊 + 仅双端通过 + 搜索
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 3) {
                        ForEach(availableSources, id: \.id) { src in
                            MorandiFilterPill(
                                title: "\(src.title) \(src.count)",
                                selected: selectedSourceFilter == src.id,
                                tint: src.id == "farm" ? TiziPalette.warmOchre : TiziPalette.slateBlue
                            ) {
                                selectedSourceFilter = src.id
                            }
                        }
                        MorandiFilterPill(
                            title: "双端通过 \(qualifiedNodeCount)",
                            selected: qualifiedOnly,
                            tint: TiziPalette.sage
                        ) {
                            qualifiedOnly.toggle()
                        }
                    }
                }

                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    TextField("搜节点…", text: $nodeSearch)
                        .textFieldStyle(.plain)
                        .font(.caption2)
                    if !nodeSearch.isEmpty {
                        Button { nodeSearch = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .lightModernPill(cornerRadius: 7)
                .frame(width: 112)
            }

            // 列头（对齐每一列数值）
            HStack(spacing: 5) {
                Text("节点 · 综合快的在前")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("Codex")
                    .frame(width: 48, alignment: .trailing)
                Text("反重力")
                    .frame(width: 48, alignment: .trailing)
                Text("综合")
                    .frame(width: 50, alignment: .trailing)
                Text("延迟")
                    .frame(width: 52, alignment: .trailing)
            }
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 8)
            .padding(.top, 1)

            Divider().opacity(0.45)

            if filteredAndSortedNodes.isEmpty {
                VStack(spacing: 5) {
                    Image(systemName: "tray")
                        .font(.title3)
                        .foregroundStyle(.tertiary)
                    Text(controller.allNodes.isEmpty ? "暂无可用节点，请点击右上角「订阅管理」导入" : "没有符合筛选条件的节点")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical) {
                    LazyVStack(spacing: 2) {
                        ForEach(filteredAndSortedNodes) { entry in
                            UnifiedNodeRow(
                                entry: entry,
                                isSelected: controller.isNodeSelected(entry),
                                delayMs: controller.delays[entry.runtimeName],
                                rankRow: controller.rankRow(for: entry),
                                onSelect: { controller.selectNode(entry, for: .defaultPolicy) },
                                onProbe: {
                                    if !entry.apexVirtual {
                                        controller.probeSingleDelay(entry.runtimeName)
                                    }
                                }
                            )
                        }
                    }
                }
                .scrollIndicators(.automatic)
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .padding(9)
        .lightModernCard(cornerRadius: 11)
    }

    private var linkDetailPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("代理内核详情")
                .font(.subheadline.weight(.semibold))
            Divider()
            detailMetricRow("内核版本", controller.coreVersion.isEmpty ? "Mihomo" : controller.coreVersion)
            detailMetricRow("本地混合端口", "127.0.0.1:\(String(controller.mixedPort))")
            detailMetricRow("默认出口", controller.displayCurrentNodeName)
            detailMetricRow("AI · OpenAI", controller.openaiNow)
            detailMetricRow("AI · Google", controller.googleNow)
            detailMetricRow("活跃连接", "\(controller.connections.count) 条 · 总计 \(formatBytes(controller.downloadTotal + controller.uploadTotal))")
            detailMetricRow("特权助手", controller.helper ? "v\(controller.helperVersion ?? "1") 在线" : "未安装")
            Divider()
            HStack {
                Button("复制代理环境变量") {
                    let cmd = "export https_proxy=http://127.0.0.1:\(controller.mixedPort) http_proxy=http://127.0.0.1:\(controller.mixedPort) all_proxy=socks5://127.0.0.1:\(controller.mixedPort)"
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(cmd, forType: .string)
                    showLinkPopover = false
                    controller.showToast("已复制终端代理环境变量命令", kind: .success)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
                Button("关闭") { showLinkPopover = false }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(width: 286)
    }

    private func detailMetricRow(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).font(.caption2).foregroundStyle(.secondary)
            Spacer()
            Text(v).font(.caption2.monospacedDigit().weight(.medium)).lineLimit(1).truncationMode(.middle)
        }
    }

    // MARK: - 2. 分流页签（AI 专属出口分配 + 自定义优先规则）

    private var policyChoiceNames: [String] {
        var list = ["当前节点"] + controller.routableNodes.map(\.runtimeName)
        if controller.followsApex {
            let bridge = "农夫 · 跟随极速版当前线路"
            if !list.contains(bridge) { list.append(bridge) }
        }
        list.append("DIRECT")
        return list
    }

    private var rulesPage: some View {
        VStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    TintedMiniIcon(systemName: "brain.head.profile", tint: TiziPalette.mutedIndigo)
                    Text("AI 服务分场景出口")
                        .font(.caption.weight(.semibold))
                    Text("毫秒热切，独立于默认节点")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                HStack(spacing: 10) {
                    policyPickerTile(
                        title: "OpenAI / Codex",
                        selection: Binding(
                            get: { controller.openaiNow },
                            set: { controller.assignPolicyOption($0, for: .openaiPolicy) }
                        )
                    )
                    policyPickerTile(
                        title: "Google / 反重力",
                        selection: Binding(
                            get: { controller.googleNow },
                            set: { controller.assignPolicyOption($0, for: .googlePolicy) }
                        )
                    )
                }
            }
            .padding(10)
            .lightModernCard(cornerRadius: 11)

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Text("自定义优先分流规则")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Button(editingRules ? "查看列表" : "编辑规则") { editingRules.toggle() }
                        .controlSize(.small)
                }
                if editingRules {
                    Picker("规则策略", selection: $rulePolicy) {
                        Text("白名单 · 其余直连").tag("whitelist")
                        Text("继承 Verge 基线").tag("inherit")
                        Text("自定义兜底").tag("custom")
                    }
                    .onChange(of: rulePolicy) { _, value in
                        if value != controller.prefs.rulePolicy { rulesDirty = true }
                    }
                    HStack {
                        templatePill("域名") { appendRule("DOMAIN-SUFFIX,example.com,当前节点") }
                        templatePill("进程") { appendRule("PROCESS-NAME,Safari,DIRECT") }
                        templatePill("网段") { appendRule("IP-CIDR,10.0.0.0/8,DIRECT,no-resolve") }
                        templatePill("OpenAI") { appendRule("DOMAIN-SUFFIX,openai.com,AI · OpenAI") }
                    }
                    TextEditor(text: Binding(get: { rulesDraft }, set: { rulesDraft = $0; rulesDirty = true }))
                        .font(.system(size: 11.5, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .background(Color(nsColor: .textBackgroundColor).opacity(0.55), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                        }
                } else {
                    rulesList
                }
                if let rulesError {
                    Text(rulesError)
                        .font(.caption2)
                        .foregroundStyle(TiziPalette.mutedRose)
                        .lineLimit(2)
                }

                HStack {
                    Button("还原") {
                        rulePolicy = controller.prefs.rulePolicy
                        rulesDraft = controller.prefs.rules
                        rulesDirty = false
                        rulesError = nil
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled((rulesDraft == controller.prefs.rules && rulePolicy == controller.prefs.rulePolicy) || controller.busy)

                    Spacer()

                    Button("校验并热应用") {
                        rulesError = nil
                        controller.applyRules(rulesDraft, policy: rulePolicy) { err in
                            if let err {
                                rulesError = err
                            } else {
                                rulesDraft = controller.prefs.rules
                                rulesDirty = false
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(TiziPalette.slateBlue)
                    .controlSize(.small)
                    .disabled(controller.busy || !controller.online)
                }
            }
            .padding(10)
            .lightModernCard(cornerRadius: 11)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var rulesList: some View {
        let lines = rulesDraft.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        let rows = lines.enumerated().filter { ruleSearch.isEmpty || $0.element.localizedCaseInsensitiveContains(ruleSearch) }
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                TextField("搜索规则、域名或策略", text: $ruleSearch)
                    .textFieldStyle(.roundedBorder)
                Text("\(rows.count) 条").font(.caption2).foregroundStyle(.secondary)
            }
            if rows.isEmpty {
                Text(lines.isEmpty ? "暂无自定义规则" : "没有匹配的规则").font(.caption).foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows, id: \.offset) { index, rule in
                            ruleRow(index + 1, rule)
                            Divider()
                        }
                    }
                }
            }
        }
    }

    private func ruleRow(_ position: Int, _ rule: String) -> some View {
        var fields = rule.components(separatedBy: ",")
        let noResolve = fields.last == "no-resolve"
        if noResolve { fields.removeLast() }
        let kind = fields.removeFirst()
        let policy = fields.popLast() ?? ""
        let labels = ["DOMAIN": "域名", "DOMAIN-SUFFIX": "域名后缀", "DOMAIN-KEYWORD": "域名关键词",
                      "GEOSITE": "站点集", "IP-CIDR": "IPv4 网段", "IP-CIDR6": "IPv6 网段",
                      "PROCESS-NAME": "进程", "DST-PORT": "目标端口", "AND": "组合条件", "MATCH": "兜底"]
        let condition = kind == "MATCH" ? "其余所有连接" : fields.joined(separator: ",")
        return HStack(spacing: 8) {
            Text(String(position)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary).frame(width: 26, alignment: .trailing)
            VStack(alignment: .leading, spacing: 2) {
                Text(condition).font(.caption.weight(.medium)).lineLimit(2)
                Text((labels[kind] ?? kind) + (noResolve ? " · 不触发解析" : "")).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Text(["DIRECT": "直连", "REJECT": "拦截"][policy] ?? policy)
                .font(.caption.weight(.medium))
                .foregroundStyle(policy == "REJECT" ? TiziPalette.mutedRose : policy == "DIRECT" ? TiziPalette.sage : TiziPalette.slateBlue)
        }
        .padding(.vertical, 5)
        .help(rule)
    }

    private func policyPickerTile(title: String, selection: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
            Picker(title, selection: selection) {
                ForEach(policyChoiceNames, id: \.self) { opt in
                    Text(opt == "当前节点" ? "跟随默认出口" : opt).tag(opt)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .disabled(!controller.online)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func templatePill(_ title: String, action: @escaping () -> Void) -> some View {
        Button("+ \(title)", action: action)
            .buttonStyle(.plain)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(TiziPalette.slateBlue)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(TiziPalette.slateBlue.opacity(0.11), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    private func appendRule(_ line: String) {
        var lines = rulesDraft.components(separatedBy: "\n")
        if let fallback = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("MATCH,") }) {
            lines.insert(line, at: fallback)
            rulesDraft = lines.joined(separator: "\n")
        } else {
            if !rulesDraft.isEmpty && !rulesDraft.hasSuffix("\n") { rulesDraft += "\n" }
            rulesDraft += line + "\n"
        }
        rulesDirty = true
    }

    // MARK: - 3. 连接页签

    private var filteredConnections: [ConnectionItem] {
        let q = connSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return (showHistory ? controller.recentWeChat : controller.connections).filter { item in
            switch connFilter {
            case .all: break
            case .proxy: if item.isDirect || item.chains.isEmpty || item.primaryChain.hasPrefix("REJECT") { return false }
            case .direct: if !item.isDirect { return false }
            }
            if q.isEmpty { return true }
            return item.displayHost.lowercased().contains(q)
                || item.process.lowercased().contains(q)
                || item.primaryChain.lowercased().contains(q)
                || item.detail.lowercased().contains(q)
                || item.ruleSummary.lowercased().contains(q)
        }
    }

    private var connectionsPage: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(TiziPalette.slateBlue)
                    Text("↓ \(formatRate(controller.downRate)) · ↑ \(formatRate(controller.upRate))")
                        .font(.caption.monospacedDigit().weight(.medium))
                }
                Spacer()
                Text("活跃 \(controller.connections.count) 条 · 累计 \(formatBytes(controller.downloadTotal + controller.uploadTotal))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .lightModernCard(cornerRadius: 10)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    HStack(spacing: 2) {
                        ForEach(ConnFilter.allCases) { f in
                            MorandiFilterPill(title: f.rawValue, selected: connFilter == f) {
                                connFilter = f
                            }
                        }
                    }
                    .padding(2)
                    .lightModernPill(cornerRadius: 7)

                    HStack(spacing: 4) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        TextField("过滤域名 / 进程 / 节点…", text: $connSearch)
                            .textFieldStyle(.plain)
                            .font(.caption2)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .lightModernPill(cornerRadius: 7)

                    Button("全部断开") {
                        controller.closeAllConnections()
                    }
                    .buttonStyle(.plain)
                    .font(.caption2)
                    .foregroundStyle(TiziPalette.mutedRose)
                    .disabled(showHistory || controller.connections.isEmpty)
                }

                HStack(spacing: 8) {
                    Picker("记录", selection: $showHistory) {
                        Text("实时").tag(false)
                        Text("微信记录 · \(controller.recentWeChat.count)").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 200)
                    Spacer()
                    if showHistory {
                        Button("清空") { controller.recentWeChat = [] }.disabled(controller.diagnosisSeconds > 0)
                    }
                    Button(controller.diagnosisSeconds > 0 ? "停止采样 · \(controller.diagnosisSeconds)s" : "微信诊断 90 秒") {
                        connSearch = ""
                        connFilter = .all
                        showHistory = true
                        controller.toggleDiagnosis()
                    }.disabled(!controller.online)
                }.controlSize(.small)
                if showHistory {
                    Text("每半秒记录微信连接，最多保留 150 条在内存中。关闭面板后继续至倒计时结束。暂无收发不代表发送失败。")
                        .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let error = controller.connectionError {
                    Text("连接读取失败 · " + error).font(.caption).foregroundStyle(TiziPalette.mutedRose)
                }
                if filteredConnections.isEmpty {
                    VStack(spacing: 5) {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .font(.title3)
                            .foregroundStyle(.tertiary)
                        Text(showHistory ? "开始微信诊断后，在微信中打开原图或发送图片" : (controller.online ? "当前没有匹配的活跃连接" : "内核离线"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView(.vertical) {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(filteredConnections.prefix(150).enumerated()), id: \.element.id) { idx, item in
                                if idx > 0 { Divider().opacity(0.4).padding(.leading, 22) }
                                ConnectionRowView(item: item, historical: showHistory) {
                                    controller.closeConnection(id: item.id)
                                }
                            }
                        }
                    }
                    .scrollIndicators(.automatic)
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
            .padding(10)
            .lightModernCard(cornerRadius: 11)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - 4. 订阅管理子页（返回式子页，不占用顶部分段页签）

    private var subscriptionsSubpage: some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    controller.showingSubscriptions = false
                } label: {
                    Label("返回", systemImage: "chevron.left")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.plain)
                Spacer()
                Text("订阅与节点来源")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
                HStack(spacing: 6) {
                    Button {
                        addingSub.toggle()
                    } label: {
                        Label("添加", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(TiziPalette.slateBlue)
                    .controlSize(.mini)

                    HeaderIconButton(
                        systemName: "doc.badge.plus",
                        help: "导入本地 Clash YAML / JSON",
                        disabled: controller.busy
                    ) {
                        controller.importSubscriptionFile()
                    }

                    HeaderIconButton(
                        systemName: "arrow.triangle.2.circlepath",
                        help: "更新全部 URL 订阅",
                        disabled: controller.busy || controller.subscriptions.filter(\.isRemote).isEmpty
                    ) {
                        controller.updateSubscriptions(id: nil)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)

            Divider().opacity(0.6)

            ScrollView(.vertical) {
                VStack(spacing: 9) {
                    if addingSub {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                TextField("订阅名称（如：农夫山泉 / 备用机场）", text: $subNameDraft)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption)
                                    .frame(width: 210)
                                Toggle("经本地代理拉取", isOn: $subUseProxy)
                                    .toggleStyle(.checkbox)
                                    .font(.caption2)
                                Spacer()
                            }
                            HStack(spacing: 6) {
                                TextField("https://example.com/api/v1/client/subscribe?token=...", text: $subURLDraft)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption)
                                Button("拉取并导入") {
                                    let name = subNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                    let url = subURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                    controller.addSubscription(name: name, url: url, useProxy: subUseProxy) { ok in
                                        if ok {
                                            subNameDraft = ""
                                            subURLDraft = ""
                                            addingSub = false
                                        }
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(TiziPalette.dustyTeal)
                                .controlSize(.small)
                                .disabled(controller.busy || subNameDraft.trimmingCharacters(in: .whitespaces).isEmpty || subURLDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                            }
                        }
                        .padding(10)
                        .lightModernCard(cornerRadius: 10, tint: TiziPalette.dustyTeal)
                    }

                    ForEach(controller.subscriptions) { sub in
                        subscriptionCard(sub)
                    }

                    // 农夫山泉详情卡
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 9) {
                            TintedMiniIcon(systemName: "drop.fill", tint: TiziPalette.warmOchre)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text("农夫山泉")
                                        .font(.caption.weight(.semibold))
                                    Text("\(controller.allNodes.filter { $0.source == "farm" }.count) 个节点")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    if let q = controller.apexQuota, !q.planName.isEmpty {
                                        Text(q.planName)
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                Text(controller.followsApex
                                     ? "经农夫山泉-极速版（127.0.0.1:7890）切换与测速；若有独立 Clash 订阅链接可点右上角「添加」直接脱壳"
                                     : "已导入独立节点运行")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if controller.followsApex && !controller.apexRunning {
                                Button("打开极速版") { controller.openApexApp() }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                            }
                        }
                        if let q = controller.apexQuota, q.total > 0 {
                            quotaProgressRow(used: q.used, remaining: q.remaining, total: q.total, expire: q.expireText)
                        }
                    }
                    .padding(10)
                    .lightModernCard(cornerRadius: 10)

                    // Clash Verge / 本地基线源
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 9) {
                            TintedMiniIcon(systemName: "internaldrive", tint: TiziPalette.slateBlue)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(controller.baselineQuota?.name ?? "本地基线配置")
                                        .font(.caption.weight(.semibold))
                                    Text("\(controller.allNodes.filter { $0.source == "verge" }.count) 个节点")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Text("已持久化在 Application Support/Tizi，独立于 Clash Verge 运行")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if controller.hasVergeConfig {
                                Button("同步 Verge") { controller.syncVerge() }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .disabled(controller.busy)
                            }
                        }
                        if let bq = controller.baselineQuota, bq.total > 0 {
                            quotaProgressRow(used: bq.used, remaining: bq.remaining, total: bq.total, expire: bq.expireText)
                        }
                    }
                    .padding(10)
                    .lightModernCard(cornerRadius: 10)
                }
                .padding(14)
            }
            .scrollIndicators(.automatic)
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private func quotaProgressRow(used: Int64, remaining: Int64, total: Int64, expire: String?) -> some View {
        let frac = total > 0 ? min(1.0, max(0.0, Double(remaining) / Double(total))) : 0
        return HStack(spacing: 8) {
            Text("剩余 \(formatQuotaGB(remaining))")
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(frac < 0.15 ? TiziPalette.mutedRose : TiziPalette.sage)
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.09))
                    Capsule()
                        .fill(frac < 0.15 ? TiziPalette.mutedRose : TiziPalette.slateBlue)
                        .frame(width: max(4, proxy.size.width * frac))
                }
            }
            .frame(height: 5)
            Text("已用 \(formatQuotaGB(used)) / \(formatQuotaGB(total))")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            if let expire {
                Text("到期 \(expire)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func subscriptionCard(_ sub: SubscriptionItem) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                TintedMiniIcon(systemName: sub.isRemote ? "globe" : "doc.text", tint: TiziPalette.dustyTeal)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(sub.name)
                            .font(.caption.weight(.semibold))
                        Text("\(sub.nodeCount) 个节点")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if let expire = sub.userInfo?.expireText {
                            Text("到期 \(expire)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                    if let err = sub.lastError, !err.isEmpty {
                        Text(err)
                            .font(.caption2)
                            .foregroundStyle(TiziPalette.mutedRose)
                            .lineLimit(1)
                    } else if !sub.updatedAt.isEmpty {
                        Text("更新于 \(shortISO(sub.updatedAt))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer()
                if sub.isRemote {
                    HeaderIconButton(systemName: "arrow.clockwise", help: "刷新此订阅", disabled: controller.busy) {
                        controller.updateSubscriptions(id: sub.id)
                    }
                }
                HeaderIconButton(systemName: "trash", tint: TiziPalette.mutedRose, help: "删除此订阅", disabled: controller.busy) {
                    controller.removeSubscription(id: sub.id, name: sub.name)
                }
            }

            if let info = sub.userInfo, info.total > 0 {
                quotaProgressRow(used: info.used, remaining: info.remaining, total: info.total, expire: nil)
            }
        }
        .padding(10)
        .lightModernCard(cornerRadius: 10)
    }

    // MARK: - 5. 系统设置子页

    private var systemSettingsPage: some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    controller.showingSystemSettings = false
                } label: {
                    Label("返回", systemImage: "chevron.left")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.plain)
                Spacer()
                Text("系统设置与特权服务")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
                Color.clear.frame(width: 44)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider().opacity(0.6)

            ScrollView(.vertical) {
                VStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            TintedMiniIcon(systemName: "menubar.rectangle", tint: TiziPalette.slateBlue)
                            Text("菜单栏与启动").font(.caption.weight(.semibold))
                        }
                        HStack {
                            Text("登录 macOS 时自动启动菜单栏").font(.caption)
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { controller.launchAtLogin },
                                set: { controller.setLaunchAtLogin($0) }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                        }
                        Divider().opacity(0.4)
                        HStack {
                            Text("在状态栏图标旁显示实时网速").font(.caption)
                            Spacer()
                            Toggle("", isOn: $controller.showSpeedInMenuBar)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                        }
                    }
                    .padding(10)
                    .lightModernCard(cornerRadius: 11)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            TintedMiniIcon(systemName: "lock.shield", tint: TiziPalette.sage)
                            Text("特权助手与内核").font(.caption.weight(.semibold))
                            Spacer()
                            Text(controller.helper
                                 ? (controller.helperOutdated ? "v\(controller.helperVersion ?? "1") · 可升级 v7" : "v\(controller.helperVersion ?? "7") 正常")
                                 : "未安装")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(controller.helperOutdated ? TiziPalette.warmOchre : (controller.helper ? TiziPalette.sage : .secondary))
                        }
                        Text("v7 核对 TUN 配置版本，按需卸载/恢复虚拟 IPv6 入口并支持条件回滚。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            Button(controller.helper ? (controller.helperOutdated ? "升级至特权助手 v7…" : "重装特权助手…") : "安装特权助手…（免密）") {
                                controller.installOrUpgradeHelper()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(TiziPalette.slateBlue)
                            .controlSize(.small)
                            .disabled(controller.busy)

                            if controller.helper {
                                Button("卸载特权助手…") {
                                    controller.uninstallHelper()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(controller.busy)
                            }
                            Spacer()
                            Button("更新 Geo 数据") {
                                controller.updateGeoDatabase()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!controller.online || controller.busy)
                        }
                    }
                    .padding(10)
                    .lightModernCard(cornerRadius: 11)

                    NetworkCard(controller: controller)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            TintedMiniIcon(systemName: "arrow.uturn.forward.circle", tint: TiziPalette.dustyTeal)
                            Text("系统代理绕过列表（ExceptionsList）").font(.caption.weight(.semibold))
                            Spacer()
                            Button("保存并应用") {
                                let lines = bypassDraft.components(separatedBy: .newlines)
                                controller.saveBypassList(lines)
                                bypassDirty = false
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(TiziPalette.dustyTeal)
                            .controlSize(.mini)
                            .disabled(!bypassDirty || controller.busy)
                        }
                        Text("每行一条本地地址或内网网段，接管系统代理时自动写入 macOS 系统绕过列表。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        TextEditor(text: $bypassDraft)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(height: 92)
                            .scrollContentBackground(.hidden)
                            .padding(5)
                            .background(Color(nsColor: .textBackgroundColor).opacity(0.55), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                            }
                            .onChange(of: bypassDraft) { _, _ in bypassDirty = true }
                    }
                    .padding(10)
                    .lightModernCard(cornerRadius: 11)

                    HStack(spacing: 8) {
                        Button("启动独立内核") { controller.launchCore() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(controller.online || controller.busy)
                        Button("停止梯子的代理服务…") { controller.stopCore() }
                            .buttonStyle(.bordered)
                            .tint(TiziPalette.mutedRose)
                            .controlSize(.small)
                            .disabled(!controller.online || controller.busy)
                        Spacer()
                    }
                    .padding(10)
                    .lightModernCard(cornerRadius: 11)
                }
                .padding(14)
            }
            .scrollIndicators(.automatic)
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    // MARK: - 底部状态栏

    private var footerBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                Circle()
                    .fill(controller.online ? TiziPalette.sage : TiziPalette.mutedRose)
                    .frame(width: 6, height: 6)
                Text(controller.online ? "127.0.0.1:\(String(controller.mixedPort))" : "离线")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if controller.online {
                Text("↓\(formatCompactRate(controller.downRate)) ↑\(formatCompactRate(controller.upRate))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            Text("v2.1")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)

            Spacer()

            Button {
                controller.showingSystemSettings = false
                controller.showingSubscriptions.toggle()
            } label: {
                Label("订阅", systemImage: "square.stack.3d.up")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
            .foregroundStyle(controller.showingSubscriptions ? TiziPalette.slateBlue : .secondary)

            Button {
                controller.showingSubscriptions = false
                controller.showingSystemSettings.toggle()
            } label: {
                Label("设置", systemImage: "gearshape")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
            .foregroundStyle(controller.showingSystemSettings ? TiziPalette.slateBlue : .secondary)

            Button {
                controller.quitMenuBarOnly()
            } label: {
                Label("退出菜单栏", systemImage: "power")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("退出菜单栏界面，但保留后台代理连接不断开")
        }
    }

    private func shortISO(_ iso: String) -> String {
        if iso.count >= 16 {
            let start = iso.index(iso.startIndex, offsetBy: 5)
            let end = iso.index(iso.startIndex, offsetBy: 16)
            return String(iso[start..<end]).replacingOccurrences(of: "T", with: " ")
        }
        return iso
    }
}

// MARK: - 统一节点 + Codex / 反重力综合测速行

private struct UnifiedNodeRow: View {
    let entry: NodeEntry
    let isSelected: Bool
    let delayMs: Int?
    let rankRow: RankRow?
    let onSelect: () -> Void
    let onProbe: () -> Void
    @State private var hovering = false

    private var sourceTag: String {
        if entry.source == "farm" { return "农夫" }
        if entry.source == "verge" { return "Clash Verge" }
        return entry.sourceName
    }

    var body: some View {
        HStack(spacing: 5) {
            // 选中态左侧亮条
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(isSelected ? TiziPalette.slateBlue : Color.clear)
                .frame(width: 3, height: 18)

            // 节点名 + 地区 + 来源微标（点击整行切换）
            Button(action: onSelect) {
                HStack(spacing: 5) {
                    Text(entry.regionBadge)
                        .font(.system(size: 12.5))
                        .frame(width: 17)

                    Text(entry.name)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text(sourceTag)
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(entry.source == "farm" ? TiziPalette.warmOchre : TiziPalette.slateBlue)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            (entry.source == "farm" ? TiziPalette.warmOchre : TiziPalette.slateBlue).opacity(0.11),
                            in: RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                        )
                        .fixedSize()

                    Spacer(minLength: 2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)

            // Codex 列
            metricCell(ms: rankRow?.codexMs, tested: rankRow != nil)
                .frame(width: 48, alignment: .trailing)

            // 反重力列
            metricCell(ms: rankRow?.agyMs, tested: rankRow != nil)
                .frame(width: 48, alignment: .trailing)

            // 综合速度列（双端均值）
            combinedCell
                .frame(width: 50, alignment: .trailing)

            // 延迟 / 极速版列
            if entry.apexVirtual {
                Text("极速版")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(Color.primary.opacity(0.055), in: Capsule())
                    .frame(width: 52, alignment: .trailing)
                    .help("点击行即可通过农夫山泉-极速版切换至该线路")
            } else {
                Button(action: onProbe) {
                    Text(delayText)
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(delayColor)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(delayColor.opacity(0.11), in: Capsule())
                        .fixedSize()
                }
                .buttonStyle(.plain)
                .frame(width: 52, alignment: .trailing)
                .help("点击测试该节点延迟")
            }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 4.5)
        .background(
            isSelected
                ? TiziPalette.slateBlue.opacity(0.10)
                : (hovering ? Color.primary.opacity(0.045) : Color.clear),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(TiziPalette.slateBlue.opacity(0.24), lineWidth: 0.5)
            }
        }
        .help(rankRow?.testedAt.map { "双端实测时间 · " + $0 } ?? "")
        .onHover { hovering = $0 }
    }

    @ViewBuilder
    private func metricCell(ms: Int?, tested: Bool) -> some View {
        if let ms {
            Text(formatCompactSeconds(ms))
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(ms < 20_000 ? TiziPalette.sage : .primary)
        } else if tested {
            Text("未通")
                .font(.system(size: 10))
                .foregroundStyle(TiziPalette.mutedRose.opacity(0.85))
        } else {
            Text("—")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder
    private var combinedCell: some View {
        if let combined = rankRow?.combinedMs {
            Text(formatCompactSeconds(combined))
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(TiziPalette.sage)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(TiziPalette.sage.opacity(0.12), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        } else if rankRow?.hasAnyPass == true {
            Text("单端")
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(TiziPalette.warmOchre)
        } else if rankRow != nil {
            Text("失败")
                .font(.system(size: 9.5))
                .foregroundStyle(TiziPalette.mutedRose.opacity(0.8))
        } else {
            Text("—")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
    }

    private var delayText: String {
        guard let delayMs else { return "测速" }
        return delayMs > 0 ? "\(delayMs)ms" : "超时"
    }

    private var delayColor: Color {
        guard let delayMs else { return .secondary }
        if delayMs < 0 { return TiziPalette.mutedRose }
        return TiziPalette.latencyColor(delayMs)
    }
}

// MARK: - 高密度连接行

private struct ConnectionRowView: View {
    let item: ConnectionItem
    let historical: Bool
    let onClose: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: item.isDirect ? "arrow.right.circle.fill" : "globe.americas.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(item.isDirect ? TiziPalette.sage : TiziPalette.slateBlue)
                .frame(width: 14)

            VStack(alignment: .leading, spacing: 1) {
                Text(item.displayHost)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 5) {
                    if !item.process.isEmpty {
                        Text(item.process)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 0.5)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                    }
                    Text(item.ruleSummary)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text((historical ? String(item.start.dropFirst(11).prefix(8)) + " · " : "") + item.pathSummary)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(item.download == 0 ? TiziPalette.warmOchre : Color.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(item.primaryChain)
                .font(.caption2.weight(.medium))
                .foregroundStyle(item.isDirect ? TiziPalette.sage : TiziPalette.mutedIndigo)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 86, alignment: .trailing)

            Text(formatBytes(item.download + item.upload))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 56, alignment: .trailing)

            Button(action: onClose) {
                Image(systemName: "xmark.circle")
                    .font(.caption2)
                    .foregroundStyle(hovering ? TiziPalette.mutedRose : Color.secondary.opacity(0.35))
            }
            .buttonStyle(.plain)
            .help("断开此连接")
            .disabled(historical).opacity(historical ? 0 : 1)
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 4.5)
        .help(item.detail)
        .background(hovering ? Color.primary.opacity(0.05) : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .onHover { hovering = $0 }
    }
}
