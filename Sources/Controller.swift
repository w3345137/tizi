import AppKit
import ServiceManagement
import SwiftUI
import SystemConfiguration
import UniformTypeIdentifiers

@MainActor
final class Controller: NSObject, ObservableObject, NSPopoverDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let mihomo = MihomoClient(socketPath: MihomoClient.defaultSocketPath)

    private let engineQueue = DispatchQueue(label: "tizi.engine", qos: .userInitiated)
    private let probeQueue = DispatchQueue(label: "tizi.probe", qos: .utility, attributes: .concurrent)

    // Core runtime state
    @Published var prefs = Preferences()
    @Published var allNodes: [NodeEntry] = []
    @Published var subscriptions: [SubscriptionItem] = []
    @Published var farmTop: [String] = []
    @Published var followsApex = false
    @Published var apexRunning = false
    @Published var apexQuota: QuotaInfo? = nil
    @Published var baselineQuota: QuotaInfo? = nil
    @Published var hasVergeConfig = false
    @Published var busy = false
    @Published var online = false
    @Published var active = false
    @Published var helper = false
    @Published var helperVersion: String? = nil
    @Published var helperOutdated = false
    @Published var liveMode = "rule"
    @Published var liveTun = false
    @Published var tunSocketPath: String? = nil
    @Published var mixedPort = 17897
    @Published var coreVersion = ""
    @Published var currentRuntimeNode = ""
    @Published var openaiNow = "当前节点"
    @Published var googleNow = "当前节点"
    @Published var usingTizi = false
    @Published var defaultBypass: [String] = []

    // Latency & AI Ranking state
    @Published var delays: [String: Int] = [:]          // runtimeName -> ms (-1 means failed)
    @Published var probingDelays = false
    @Published var testingAI = false
    @Published var rankProgress: RankProgress? = nil
    @Published var rankRows: [RankRow] = []
    @Published var farmSummary = "等待测速"
    @Published var lastRankTime = ""

    // Traffic & Connections state
    @Published var upRate: Int64 = 0
    @Published var downRate: Int64 = 0
    @Published var uploadTotal: Int64 = 0
    @Published var downloadTotal: Int64 = 0
    @Published var connections: [ConnectionItem] = []

    // UI & Settings state
    @Published var selectedSection: DashboardSection = .overview
    @Published var showingSystemSettings = false
    @Published var showingSubscriptions = false
    @Published var toast: ToastMessage? = nil
    @Published var launchAtLogin = false
    @Published var showSpeedInMenuBar: Bool {
        didSet {
            UserDefaults.standard.set(showSpeedInMenuBar, forKey: "Tizi.showSpeedInMenuBar")
            updateStatusItemAppearance()
        }
    }
    @Published var panelShown = false

    private var popover: NSPopover?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var cancelTrafficStream: (() -> Void)?
    private var proxyStore: SCDynamicStore?
    private var proxyRunLoopSource: CFRunLoopSource?
    @Published var health: JSONObject = [:]
    @Published var checkingHealth = false
    @Published var diagnosisSeconds = 0
    @Published var recentWeChat: [ConnectionItem] = []
    private var adaptiveTimer: Timer?
    private var nextCheck: DispatchWorkItem?
    private var checkID = UUID()
    private var wakeObserver: NSObjectProtocol?
    private var diagnosisEnd: Date?
    private var samplePending = false
    private var connectionTimer: Timer?
    private var rankProgressTimer: Timer?
    private var toastWorkItem: DispatchWorkItem?
    private var lastMenuBarSpeedUpdate = Date.distantPast

    override init() {
        self.showSpeedInMenuBar = UserDefaults.standard.bool(forKey: "Tizi.showSpeedInMenuBar")
        super.init()
    }

    func start() {
        item.menu = nil
        item.button?.target = self
        item.button?.action = #selector(togglePanel(_:))
        item.button?.sendAction(on: [.leftMouseUp])
        refreshLaunchAtLoginState()
        refreshSystemProxyFlag()
        installDynamicStoreObserver()
        adaptiveTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.liveTun, self.liveMode == "rule", !self.checkingHealth,
                      !self.busy, self.health["policy"] as? String != "dual" else { return }
                self.scheduleHealth()
            }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.scheduleHealth(delay: 3) }
        }
        updateStatusItemAppearance()

        executeEngine(CommandLine.arguments.contains("--attach-only") ? "status" : "start") { [weak self] result in
            guard let self else { return }
            self.receive(result)
            self.startTrafficStreaming()
            self.scheduleHealth()
            if let warning = result["warning"] as? String { self.showToast(warning, kind: .warning) }
            if self.online && !CommandLine.arguments.contains("--attach-only") {
                self.probeAllDelays(silent: true)
            }
        }
    }

    // MARK: - Native System Proxy Observation (Zero Polling)

    private func installDynamicStoreObserver() {
        var context = SCDynamicStoreContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: SCDynamicStoreCallBack = { _, _, info in
            guard let info else { return }
            let controller = Unmanaged<Controller>.fromOpaque(info).takeUnretainedValue()
            DispatchQueue.main.async {
                controller.refreshSystemProxyFlag()
                controller.scheduleHealth(delay: 2)
            }
        }
        guard let store = SCDynamicStoreCreate(nil, "local.bin.tizi.watch" as CFString, callback, &context) else { return }
        let keys = [
            "State:/Network/Global/Proxies",
            "State:/Network/Global/IPv4",
            "State:/Network/Global/IPv6",
        ] as CFArray
        let patterns = ["State:/Network/Interface/en[0-9]+/IPv[46]", "State:/Network/Interface/en[0-9]+/Link"] as CFArray
        SCDynamicStoreSetNotificationKeys(store, keys, patterns)
        if let source = SCDynamicStoreCreateRunLoopSource(nil, store, 0) {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            self.proxyStore = store
            self.proxyRunLoopSource = source
        }
    }

    func scheduleHealth(delay: TimeInterval = 0.2) {
        nextCheck?.cancel()
        let id = UUID()
        checkID = id
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.checkID == id else { return }
            if self.busy { self.scheduleHealth(delay: 2); return }
            self.checkingHealth = true
            self.executeEngine("health") { [weak self] snapshot in
                guard let self, self.checkID == id else { return }
                self.checkingHealth = false
                self.health = snapshot
                if let observed = snapshot["tun"] as? Bool, observed != self.liveTun { self.refreshFullStatus() }
                guard !self.busy, self.liveTun, !self.usingTizi, self.liveMode == "rule",
                      self.helperVersion == "7", let policy = snapshot["policy"] as? String, ["auto", "ipv4"].contains(policy),
                      snapshot["pending"] as? Bool == false, snapshot["consistency"] as? String == "双端一致",
                      snapshot["v4_entry"] as? Bool == true,
                      (snapshot["v6_entry"] as? Bool) == ((snapshot["ipv6_entry"] as? Bool) ?? true),
                      snapshot["needs_update"] as? Bool == true else { return }
                self.setDNSPolicy(policy, background: true)
            }
        }
        nextCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func setDNSPolicy(_ policy: String, background: Bool = false) {
        runEngineMutation("dns-policy", ["key": health["key"] as? String ?? "", "policy":policy, "background":background],
                          successToast: "DNS 策略已核对") { [weak self] in
            // Refresh without triggering a second write in this cycle.
            guard let self else { return }
            let id = self.checkID
            self.executeEngine("health") { [weak self] result in
                if self?.checkID == id { self?.health = result }
            }
        }
    }

    func repairConfiguration() {
        runEngineMutation("repair", [:], successToast: "配置已重新应用并核对") { [weak self] in self?.scheduleHealth() }
    }

    func toggleDiagnosis() {
        if diagnosisSeconds > 0 {
            diagnosisSeconds = 0
            diagnosisEnd = nil
        } else {
            recentWeChat = []
            diagnosisEnd = Date().addingTimeInterval(90)
            diagnosisSeconds = 90
            selectedSection = .connections
        }
        updateConnectionPolling()
    }

    private func recordWeChat(_ items: [ConnectionItem]) {
        guard diagnosisSeconds > 0 else { return }
        var history = recentWeChat
        for item in items where item.isWeChat {
            if let index = history.firstIndex(where: { $0.id == item.id }) {
                history[index] = item
            } else { history.insert(item, at: 0) }
        }
        recentWeChat = Array(history.sorted { $0.start > $1.start }.prefix(150))
    }

    func refreshSystemProxyFlag() {
        let port = mixedPort > 0 ? mixedPort : 17897
        let systemProxy = SCDynamicStoreCopyProxies(nil) as? JSONObject
        let isTaking = ["HTTP", "HTTPS", "SOCKS"].contains { (kind: String) -> Bool in
            let enabled = systemProxy?[kind + "Enable"] as? Int
            let proxyPort = systemProxy?[kind + "Port"] as? Int
            let host = systemProxy?[kind + "Proxy"] as? String ?? ""
            return enabled == 1 && proxyPort == port && ["127.0.0.1", "localhost", "::1"].contains(host)
        }
        if usingTizi != isTaking {
            usingTizi = isTaking
        }
        updateStatusItemAppearance()
    }

    // MARK: - Traffic Stream & On-Demand Connection Sampling

    @Published private(set) var connectionError: String?
    private var observedCore: MihomoClient {
        liveTun ? MihomoClient(socketPath: tunSocketPath ?? MihomoClient.defaultTunSocketPath) : mihomo
    }

    private func startTrafficStreaming() {
        cancelTrafficStream?()
        let client = observedCore
        cancelTrafficStream = client.startTrafficStream { [weak self] up, down in
            DispatchQueue.main.async {
                guard let self, self.observedCore.socketPath == client.socketPath else { return }
                self.upRate = up
                self.downRate = down
                if self.showSpeedInMenuBar {
                    let now = Date()
                    if now.timeIntervalSince(self.lastMenuBarSpeedUpdate) >= 1.0 {
                        self.lastMenuBarSpeedUpdate = now
                        self.updateStatusItemAppearance()
                    }
                }
            }
        }
    }

    func updateConnectionPolling() {
        connectionTimer?.invalidate()
        connectionTimer = nil
        guard online, diagnosisSeconds > 0 || (panelShown && (selectedSection == .connections || selectedSection == .overview)) else { return }
        refreshConnectionsOnce()
        connectionTimer = Timer.scheduledTimer(withTimeInterval: diagnosisSeconds > 0 ? 0.5 : 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                if let self, let end = self.diagnosisEnd {
                    let seconds = Int(ceil(end.timeIntervalSinceNow))
                    if seconds <= 0 { self.toggleDiagnosis(); return }
                    if self.diagnosisSeconds != seconds { self.diagnosisSeconds = seconds }
                }
                self?.refreshConnectionsOnce()
            }
        }
    }

    func refreshConnectionsOnce() {
        guard online, !samplePending else { return }
        samplePending = true
        let client = observedCore
        probeQueue.async { [weak self] in
            let snap: (uploadTotal: Int64, downloadTotal: Int64, connections: [ConnectionItem])
            do {
                snap = try client.fetchConnections()
            } catch {
                DispatchQueue.main.async {
                    self?.samplePending = false
                guard let self, self.observedCore.socketPath == client.socketPath else { return }
                    self.connectionError = error.localizedDescription
                }
                return
            }
            DispatchQueue.main.async {
                self?.samplePending = false
                guard let self, self.observedCore.socketPath == client.socketPath else { return }
                self.connectionError = nil
                self.uploadTotal = snap.uploadTotal
                self.downloadTotal = snap.downloadTotal
                self.connections = snap.connections
                self.recordWeChat(snap.connections)
            }
        }
    }

    func closeConnection(id: String) {
        let client = observedCore
        probeQueue.async { [weak self] in
            do {
                try client.closeConnection(id: id)
                DispatchQueue.main.async {
                    self?.connections.removeAll { $0.id == id }
                    self?.showToast("已断开该连接", kind: .info)
                }
            } catch {
                DispatchQueue.main.async {
                    self?.showToast("断开失败：\(error.localizedDescription)", kind: .error)
                }
            }
        }
    }

    func closeAllConnections() {
        let client = observedCore
        probeQueue.async { [weak self] in
            do {
                try client.closeAllConnections()
                DispatchQueue.main.async {
                    self?.connections = []
                    self?.showToast("已断开全部活跃连接", kind: .success)
                }
            } catch {
                DispatchQueue.main.async {
                    self?.showToast("操作失败：\(error.localizedDescription)", kind: .error)
                }
            }
        }
    }

    // MARK: - Status Item Appearance

    func updateStatusItemAppearance() {
        guard let button = item.button else { return }
        let symbolName: String
        if !online {
            symbolName = "network.slash"
        } else if liveTun {
            symbolName = "shield.lefthalf.filled"
        } else if usingTizi {
            symbolName = "point.3.connected.trianglepath.dotted"
        } else {
            symbolName = "network"
        }
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "梯子")
        img?.isTemplate = true
        button.image = img
        button.imagePosition = showSpeedInMenuBar && online ? .imageLeading : .imageOnly
        if showSpeedInMenuBar && online {
            let text = " ↓\(formatCompactRate(downRate)) ↑\(formatCompactRate(upRate))"
            let attr = NSAttributedString(
                string: text,
                attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)]
            )
            button.attributedTitle = attr
        } else {
            button.title = ""
        }
        let modeText = liveMode == "direct" ? "直连" : (liveMode == "global" ? "全局" : "规则")
        let entryText = liveTun ? "TUN" : (usingTizi ? "系统代理" : "旁路")
        button.toolTip = online
            ? "梯子 · \(entryText) · \(modeText) · \(displayCurrentNodeName)"
            : "梯子 · 内核离线"
    }

    var displayCurrentNodeName: String {
        if currentRuntimeNode == "农夫 · 跟随极速版当前线路",
           prefs.source == "farm",
           !prefs.node.isEmpty,
           prefs.node != "跟随极速版当前线路" {
            return "农夫 · \(prefs.node)"
        }
        if !currentRuntimeNode.isEmpty {
            if let entry = allNodes.first(where: { $0.runtimeName == currentRuntimeNode }) {
                return entry.name
            }
            return currentRuntimeNode
        }
        return prefs.node.isEmpty ? "未选择节点" : prefs.node
    }

    var routableNodes: [NodeEntry] {
        allNodes.filter { !$0.apexVirtual }
    }

    func isNodeSelected(_ entry: NodeEntry) -> Bool {
        if entry.apexVirtual {
            return currentRuntimeNode == "农夫 · 跟随极速版当前线路"
                && prefs.source == "farm"
                && prefs.node == entry.name
        }
        return entry.runtimeName == currentRuntimeNode
    }

    var currentNodeEntry: NodeEntry? {
        if currentRuntimeNode == "农夫 · 跟随极速版当前线路",
           prefs.source == "farm",
           let e = allNodes.first(where: { $0.source == "farm" && $0.name == prefs.node }) {
            return e
        }
        if let e = allNodes.first(where: { $0.runtimeName == currentRuntimeNode }) { return e }
        return allNodes.first(where: { $0.name == prefs.node && $0.source == prefs.source })
    }

    // MARK: - Popover Lifecycle

    @objc func togglePanel(_ sender: Any?) {
        if let popover, popover.isShown { closePanel() } else { showPanel() }
    }

    private func showPanel() {
        guard let button = item.button else { return }
        closePanel()
        refreshSystemProxyFlag()
        refreshFullStatus()
        if Date().timeIntervalSince1970 - Double(health["sampled"] as? Int ?? 0) > 60 { scheduleHealth() }

        let hosting = NSHostingController(rootView: DashboardView(controller: self))
        hosting.sizingOptions = [.preferredContentSize]
        let fitting = hosting.sizeThatFits(in: NSSize(width: 546, height: 900))
        let targetSize = NSSize(width: 546, height: max(460, fitting.height))

        let popover = NSPopover()
        popover.behavior = .applicationDefined
        popover.animates = false
        popover.delegate = self
        popover.contentViewController = hosting
        popover.contentSize = targetSize

        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        clampPopoverToVisibleScreen(popover: popover, anchorButton: button)
        DispatchQueue.main.async { [weak self, weak popover, weak button] in
            guard let self, let popover, popover.isShown, let button else { return }
            self.clampPopoverToVisibleScreen(popover: popover, anchorButton: button)
        }
        popover.contentViewController?.view.window?.makeKey()

        self.popover = popover
        self.panelShown = true
        button.highlight(true)
        installMonitors()
        updateConnectionPolling()
    }

    private func clampPopoverToVisibleScreen(popover: NSPopover, anchorButton: NSStatusBarButton) {
        guard let popWindow = popover.contentViewController?.view.window else { return }
        let screen = anchorButton.window?.screen ?? popWindow.screen ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        var frame = popWindow.frame
        let margin: CGFloat = 10
        if frame.maxX > visible.maxX - margin {
            frame.origin.x = visible.maxX - margin - frame.width
        }
        if frame.minX < visible.minX + margin {
            frame.origin.x = visible.minX + margin
        }
        if frame.minY < visible.minY + margin {
            frame.origin.y = visible.minY + margin
        }
        if frame.origin != popWindow.frame.origin {
            popWindow.setFrameOrigin(frame.origin)
        }
    }

    func closePanel() {
        if let popover, popover.isShown { popover.performClose(nil) }
        removeMonitors()
        item.button?.highlight(false)
        popover = nil
        panelShown = false
        updateConnectionPolling()
    }

    func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover, closed === popover else { return }
        removeMonitors()
        item.button?.highlight(false)
        popover = nil
        panelShown = false
        updateConnectionPolling()
    }

    private func installMonitors() {
        removeMonitors()
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            DispatchQueue.main.async { self?.closePanel() }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self, self.popover?.isShown == true else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 {
                    self.closePanel()
                    return nil
                }
                return event
            }
            let panelWindow = self.popover?.contentViewController?.view.window
            if let window = event.window {
                // Allow clicks inside panel, status button, or nested child popovers/sheets/open panels
                if window === panelWindow || window === self.item.button?.window || window.parent === panelWindow || window.isSheet || window is NSOpenPanel {
                    return event
                }
                if String(describing: type(of: window)).contains("Popover") {
                    return event
                }
                self.closePanel()
            }
            return event
        }
        resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Do not close if a file picker sheet is open
                if NSApp.modalWindow != nil { return }
                self.closePanel()
            }
        }
    }

    private func removeMonitors() {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor); self.globalMonitor = nil }
        if let localMonitor { NSEvent.removeMonitor(localMonitor); self.localMonitor = nil }
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver); self.resignObserver = nil }
    }

    // MARK: - Toast Notifications (Replaces Blocking NSAlert)

    func showToast(_ text: String, kind: ToastMessage.Kind = .info, duration: TimeInterval = 3.5) {
        toastWorkItem?.cancel()
        toast = ToastMessage(text: text, kind: kind)
        let item = DispatchWorkItem { [weak self] in
            self?.toast = nil
        }
        toastWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: item)
    }

    func dismissToast() {
        toastWorkItem?.cancel()
        toast = nil
    }

    // MARK: - Runtime state and policy selection

    func refreshFullStatus() {
        guard !busy else { return }
        executeEngine("status") { [weak self] result in
            self?.receive(result)
        }
    }

    func setMode(_ mode: String) {
        guard online, ["direct", "rule", "global"].contains(mode) else { return }
        runEngineMutation("choose", ["value": mode], successToast: "已切至\(modeTitle(mode))模式")
    }

    private func modeTitle(_ mode: String) -> String {
        switch mode {
        case "direct": return "直连"
        case "global": return "全局"
        default: return "规则"
        }
    }

    /// Millisecond hot-switch for default node or AI policy groups (OpenAI / Google).

    func selectNode(_ entry: NodeEntry, for target: PolicyTarget = .defaultPolicy) {
        guard online else {
            showToast("请先启动独立内核", kind: .warning)
            return
        }
        // Special case: named Apex node via local 7890 needs apex-select
        if entry.apexVirtual || (entry.source == "farm" && followsApex && entry.name != "跟随极速版当前线路") {
            let running = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.nfsqapp.clients.apex").isEmpty
            apexRunning = running
            if !running {
                showToast("请先打开「农夫山泉-极速版」后再切换农夫节点（可点额度条右侧「打开极速版」）", kind: .warning, duration: 4.5)
                return
            }
            var next = prefs
            guard target == .defaultPolicy else {
                showToast("共享极速版只能切换默认出口。独立节点可用于 AI 策略。", kind: .warning)
                return
            }
            next.source = "farm"
            next.node = entry.name
            next.tun = liveTun
            runEngineMutation("apply", next.toDictionary(), successToast: "已切换至农夫 · \(entry.name)")
            return
        }

        runEngineMutation("choose", ["group": target.rawValue, "value": entry.runtimeName],
                          successToast: "\(target.shortTitle)已切至 \(entry.name)")
    }

    func assignPolicyOption(_ optionName: String, for target: PolicyTarget) {
        guard online, target != .defaultPolicy else { return }
        runEngineMutation("choose", ["group": target.rawValue, "value": optionName],
                          successToast: "\(target.shortTitle)已设为 \(optionName)")
    }

    // MARK: - Free Millisecond Delay Probing (Mihomo Native)

    func probeSingleDelay(_ runtimeName: String) {
        guard online else { return }
        let client = mihomo
        probeQueue.async { [weak self] in
            let ms = client.measureDelay(proxyName: runtimeName, timeoutMs: 5000)
            DispatchQueue.main.async {
                guard let self else { return }
                self.delays[runtimeName] = ms ?? -1
                if let ms {
                    self.showToast("\(runtimeName) 延迟 \(ms) ms", kind: .success, duration: 2.0)
                } else {
                    self.showToast("\(runtimeName) 测速超时", kind: .warning, duration: 2.5)
                }
            }
        }
    }

    func probeAllDelays(silent: Bool = false) {
        guard online, !probingDelays else { return }
        var targets = routableNodes.map(\.runtimeName)
        if followsApex && apexRunning {
            let bridge = "农夫 · 跟随极速版当前线路"
            if !targets.contains(bridge) { targets.append(bridge) }
        }
        guard !targets.isEmpty else { return }
        probingDelays = true
        let client = mihomo

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let group = DispatchGroup()
            let sem = DispatchSemaphore(value: 8)
            let lock = NSLock()
            var measured: [String: Int] = [:]

            for name in targets {
                group.enter()
                sem.wait()
                DispatchQueue.global(qos: .utility).async {
                    let ms = client.measureDelay(proxyName: name, timeoutMs: 4500) ?? -1
                    lock.lock()
                    measured[name] = ms
                    lock.unlock()
                    sem.signal()
                    group.leave()
                }
            }
            group.wait()

            DispatchQueue.main.async {
                guard let self else { return }
                for (k, v) in measured { self.delays[k] = v }
                self.probingDelays = false
                if !silent {
                    let okCount = measured.values.filter { $0 > 0 }.count
                    self.showToast("常规测速完成：\(okCount)/\(targets.count) 个节点连通", kind: .success, duration: 2.5)
                }
            }
        }
    }

    // MARK: - AI Dual-End Ranking (Codex + Antigravity) with Live Progress

    func startAIRanking(onlyFastestTopN: Int? = nil, resume: Bool = true, nonFarmOnly: Bool = true) {
        guard !busy, !testingAI else { return }
        testingAI = true
        startRankProgressPolling()

        if let topN = onlyFastestTopN {
            // Pick fastest reachable non-farm (Clash Verge / subscription) nodes from free latency probes
            let pool = nonFarmOnly ? routableNodes.filter { $0.source != "farm" } : routableNodes
            let sorted = pool.sorted { a, b in
                let da = delays[a.runtimeName] ?? Int.max
                let db = delays[b.runtimeName] ?? Int.max
                let va = da > 0 ? da : Int.max
                let vb = db > 0 ? db : Int.max
                return va < vb
            }
            let names = Array(sorted.prefix(topN)).map(\.runtimeName)
            guard !names.isEmpty else {
                testingAI = false
                stopRankProgressPolling()
                showToast("暂无可直接测速的常规节点", kind: .warning)
                return
            }
            runEngineMutation("rank-targets", ["names": names, "resume": resume], successToast: "AI 双端实测已完成") { [weak self] in
                self?.testingAI = false
                self?.stopRankProgressPolling()
            }
        } else {
            runEngineMutation("rank-all", ["resume": resume], successToast: "全量 AI 双端实测已完成") { [weak self] in
                self?.testingAI = false
                self?.stopRankProgressPolling()
            }
        }
    }

    func startApexRanking(resume: Bool = true, sharedSwitch: Bool = false) {
        guard !busy, !testingAI else { return }
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.nfsqapp.clients.apex").isEmpty
        apexRunning = running
        if followsApex && !running {
            showToast("请先打开「农夫山泉-极速版」窗口后再执行农夫全量 AI 实测", kind: .warning, duration: 4.5)
            return
        }
        testingAI = true
        startRankProgressPolling()
        runEngineMutation("rank", ["resume": resume, "shared_switch": sharedSwitch], successToast: "农夫山泉 AI 双端实测已完成") { [weak self] in
            self?.testingAI = false
            self?.stopRankProgressPolling()
        }
    }

    func openApexApp() {
        let appURL = URL(fileURLWithPath: "/Applications/农夫山泉-极速版.app")
        guard FileManager.default.fileExists(atPath: appURL.path) else {
            showToast("未找到 /Applications/农夫山泉-极速版.app", kind: .warning)
            return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) { [weak self] _, err in
            DispatchQueue.main.async {
                if let err {
                    self?.showToast("启动极速版失败：\(err.localizedDescription)", kind: .error)
                } else {
                    self?.apexRunning = true
                    self?.showToast("已启动农夫山泉-极速版，稍后可点刷新同步最新额度", kind: .success)
                }
            }
        }
    }

    private func startRankProgressPolling() {
        stopRankProgressPolling()
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let rankProg = support.appendingPathComponent("Tizi/rank-progress.json")
        let apexProg = support.appendingPathComponent("Tizi/apex-progress.json")

        rankProgressTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let path = FileManager.default.fileExists(atPath: rankProg.path) ? rankProg : apexProg
                guard let data = try? Data(contentsOf: path),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? JSONObject,
                      let total = obj["total"] as? Int else { return }
                let completed = obj["completed"] as? Int ?? (obj["results"] as? [JSONObject])?.count ?? 0
                let current = obj["current"] as? String
                self.rankProgress = RankProgress(total: total, completed: completed, current: current)
            }
        }
    }

    private func stopRankProgressPolling() {
        rankProgressTimer?.invalidate()
        rankProgressTimer = nil
        rankProgress = nil
    }

    // MARK: - Subscriptions, Rules, System Proxy, TUN, Helper

    func addSubscription(name: String, url: String, useProxy: Bool, completion: @escaping (Bool) -> Void) {
        runEngineMutation("sub-add", ["name": name, "url": url, "use_proxy": useProxy], successToast: "订阅「\(name)」已添加并加载") {
            completion(self.toast?.kind != .error)
        }
    }

    func updateSubscriptions(id: String? = nil) {
        let payload: JSONObject = id.map { ["id": $0] } ?? [:]
        runEngineMutation("sub-update", payload, successToast: id == nil ? "全部订阅已更新" : "订阅已更新")
    }

    func removeSubscription(id: String, name: String) {
        runEngineMutation("sub-remove", ["id": id], successToast: "已移除订阅「\(name)」")
    }

    func importSubscriptionFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["yaml", "yml", "json"].compactMap { UTType(filenameExtension: $0) }
        panel.prompt = "导入配置"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let defaultName = url.deletingPathExtension().lastPathComponent
        runEngineMutation("sub-import-file", ["name": defaultName, "file": url.path], successToast: "已导入本地配置「\(defaultName)」")
    }

    func syncVerge() {
        runEngineMutation("sync", [:], successToast: "已从 Clash Verge 同步基线节点与规则")
    }

    func applyRules(_ rulesText: String, policy: String, completion: ((String?) -> Void)? = nil) {
        var next = prefs
        next.rulePolicy = policy
        next.rules = rulesText
        next.tun = liveTun
        guard !busy else { return }
        busy = true
        executeEngine("apply", next.toDictionary()) { [weak self] result in
            guard let self else { return }
            self.busy = false
            if let err = result["failure"] as? String {
                self.showToast(err, kind: .error, duration: 5.0)
                completion?(err)
            } else {
                self.receive(result)
                self.scheduleHealth()
                self.showToast("分流规则已校验并热生效", kind: .success)
                completion?(nil)
            }
        }
    }

    func saveBypassList(_ list: [String]) {
        let cleaned = list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        prefs.bypass = cleaned
        executeEngine("save-settings", ["bypass": cleaned]) { [weak self] res in
            guard let self else { return }
            if let error = res["failure"] as? String {
                self.showToast(error, kind: .error)
                return
            }
            self.receive(res)
            if self.usingTizi {
                // Re-apply system proxy with updated bypass list seamlessly
                self.runEngineMutation("take", [:], successToast: "绕过列表已保存并更新到系统代理")
            } else {
                self.showToast("绕过列表已保存", kind: .success)
            }
        }
    }

    var captureMode: String {
        if liveTun && usingTizi { return "both" }
        if liveTun { return "tun" }
        return usingTizi ? "system" : "off"
    }

    func setCaptureMode(_ mode: String) {
        guard ["off", "system", "tun"].contains(mode), mode != captureMode else { return }
        runEngineMutation("capture", ["mode": mode], successToast: "接管方式已更新") { [weak self] in
            self?.refreshFullStatus()
        }
    }

    func installOrUpgradeHelper() {
        runEngineMutation("install-helper", [:], successToast: "特权助手 v6 已就绪")
    }

    func uninstallHelper() {
        runEngineMutation("uninstall-helper", [:], successToast: "已卸载特权助手")
    }

    func launchCore() {
        runEngineMutation("start", [:], successToast: "独立内核已启动") { [weak self] in
            self?.startTrafficStreaming()
        }
    }

    func stopCore() {
        runEngineMutation("stop", [:], successToast: "已停止代理服务并释放入口")
    }

    func updateGeoDatabase() {
        guard online, !busy else { return }
        runEngineMutation("geo", [:], successToast: liveTun ? "双端 Geo 文件已更新并核对" : "本地 Geo 文件已更新") { [weak self] in
            self?.scheduleHealth()
        }
    }

    func refreshLaunchAtLoginState() {
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLaunchAtLoginState()
            showToast(launchAtLogin ? "已开启登录时自动启动" : "已关闭登录自启", kind: .success)
        } catch {
            refreshLaunchAtLoginState()
            showToast("开机自启设置失败：\(error.localizedDescription)", kind: .warning, duration: 4.5)
        }
    }

    func quitMenuBarOnly() {
        cancelTrafficStream?()
        NSApp.terminate(nil)
    }

    // MARK: - Engine Subprocess Runner

    func executeEngine(_ command: String, _ input: JSONObject = [:], done: @escaping (JSONObject) -> Void) {
        let data = (try? JSONSerialization.data(withJSONObject: input)) ?? Data()
        let scriptPath = Bundle.main.url(forResource: "engine", withExtension: "rb")!.path
        let worker = command.hasPrefix("rank") ? probeQueue : engineQueue
        worker.async {
            let process = Process()
            let output = Pipe()
            let stdin = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ruby")
            process.arguments = [scriptPath, command]
            process.standardOutput = output
            process.standardInput = stdin
            let result: JSONObject
            do {
                try process.run()
                try stdin.fileHandleForWriting.write(contentsOf: data)
                try stdin.fileHandleForWriting.close()
                let bytes = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                result = (try? JSONSerialization.jsonObject(with: bytes) as? JSONObject) ?? ["failure": "引擎返回格式异常。"]
            } catch {
                result = ["failure": error.localizedDescription]
            }
            DispatchQueue.main.async { done(result) }
        }
    }

    private func runEngineMutation(
        _ command: String,
        _ input: JSONObject,
        successToast: String? = nil,
        after: (() -> Void)? = nil
    ) {
        guard !busy else { return }
        let background = command.hasPrefix("rank") && !followsApex
        if !background { busy = true }
        executeEngine(command, input) { [weak self] result in
            guard let self else { return }
            if !background { self.busy = false }
            if let error = result["failure"] as? String {
                self.refreshFullStatus()
                self.showToast(error, kind: .error, duration: 5.0)
            } else {
                if background { self.refreshFullStatus() } else { self.receive(result) }
                if ["capture","install-helper","apply","start","stop","choose","sync"].contains(command) { self.scheduleHealth() }
                if let warn = (result["rankWarning"] as? String) ?? (result["warning"] as? String), !warn.isEmpty {
                    self.showToast(warn, kind: .warning, duration: 5.0)
                } else if let successToast {
                    self.showToast(successToast, kind: .success, duration: 2.5)
                }
            }
            after?()
        }
    }

    func receive(_ result: JSONObject) {
        if let message = result["failure"] as? String {
            online = false
            showToast(message, kind: .error, duration: 5.0)
            updateStatusItemAppearance()
            return
        }

        let wasOnline = online
        online = result["online"] as? Bool ?? false
        if !online { diagnosisSeconds = 0; diagnosisEnd = nil; connections = [] }
        if online != wasOnline { updateConnectionPolling() }
        active = result["active"] as? Bool ?? false
        helper = result["helper"] as? Bool ?? false
        helperVersion = result["helper_version"] as? String
        helperOutdated = result["helper_outdated"] as? Bool ?? false
        liveMode = result["mode"] as? String ?? "rule"
        let previousCore = observedCore.socketPath
        liveTun = result["tun"] as? Bool ?? false
        tunSocketPath = result["tun_socket"] as? String
        if observedCore.socketPath != previousCore {
            connections = []
            uploadTotal = 0
            downloadTotal = 0
            connectionError = nil
            startTrafficStreaming()
            updateConnectionPolling()
        }
        if let port = result["port"] as? Int, port > 0 { mixedPort = port }
        if let cv = result["core_version"] as? String, !cv.isEmpty { coreVersion = cv }
        if let cn = result["current_node"] as? String { currentRuntimeNode = cn }
        if let on = result["openai_now"] as? String { openaiNow = on }
        if let gn = result["google_now"] as? String { googleNow = gn }
        followsApex = result["follows_apex"] as? Bool ?? false
        apexRunning = result["apex_running"] as? Bool ?? !NSRunningApplication.runningApplications(withBundleIdentifier: "com.nfsqapp.clients.apex").isEmpty
        apexQuota = QuotaInfo.parse(result["apex_quota"] as? JSONObject)
        baselineQuota = QuotaInfo.parse(result["baseline_quota"] as? JSONObject)
        hasVergeConfig = result["has_verge_config"] as? Bool ?? false
        if let db = result["default_bypass"] as? [String] { defaultBypass = db }

        if let rawNodes = result["all_nodes"] as? [JSONObject] {
            allNodes = rawNodes.compactMap { NodeEntry.parse($0) }
        }
        if let rawSubs = result["subscriptions"] as? [JSONObject] {
            subscriptions = rawSubs.compactMap { SubscriptionItem.parse($0) }
        }
        farmTop = result["farm"] as? [String] ?? []

        if let dict = result["settings"] as? JSONObject,
           let bytes = try? JSONSerialization.data(withJSONObject: dict),
           let saved = try? JSONDecoder().decode(Preferences.self, from: bytes) {
            prefs = saved
        }

        // Parse unified AI ranking rows
        lastRankTime = ""
        var rows: [RankRow] = []
        if let vergeRank = result["vergeRanking"] as? JSONObject {
            if let checked = vergeRank["checked_at"] as? String { lastRankTime = checked }
            if let list = vergeRank["results"] as? [JSONObject] {
                rows.append(contentsOf: list.compactMap { RankRow.parse($0, source: "verge", sourceLabel: "节点池") })
            }
        }
        if let farmRank = result["ranking"] as? JSONObject {
            if let tested = farmRank["tested"] as? Int {
                farmSummary = "已测 \(tested) 条 · 入选 \(farmTop.count) 条"
            } else {
                farmSummary = "农夫极速版 · 等待测速"
            }
            if let checked = farmRank["checked_at"] as? String, lastRankTime.isEmpty { lastRankTime = checked }
            if let list = farmRank["results"] as? [JSONObject] {
                rows.append(contentsOf: list.compactMap { RankRow.parse($0, source: "farm", sourceLabel: "农夫山泉") })
            }
        } else {
            farmSummary = "农夫极速版 · 等待测速"
        }
        rankRows = rows

        refreshSystemProxyFlag()
        updateStatusItemAppearance()
    }

    func rankRow(for entry: NodeEntry) -> RankRow? {
        let source = entry.source == "farm" ? "farm" : "verge"
        let key = source == "farm" ? entry.name : entry.runtimeName
        return rankRows.first { $0.source == source && $0.name == key }
    }
}
