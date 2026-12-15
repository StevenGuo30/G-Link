import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum Page: String, CaseIterable { case connection = "连接", setup = "设置", help = "帮助" }
enum LinkState { case unconfigured, off, busy, on, recovery }

private enum BackdropSession {
    // One selection per process; reopening the window does not change the scene.
    static let city: Int = {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "lastBackdropCity") as? Int
        let next = (0..<4).filter { $0 != previous }.randomElement()!
        defaults.set(next, forKey: "lastBackdropCity")
        return next
    }()
}

@MainActor final class AppModel: ObservableObject {
    @Published var page: Page = .connection
    @Published var state: LinkState = .unconfigured
    @Published var config: ConnectionConfig?
    @Published var message: String?
    @Published var showNodes = false
    @Published var nodeMessage: String?
    @Published private(set) var switchingNode = false
    @Published private(set) var nodeSnapshot: NodeSnapshot?
    @Published private(set) var savedTarget: String?
    private var nodeAPI: EngineAPI?
    @Published var busyText = "正在连接"
    @Published var checkResult: String?
    @Published var checking = false
    @Published var showDiagnostics = false
    @Published var reportMessage: String?
    @Published var reportPreview: String?
    @Published var exportingReport = false
    @Published var recordingIncident = false
    @Published var backgroundDiagnostics = UserDefaults.standard.object(forKey: "backgroundDiagnostics") as? Bool ?? true {
        didSet {
            guard !isPreview else { return }
            UserDefaults.standard.set(backgroundDiagnostics, forKey: "backgroundDiagnostics")
            Task { await diagnostics.setAutomatic(backgroundDiagnostics && state == .on) }
        }
    }
    @Published var setupStep = 1
    let paths: AppPaths
    let engine: Engine
    let network: MacNetwork
    let diagnostics: Diagnostics
    let presetURL: URL?
    let isPreview: Bool
    let animatePreview: Bool
    let backdropCity: Int
    private var timer: Timer?
    private var diagnosticTask: Task<Void, Never>?
    private var diagnosticID = UUID()
    private var refreshID = UUID()
    private var firstRefresh = true
    private var sleepObservers: [NSObjectProtocol] = []
    private var mainWindow: NSWindow?
    private lazy var updates = AppUpdates()
    var busy: Bool { state == .busy || switchingNode }
    var hasConfig: Bool { config != nil }
    var hasPreset: Bool { presetURL != nil }
    var installed: Bool { Bundle.main.bundleURL.deletingLastPathComponent().lastPathComponent == "Applications" }
    var appVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版" }

    init(preview: LinkState? = nil, previewCity: Int = 1, animatePreview: Bool = false, paths: AppPaths = .live) {
        self.animatePreview = animatePreview
        backdropCity = preview == nil ? BackdropSession.city : previewCity
        self.paths = paths
        diagnostics = Diagnostics(paths: paths)
        let binary = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/sing-box")
        engine = Engine(paths: paths, executable: binary); network = MacNetwork(paths: paths)
        let preset = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("连接配置.qinglink")
        presetURL = FileManager.default.fileExists(atPath: preset.path) ? preset : nil
        isPreview = preview != nil
        if let preview {
            state = preview
            if preview != .unconfigured {
                let servers = [ProxyNode(id: 1, tag: "东京 01", protocolName: "Hysteria2"),
                               ProxyNode(id: 2, tag: "新加坡 02", protocolName: "VLESS · Reality"),
                               ProxyNode(id: 3, tag: "洛杉矶 03", protocolName: "VLESS · Reality"),
                               ProxyNode(id: 4, tag: "东京 04", protocolName: "VLESS · Reality"),
                               ProxyNode(id: 5, tag: "新加坡 05", protocolName: "Hysteria2"),
                               ProxyNode(id: 6, tag: "洛杉矶 06", protocolName: "Hysteria2")]
                config = ConnectionConfig(port: 7890, catalog: NodeCatalog(fingerprint: Data(), nodes: servers,
                    selector: "selector", defaultTarget: "auto", automatic: true))
                previewSelection(fixed: false)
            }
            return
        }
        refresh()
        Task { await diagnostics.begin(automatic: backgroundDiagnostics) }
        let center = NSWorkspace.shared.notificationCenter
        sleepObservers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.cancelDiagnosis(); await self?.diagnostics.setSleeping(true) }
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.diagnostics.setSleeping(false); self?.refresh() }
            }
        ]
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }
    func previewSelection(fixed: Bool) {
        guard isPreview else { return }
        nodeSnapshot = NodeSnapshot(final: "selector", proxies: [
            "selector": ["now": fixed ? "新加坡 02" : "auto"], "auto": ["now": "东京 01"],
            "东京 01": ["history": [["delay": 82]]], "新加坡 02": ["history": [["delay": 126]]],
            "洛杉矶 03": [:], "东京 04": ["history": [["delay": 98]]], "新加坡 05": [:], "洛杉矶 06": [:]
        ])
    }

    var showNodeControl: Bool { config?.catalog != nil && (state == .off || state == .on) }
    var nodeTarget: String? {
        guard let catalog = config?.catalog else { return nil }
        if state == .off { return savedTarget ?? catalog.defaultTarget }
        return catalog.selector == nil ? nodeSnapshot?.current : nodeSnapshot?.target
    }
    var currentNode: ProxyNode? {
        let tag = state == .on ? nodeSnapshot?.current : nodeTarget
        return config?.catalog?.nodes.first { $0.tag == tag }
    }
    var isPinned: Bool {
        guard let catalog = config?.catalog, catalog.selector != nil, let target = nodeTarget else { return false }
        return catalog.nodes.contains(where: { $0.tag == target })
    }
    var nodeMode: String {
        guard let catalog = config?.catalog else { return "节点" }
        if isPinned { return "手动固定" }
        if nodeTarget == catalog.defaultTarget { return catalog.defaultTitle }
        return "当前节点"
    }
    var nodeTitle: String {
        if let node = currentNode { return node.tag }
        if state == .off { return "选择节点" }
        if let tag = nodeSnapshot?.current { return tag }
        return nodeSnapshot == nil ? "暂未获取" : "等待节点"
    }
    var canChooseNode: Bool {
        guard !busy, let selector = config?.catalog?.selector else { return false }
        return state == .off || (state == .on && (isPreview || nodeAPI?.final == selector))
    }
    func chooseNode(_ node: ProxyNode?) {
        guard !isPreview, canChooseNode, let catalog = config?.catalog,
              node.map(catalog.nodes.contains) ?? true else { return }
        let target = node?.tag ?? catalog.defaultTarget
        let live = state == .on
        refreshID = UUID()
        switchingNode = true
        nodeMessage = nil
        let paths = paths
        Task {
            defer { switchingNode = false }
            if live {
                cancelDiagnosis()
                checkResult = nil
                do {
                    guard let api = nodeAPI else { throw URLError(.notConnectedToInternet) }
                    nodeSnapshot = try await diagnostics.switchNode(api: api, catalog: catalog, target: target)
                } catch {
                    nodeSnapshot = nil
                    nodeMessage = "未能确认切换，请稍后重试，或关闭连接后重新开启。"
                    showNodes = true
                    return
                }
            }
            do {
                try await Task.detached { try catalog.save(node, in: paths) }.value
                savedTarget = target
                showNodes = false
            } catch {
                nodeMessage = live ? "已切换，但未能保存选择。下次开启前请重新选择。" : "未能保存选择，请检查配置或磁盘空间。"
                showNodes = true
            }
        }
    }

    func refresh() {
        Task { await refreshState() }
    }
    private func refreshState(finishingOperation: Bool = false) async {
        guard (!busy || finishingOperation) && !isPreview else { return }
        let id = UUID(); refreshID = id
        let paths = paths, engine = engine, network = network
        let snapshot = await Task.detached { () -> (ConnectionConfig?, Bool, Bool, Bool, EngineAPI?, String?) in
            let config = (try? Data(contentsOf: paths.config)).flatMap { try? ConnectionConfig.parse($0) }
            let running = engine.isRunning(), backup = network.hasBackup
            return (config, running, backup, config.map { network.systemUses(port: $0.port) } == true, running ? engine.diagnosticAPI() : nil, config?.catalog?.savedTarget(in: paths))
        }.value
        guard refreshID == id && (!busy || finishingOperation) else { return }
        let old = state
        if config?.catalog != snapshot.0?.catalog || nodeAPI != snapshot.4 {
            nodeSnapshot = nil
            nodeMessage = nil
        }
        config = snapshot.0
        nodeAPI = snapshot.4
        savedTarget = snapshot.5
        if snapshot.1 || snapshot.2 { state = snapshot.1 && snapshot.2 && snapshot.3 ? .on : .recovery }
        else { state = config == nil ? .unconfigured : .off }
        if firstRefresh { firstRefresh = false; if config == nil { page = .setup } }
        await diagnostics.setAutomatic(backgroundDiagnostics && state == .on)
        let api = snapshot.4
        await diagnostics.setConnection(port: snapshot.1 ? config?.port : nil, api: api) { [weak self] status in
            guard let self, self.nodeAPI == api, self.state == .on, !self.switchingNode else { return }
            if self.nodeSnapshot != status { self.nodeSnapshot = status }
        }
        if old != state { await diagnostics.record(.state, state == .on ? .on : state == .recovery ? .recovery : .off) }
    }
    func toggle() {
        guard !busy else { return }
        if state == .unconfigured { page = .setup; return }
        if state == .on || state == .recovery { disconnect(); return }
        message = nil; busyText = "正在准备连接"; state = .busy; checkResult = nil
        refreshID = UUID(); cancelDiagnosis()
        let engine = engine, network = network, diagnostics = diagnostics
        Task {
            await diagnostics.record(.operation, .connecting)
            let result = await Task.detached { () -> String? in
                do {
                    let config = try engine.start()
                    if let catalog = config.catalog, let target = catalog.savedTarget(in: engine.paths) {
                        do {
                            guard let api = engine.diagnosticAPI() else { throw URLError(.notConnectedToInternet) }
                            try await diagnostics.restoreSelection(api: api, catalog: catalog, target: target)
                        } catch { throw LinkError.message("无法确认已选节点，请重新选择后再开启。") }
                    }
                    try network.enable(port: config.port)
                    return nil
                } catch {
                    let original = error.localizedDescription
                    if network.hasBackup {
                        do { try network.restore() }
                        catch { return original + "\n请点击“恢复连接”重试。" }
                    }
                    try? engine.stop()
                    return original
                }
            }.value
            message = result
            // SystemConfiguration 通知可能稍后才更新活动网络状态。
            try? await Task.sleep(nanoseconds: 600_000_000)
            await refreshState(finishingOperation: true)
            await diagnostics.record(.operation, result == nil ? .ok : .failed)
            if result == nil && state == .on { diagnose() }
        }
    }
    func disconnect(completion: ((Bool) -> Void)? = nil) {
        guard !busy else { completion?(false); return }
        message = nil; busyText = "正在恢复原网络"; state = .busy
        refreshID = UUID(); cancelDiagnosis()
        let engine = engine, network = network
        Task {
            await diagnostics.record(.operation, .disconnecting)
            await diagnostics.setConnection(port: nil, api: nil)
            let result = await Task.detached { () -> String? in
                do { try network.restore(); try engine.stop(); return nil }
                catch { return error.localizedDescription }
            }.value
            message = result; checkResult = nil; await refreshState(finishingOperation: true)
            await diagnostics.record(.operation, result == nil ? .ok : .failed)
            completion?(result == nil)
        }
    }
    func diagnose() {
        guard !isPreview, !checking, state == .on, let config else { return }
        checking = true; checkResult = nil
        let id = UUID(); diagnosticID = id
        diagnosticTask = Task {
            let result = await diagnostics.check(port: config.port, full: true)
            guard !Task.isCancelled && id == diagnosticID else { return }
            checking = false
            if state == .on { checkResult = result?.rawValue ?? "检测未完成，请稍后重试。" }
        }
    }
    func cancelDiagnosis() { diagnosticID = UUID(); diagnosticTask?.cancel(); diagnosticTask = nil; checking = false }
    func markStutter() {
        guard !isPreview, !recordingIncident else { return }
        recordingIncident = true
        reportMessage = nil
        Task {
            defer { recordingIncident = false }
            do { try await diagnostics.store.markIncident(); reportMessage = "已记录卡顿，可导出报告。" }
            catch { reportMessage = "暂时无法保存现场，请检查磁盘空间。" }
        }
    }
    func previewReport() {
        guard !isPreview else { return }
        Task {
            do {
                let data = try await diagnostics.store.report()
                reportPreview = try await Task.detached {
                    let json = try JSONSerialization.jsonObject(with: data)
                    let text = String(decoding: try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self)
                    return String(text.prefix(16_000)) + (text.count > 16_000 ? "\n（预览已省略其余内容，导出包含完整报告。）" : "")
                }.value
            } catch { reportMessage = "暂时无法读取报告，请检查磁盘空间。" }
        }
    }
    func exportReport() {
        guard !isPreview && !exportingReport else { return }
        exportingReport = true
        Task {
            defer { exportingReport = false }
            do {
                let data = try await diagnostics.store.report()
                let panel = NSSavePanel(); panel.allowedContentTypes = [.json]
                panel.nameFieldStringValue = "G-Link-诊断报告.json"
                panel.message = "保存后可将报告发给维护者。"
                guard panel.runModal() == .OK, let destination = panel.url else { return }
                try await Task.detached {
                    try data.write(to: destination, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
                }.value
                reportMessage = "报告已保存。反馈时请附上卡顿时间和视频网站。"
            } catch { reportMessage = "报告保存失败，请检查磁盘空间和保存位置。" }
        }
    }
    func chooseConfig() {
        guard !busy && !network.hasBackup && !engine.isRunning() else {
            message = "请先关闭连接，再更换配置。"; return
        }
        let panel = NSOpenPanel()
        panel.title = "选择连接配置"; panel.message = "选择收到的连接配置文件。"
        panel.allowedContentTypes = [.json, UTType(filenameExtension: "qinglink") ?? .data]
        panel.allowsMultipleSelection = false; panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url { importConfig(url) }
    }
    func importConfig(_ url: URL) {
        guard !busy && !network.hasBackup && !engine.isRunning() else { message = "请先关闭连接，再导入配置。"; return }
        message = nil; state = .busy; busyText = "正在检查配置"
        refreshID = UUID(); cancelDiagnosis()
        let engine = engine, paths = paths
        Task {
            let result = await Task.detached { () -> String? in
                do {
                    // 校验与落盘必须是同一份内容，避免导入时源文件被改动。
                    let data = try Data(contentsOf: url)
                    _ = try ConnectionConfig.parse(data)
                    try paths.prepare()
                    let staged = paths.root.appendingPathComponent("import-\(UUID().uuidString).json")
                    defer { try? FileManager.default.removeItem(at: staged) }
                    try paths.save(data, to: staged)
                    _ = try engine.validate(staged)
                    try paths.save(data, to: paths.config)
                    return nil
                } catch { return error.localizedDescription }
            }.value
            message = result; await refreshState(finishingOperation: true)
            await diagnostics.record(.operation, result == nil ? .imported : .failed)
            if result == nil { setupStep = 3 }
        }
    }
    func installToApplications() {
        guard !busy, state != .on, !network.hasBackup else { message = "请先关闭连接，再移动应用。"; return }
        do {
            let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
            let destination = directory.appendingPathComponent("G-Link.app")
            if Bundle.main.bundleURL.standardizedFileURL == destination.standardizedFileURL { message = "G-Link已经放在应用程序文件夹。"; return }
            guard !FileManager.default.fileExists(atPath: destination.path) else {
                message = "应用程序文件夹已有G-Link。请先退出旧版本，在 Finder 中替换后打开。"; return
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: Bundle.main.bundleURL, to: destination)
            NSWorkspace.shared.activateFileViewerSelecting([destination])
            message = "已添加到应用程序，下次从那里打开即可。"
        } catch { message = "移动应用失败：" + error.localizedDescription }
    }
    func openGuide() {
        if let url = Bundle.main.url(forResource: "使用指南", withExtension: "html", subdirectory: "docs") { NSWorkspace.shared.open(url) }
    }
    func checkForUpdates() {
        guard !isPreview else { return }
        guard !busy else { message = "请等待当前操作完成，再检查更新。"; return }
        do { try updates.check() }
        catch { message = "暂时无法检查更新，请稍后重试。" }
    }
    func openLogs() { showDiagnostics = true }
    func rememberWindow() {
        DispatchQueue.main.async { [weak self] in
            guard let window = NSApp.windows.first(where: { $0.canBecomeMain && $0.title == "G-Link" }) else { return }
            window.isReleasedWhenClosed = false
            self?.mainWindow = window
        }
    }
    func showWindow() {
        NSApp.activate(ignoringOtherApps: true)
        (mainWindow ?? NSApp.windows.first(where: { $0.canBecomeMain }))?.makeKeyAndOrderFront(nil)
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private var pendingFile: String?
    weak var model: AppModel? {
        didSet {
            if let pendingFile, let model { self.pendingFile = nil; model.importConfig(URL(fileURLWithPath: pendingFile)) }
        }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        if model.busy { model.message = "正在处理网络设置，完成后再退出。"; model.showWindow(); return .terminateCancel }
        if model.network.hasBackup || model.engine.isRunning() {
            model.disconnect { success in
                if !success { model.showWindow() }
                NSApp.reply(toApplicationShouldTerminate: success)
            }
            return .terminateLater
        }
        return .terminateNow
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { model?.showWindow(); return true }
    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        if let file = filenames.first {
            if let model { model.importConfig(URL(fileURLWithPath: file)); model.showWindow() }
            else { pendingFile = file }
        }
    }
}
