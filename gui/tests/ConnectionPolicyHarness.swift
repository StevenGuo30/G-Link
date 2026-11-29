import Foundation

// Disposable configurations only; never reads AppPaths.live or system proxies.
@main struct ConnectionPolicyHarness {
    static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw LinkError.message(message) }
        print("PASS: " + message)
    }
    static func main() throws {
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
}
