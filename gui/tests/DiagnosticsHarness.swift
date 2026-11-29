import Foundation
import Darwin

@main struct DiagnosticsHarness {
    static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw LinkError.message(message) }
        print("PASS: " + message)
    }
    static func main() async throws {
        let args = CommandLine.arguments
        let root = URL(fileURLWithPath: args[1])
        let paths = AppPaths(root: root)
        try paths.prepare()
        let store = DiagnosticStore(paths: paths, limitScale: 512)
        for index in 0..<1500 {
            await store.append(DiagnosticRecord(kind: index % 3 == 0 ? .engineError : index % 3 == 1 ? .traffic : .operation, status: .timeout, numbers: ["count": Int64(index), "private.example.invalid": 42]))
        }
        try await store.markIncident()
        for _ in 0..<100 { await store.append(DiagnosticRecord(kind: .traffic, numbers: ["down": 1])) }
        let files = try FileManager.default.contentsOfDirectory(at: paths.logs, includingPropertiesForKeys: [.fileSizeKey])
        let total = try files.reduce(0) { try $0 + ($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        try expect(total <= 50 * 512, "日志洪峰与故障快照总容量有界")
        let report = try await store.report()
        try expect(!String(decoding: report, as: UTF8.self).contains("private.example.invalid"), "未知字段在落盘前和导出时被丢弃")
        let object = try JSONSerialization.jsonObject(with: report) as! [String: Any]
        try expect(!(object["incidents"] as! [Any]).isEmpty, "卡顿现场立即落盘且可导出")
        try expect((try FileManager.default.attributesOfItem(atPath: files[0].path)[.posixPermissions] as? Int) == 0o600, "诊断文件仅当前用户可读")
        let old = paths.logs.appendingPathComponent("engine-4.jsonl")
        try Data().write(to: old)
        try FileManager.default.setAttributes([.creationDate: Date().addingTimeInterval(-8 * 86400)], ofItemAtPath: old.path)
        let fresh = DiagnosticStore(paths: paths, limitScale: 512)
        await fresh.append(DiagnosticRecord(kind: .operation))
        try expect(!FileManager.default.fileExists(atPath: old.path), "超过七天的旧分片清理")
        let protected = root.appendingPathComponent("network-backup.plist")
        try Data("keep-recovery-record".utf8).write(to: protected)
        let blocked = paths.logs.appendingPathComponent("app-0.jsonl")
        try FileManager.default.removeItem(at: blocked)
        try FileManager.default.createSymbolicLink(at: blocked, withDestinationURL: protected)
        let wrote = await fresh.append(DiagnosticRecord(kind: .operation))
        try expect(!wrote && (try String(contentsOf: protected, encoding: .utf8)) == "keep-recovery-record", "日志写入失败及符号链接不会影响恢复记录")

        let historyPaths = AppPaths(root: root.appendingPathComponent("version-history"))
        try historyPaths.prepare()
        try FileManager.default.createDirectory(at: historyPaths.logs, withIntermediateDirectories: true)
        let legacySession = UUID().uuidString
        let legacy: [String: Any] = ["at": ISO8601DateFormatter().string(from: Date()), "session": legacySession, "kind": "appStarted", "numbers": [:]]
        try (JSONSerialization.data(withJSONObject: legacy) + Data([10])).write(to: historyPaths.logs.appendingPathComponent("app-0.jsonl"))
        let previousStore = DiagnosticStore(paths: historyPaths, build: 9)
        await previousStore.append(DiagnosticRecord(kind: .appStarted))
        let currentStore = DiagnosticStore(paths: historyPaths, build: 10)
        await currentStore.append(DiagnosticRecord(kind: .appStarted, numbers: ["build": 999]))
        let history = try JSONSerialization.jsonObject(with: await currentStore.report()) as! [String: Any]
        let historyEvents = history["recent"] as! [[String: Any]]
        try expect(historyEvents.count == 3 && historyEvents.contains { ($0["numbers"] as? [String: Int])?["build"] == 9 }, "升级后保留旧会话的版本归属")
        try expect(historyEvents.contains { $0["session"] as? String == legacySession && ($0["numbers"] as? [String: Int])?["build"] == nil }, "旧版无版本号记录保持未知，不冒充新版本")
        try expect(historyEvents.contains { $0["session"] as? String == history["currentSession"] as? String && ($0["numbers"] as? [String: Int])?["build"] == 10 }, "导出会话与当前构建明确标记，覆盖调用方伪造的构建号")

        let targetPort = Int(args[2])!, proxyPort = Int(args[3])!
        func endpoint(_ path: String) -> ProbeEndpoint { ProbeEndpoint(target: .test, url: URL(string: "http://127.0.0.1:\(targetPort)\(path)")!, expectedStatus: 204) }
        let direct = await NetworkProbe(endpoint: endpoint("/ok"), path: .direct, port: 9).run()
        try expect(direct.status == .ok, "直连检测显式绕过代理")
        let proxied = await NetworkProbe(endpoint: ProbeEndpoint(target: .test, url: URL(string: "http://probe.example.invalid/ok")!, expectedStatus: 204), path: .proxy, port: proxyPort).run()
        try expect(proxied.status == .ok, "代理检测确实经由指定代理，而非直连")
        let oversized = await NetworkProbe(endpoint: endpoint("/large"), path: .direct, port: 9).run()
        try expect(oversized.status == .oversized, "响应体超过限额主动停止")
        let redirected = await NetworkProbe(endpoint: endpoint("/redirect"), path: .direct, port: 9).run()
        try expect(redirected.status == .http, "不跟随重定向访问其他地址")
        let task = Task { await NetworkProbe(endpoint: endpoint("/slow"), path: .direct, port: 9).run() }
        try await Task.sleep(nanoseconds: 150_000_000)
        let started = Date(); task.cancel()
        let cancelled = await task.value
        try expect(cancelled.status == .cancelled && Date().timeIntervalSince(started) < 2, "取消检测立即取消网络请求")
        let bad = DiagnosticRecord(kind: .probe, status: .timeout, path: .proxy)
        try expect(DiagnosticConclusion.evaluate([direct, bad]) == .proxy, "只归因到代理路径，不断言中转服务器故障")
        let delayedDirect = await NetworkProbe(endpoint: endpoint("/slow"), path: .direct, port: 9).run()
        try expect(delayedDirect.status == .ok && DiagnosticConclusion.evaluate([delayedDirect, proxied]) == .slow, "请求成功但耗时较长时提示响应慢")
        try expect(DiagnosticConclusion.evaluate([delayedDirect, bad]) == .proxy, "慢响应不会掩盖代理连接失败")
        try expect(DiagnosticRecord.classify("dns: exchange failed: connection reset by peer") == .reset && DiagnosticRecord.stage("dns: exchange failed: connection reset by peer") == .dns, "DNS 阶段与连接重置原因分开记录")
        try expect(DiagnosticRecord.classify("dns: exchange failed: context canceled") == .cancelled, "取消的 DNS 请求不归为未明 DNS 故障")

        let enginePaths = AppPaths(root: root.appendingPathComponent("引擎与日志 隔离测试"))
        let engine = Engine(paths: enginePaths, executable: URL(fileURLWithPath: args[4]))
        let enginePort = Int(args[5])!
        let original: [String: Any] = [
            "log": ["level": "info"],
            "inbounds": [["type": "mixed", "listen": "127.0.0.1", "listen_port": enginePort]],
            "outbounds": [
                ["type": "socks", "tag": "PRIVATE-NODE-TAG", "server": "127.0.0.1", "server_port": 9],
                ["type": "urltest", "tag": "PRIVATE-GROUP-TAG", "outbounds": ["PRIVATE-NODE-TAG"], "url": "http://127.0.0.1:\(targetPort)/ok", "interval": "30s", "tolerance": 80, "interrupt_exist_connections": true],
                ["type": "selector", "tag": "PRIVATE-SELECTOR-TAG", "outbounds": ["PRIVATE-GROUP-TAG"], "interrupt_exist_connections": true]
            ],
            "route": ["final": "PRIVATE-SELECTOR-TAG"]
        ]
        let originalData = try JSONSerialization.data(withJSONObject: original)
        try enginePaths.save(originalData, to: enginePaths.config)
        _ = try engine.start()
        defer { try? engine.stop() }
        try expect(try Data(contentsOf: enginePaths.config) == originalData, "诊断运行配置不改原始节点配置")
        guard let api = engine.diagnosticAPI() else { throw LinkError.message("诊断 API 缺失") }
        let unauthenticated = try command("/usr/bin/curl", ["-q", "--noproxy", "*", "-s", "-o", "/dev/null", "-w", "%{http_code}", "http://127.0.0.1:\(api.port)/proxies"])
        try expect(unauthenticated.output == "401", "本机诊断接口拒绝无认证访问")
        let diagnostics = Diagnostics(paths: enginePaths)
        await diagnostics.begin(automatic: false)
        await diagnostics.setConnection(port: enginePort, api: api)
        try await Task.sleep(nanoseconds: 500_000_000)
        for _ in 0..<5 {
            _ = try command("/usr/bin/curl", ["-q", "--noproxy", "", "--proxy", "http://127.0.0.1:\(enginePort)", "--max-time", "2", "-s", "http://PRIVATE-BROWSING.example.invalid/"])
        }
        try await Task.sleep(nanoseconds: 5_500_000_000)
        func trafficCount(_ data: Data) throws -> Int {
            let report = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            return (report["recent"] as! [[String: Any]]).filter { $0["kind"] as? String == "traffic" }.count
        }
        let beforeSleep = try trafficCount(await diagnostics.store.report())
        await diagnostics.setSleeping(true)
        await diagnostics.setSleeping(true)
        try await Task.sleep(nanoseconds: 5_500_000_000)
        try expect(try trafficCount(await diagnostics.store.report()) == beforeSleep, "休眠期间暂停流量采样")
        await diagnostics.setSleeping(false)
        try await Task.sleep(nanoseconds: 5_500_000_000)
        try expect(try trafficCount(await diagnostics.store.report()) == beforeSleep, "唤醒首轮重新建立基线，不把跨休眠累计量当作网速")
        await diagnostics.setConnection(port: nil, api: nil)
        let exported = try await diagnostics.store.report()
        let text = String(decoding: exported, as: UTF8.self)
        let exportedObject = try JSONSerialization.jsonObject(with: exported) as! [String: Any]
        let events = exportedObject["recent"] as! [[String: Any]]
        let gaps = events.filter { $0["kind"] as? String == "captureGap" }
        try expect(gaps.filter { $0["gapReason"] as? String == "sleep" }.count == 1 && gaps.filter { $0["gapReason"] as? String == "wake" }.count == 1 && gaps.contains { $0["gapReason"] as? String == "engineConnection" }, "休眠、唤醒和引擎连接分别标记，重复休眠通知不重复计数")
        let settings = events.filter { $0["kind"] as? String == "configuration" }.compactMap { $0["numbers"] as? [String: Int] }
        try expect(settings.count == 2 && settings.allSatisfy { $0["interrupts"] == 0 } && settings.contains { $0["interval_seconds"] == 180 && $0["tolerance_ms"] == 150 }, "脱敏报告记录实际生效的连接保持策略")
        try expect(text.contains("engineError"), "真实引擎错误流采集并聚合")
        try expect(!text.contains("PRIVATE-") && !text.contains(api.secret) && !text.contains("127.0.0.1"), "真实错误报告不泄露节点、分组、网址、地址与令牌")
        try expect(engine.isRunning(), "停止采集不会停止代理引擎")
        try expect(!FileManager.default.fileExists(atPath: enginePaths.log.path), "不再产生无上限原始引擎日志")
        try engine.stop()
    }
}
