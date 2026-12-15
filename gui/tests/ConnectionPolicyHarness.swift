import Foundation

// Disposable configurations only; never reads AppPaths.live or system proxies.
@main struct ConnectionPolicyHarness {
    static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw LinkError.message(message) }
        print("PASS: " + message)
    }
    static func main() async throws {
        let args = CommandLine.arguments
        let paths = AppPaths(root: URL(fileURLWithPath: args[1]))
        let original = try Data(contentsOf: paths.config)
        let engine = Engine(paths: paths, executable: URL(fileURLWithPath: args[2]))
        _ = try engine.start()
        defer { try? engine.stop() }
        let runtime = try JSONSerialization.jsonObject(with: Data(contentsOf: paths.runtimeConfig)) as! [String: Any]
        let source = try JSONSerialization.jsonObject(with: original) as! [String: Any]
        try expect(try Data(contentsOf: paths.config) == original, "已有配置逐字节保留，启动时应用新策略")
        let outbounds = runtime["outbounds"] as! [[String: Any]]
        let before = source["outbounds"] as! [[String: Any]]
        for (index, outbound) in outbounds.enumerated() {
            let type = outbound["type"] as? String
            if type == "urltest" || type == "selector" {
                try expect(outbound["interrupt_exist_connections"] as? Bool == false, "组 \(index + 1) 保留已有连接")
            } else {
                try expect(NSDictionary(dictionary: outbound).isEqual(to: before[index]), "节点字段保持不变")
            }
        }
        try expect(NSDictionary(dictionary: runtime["route"] as! [String: Any]).isEqual(to: source["route"] as! [String: Any]), "路由与最终出站保持不变")
        guard let api = engine.diagnosticAPI() else { throw LinkError.message("缺少诊断接口") }
        try expect(api.groups[3]?["interval_seconds"] == 180 && api.groups[3]?["tolerance_ms"] == 150 && api.groups[3]?["interrupts"] == 0, "记录实际生效的检测间隔、容差和中断开关")
        try expect((try FileManager.default.attributesOfItem(atPath: paths.runtimeConfig.path)[.posixPermissions] as? Int) == 0o600, "运行配置保持私有权限")
        try engine.stop()
        _ = try engine.start()
        try expect(try Data(contentsOf: paths.config) == original, "再次开启不会改写原配置")

        try engine.stop()
        try await testNodes(paths, engine, source, args[3])
        try paths.save(original, to: paths.config)
        _ = try engine.start()
        try engine.stop()

        var cases: [String: Any] = ["outbounds": [
            ["type": "urltest", "interval": "1m30.5s", "idle_timeout": "2m", "tolerance": 80],
            ["type": "urltest", "interval": "10m", "idle_timeout": "20m", "tolerance": 500],
            ["type": "urltest"],
            ["type": "urltest", "interval": "0s", "idle_timeout": "0s", "tolerance": 0],
            ["type": "urltest", "interval": "180000ms", "tolerance": 150]
        ]]
        RuntimeConnectionPolicy.apply(to: &cases)
        let groups = cases["outbounds"] as! [[String: Any]]
        try expect(groups[0]["interval"] as? String == "3m" && groups[0]["idle_timeout"] as? String == "3m", "短空闲超时随检测间隔调整，避免新配置无效")
        try expect(groups[1]["interval"] as? String == "10m" && groups[1]["tolerance"] as? Int == 500, "保留更保守的原有间隔与容差")
        try expect(groups[2]["interval"] == nil && groups[2]["tolerance"] as? Int == 150 && groups[3]["interval"] as? String == "3m" && groups[3]["idle_timeout"] as? String == "0s", "正确处理缺省及零值的引擎默认设置")
        let once = NSDictionary(dictionary: cases)
        RuntimeConnectionPolicy.apply(to: &cases)
        try expect(once.isEqual(to: cases), "策略重复应用不会改变结果")
        try expect(RuntimeConnectionPolicy.seconds("1h2m3.5s") == 3723.5 && RuntimeConnectionPolicy.seconds("+180000ms") == 180 && RuntimeConnectionPolicy.seconds("junk30s") == nil && RuntimeConnectionPolicy.seconds("999999999999999999999999999h") == nil, "完整解析复合时长，拒绝无效或溢出的字段")
    }

    @MainActor static func testNodes(_ paths: AppPaths, _ engine: Engine, _ source: [String: Any], _ port: String) async throws {
        var fixture = source
        var outbounds = source["outbounds"] as! [[String: Any]]
        let group = "出站 选择 #1"
        outbounds[3]["tag"] = group
        outbounds[3]["outbounds"] = ["auto", "direct"]
        outbounds.append(["type": "direct", "tag": "direct"])
        outbounds.append(["type": "socks", "tag": "unrelated", "server": "127.0.0.1", "server_port": 9])
        fixture["outbounds"] = outbounds
        fixture["route"] = ["final": group]
        let data = try JSONSerialization.data(withJSONObject: fixture)
        try paths.save(data, to: paths.config)
        let config = try engine.start()
        defer { try? engine.stop() }
        guard let catalog = config.catalog, let api = engine.diagnosticAPI() else { throw LinkError.message("缺少节点组") }
        try expect(catalog.automatic && catalog.nodes.map(\.tag) == ["a", "b"], "自动组只列出可达的具体代理节点，排除直连与无关节点")
        let diagnostics = Diagnostics(paths: paths)
        var observed: NodeSnapshot?
        await diagnostics.setConnection(port: config.port, api: api) { observed = $0 }
        for _ in 0..<40 {
            if observed?.current != nil { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try expect(observed?.target == "auto" && observed?.current == "a", "首页读到嵌套自动组的实际节点")
        let pid = engine.ownedPID()
        func route() throws -> String {
            try command("/usr/bin/curl", ["-q", "--noproxy", "", "--proxy", "http://127.0.0.1:\(config.port)",
                "-fsS", "--max-time", "4", "http://127.0.0.1:\(port)/which"]).output
        }
        try expect(try route() == "a", "新请求经由自动组首选节点")
        let fixed = try await diagnostics.switchNode(api: api, catalog: catalog, target: "b")
        try expect(fixed.current == "b" && fixed.target == "b" && engine.ownedPID() == pid, "特殊字符组名在线固定节点，无需重启")
        try expect(try route() == "b", "真实新请求经由手选的较慢节点")
        do {
            _ = try await diagnostics.switchNode(api: api, catalog: catalog, target: "direct")
            throw LinkError.message("不应允许固定到直连")
        } catch is URLError {}
        try expect(try route() == "b", "拒绝越界选择后仍沿用原节点")
        try catalog.save(catalog.nodes[1], in: paths)
        try expect((try FileManager.default.attributesOfItem(atPath: paths.nodePreference.path)[.posixPermissions] as? Int) == 0o600, "节点偏好文件仅当前用户可读")
        await diagnostics.setConnection(port: nil, api: nil)
        try engine.stop()
        _ = try engine.start()
        guard let next = engine.diagnosticAPI(), let target = catalog.savedTarget(in: paths) else { throw LinkError.message("丢失固定选择") }
        try await diagnostics.restoreSelection(api: next, catalog: catalog, target: target)
        try expect(try route() == "b", "重启后保持手动选择")
        await diagnostics.setConnection(port: config.port, api: next)
        let auto = try await diagnostics.switchNode(api: next, catalog: catalog, target: catalog.defaultTarget)
        try expect(auto.target == "auto" && auto.current == "a", "在线恢复原自动组并解析当前节点")
        try expect(try route() == "a", "恢复自动后新请求重新使用首选节点")
        try catalog.save(nil, in: paths)
        try expect(catalog.savedTarget(in: paths) == "auto", "恢复自动会持久保存")
        await diagnostics.setConnection(port: nil, api: nil)
        try engine.stop()
        try expect(try Data(contentsOf: paths.config) == data, "切换从未改写原配置")
        try catalog.save(catalog.nodes[1], in: paths)
        fixture["route"] = ["final": "auto"]
        try paths.save(JSONSerialization.data(withJSONObject: fixture), to: paths.config)
        let changed = try engine.start()
        guard let changedCatalog = changed.catalog, let changedAPI = engine.diagnosticAPI() else { throw LinkError.message("缺少独立自动组") }
        try expect(changedCatalog.savedTarget(in: paths) == nil, "更换配置后不会按旧编号固定")
        await diagnostics.setConnection(port: config.port, api: changedAPI)
        _ = try await diagnostics.switchNode(api: changedAPI, catalog: changedCatalog, target: "b")
        try expect(try route() == "b", "独立自动组也可在线固定节点")
        await diagnostics.setConnection(port: nil, api: nil)
    }
}
