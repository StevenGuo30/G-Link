import Foundation

enum DiagnosticKind: String, Codable {
    case appStarted, state, operation, configuration, network, nodeSelection, traffic, engineError, probe, incident, captureGap
}
enum DiagnosticStatus: String, Codable {
    case ok, unavailable, cancelled, timeout, dns, refused, reset, tls, other, oversized, http, unknown
    case on, off, recovery, connecting, disconnecting, imported, failed, wifi, wired, offline, changed
}
enum ProbePath: String, Codable { case direct, proxy }
enum ProbeTarget: String, Codable { case apple, gstatic, cloudflare, test }
enum DiagnosticStage: String, Codable { case dns, connection, tls, transfer, unknown }
enum DiagnosticGapReason: String, Codable { case sleep, wake, engineConnection, poll, logStream }

// Deliberately no arbitrary message, address, tag, path, URL or configuration field.
struct DiagnosticRecord: Codable {
    var at = Date()
    var session = UUID()
    var kind: DiagnosticKind
    var status: DiagnosticStatus?
    var path: ProbePath?
    var target: ProbeTarget?
    var stage: DiagnosticStage?
    var gapReason: DiagnosticGapReason?
    var numbers: [String: Int64] = [:]

    static let numberKeys: Set<String> = ["node", "previous", "group", "active", "count", "down", "up", "connections", "duration_ms", "connection_ms", "local_dns_ms", "tls_ms", "first_byte_ms", "http_status", "bytes", "interval_seconds", "tolerance_ms", "interrupts", "dropped", "build"]
    var sanitized: DiagnosticRecord {
        var copy = self
        copy.numbers = numbers.filter { Self.numberKeys.contains($0.key) }
        return copy
    }
    static func classify(_ raw: String) -> DiagnosticStatus {
        let value = raw.lowercased()
        if value.contains("timeout") || value.contains("deadline exceeded") { return .timeout }
        if value.contains("refused") { return .refused }
        if value.contains("reset") || value.contains("broken pipe") || value.contains("unexpected eof") { return .reset }
        if value.contains("tls") || value.contains("certificate") { return .tls }
        if value.contains("cancel") { return .cancelled }
        // Keep the failure cause distinct from the DNS stage of an operation.
        if value.contains("dns") || value.contains("resolve") { return .dns }
        return .other
    }
    static func stage(_ raw: String) -> DiagnosticStage {
        let value = raw.lowercased()
        if value.contains("dns:") || value.contains("dns exchange") { return .dns }
        if value.contains("handshake") || value.contains("certificate") { return .tls }
        if value.contains("dial tcp") || value.contains("dial udp") { return .connection }
        if value.contains("read tcp") || value.contains("write tcp") || value.contains("upload closed") || value.contains("download closed") { return .transfer }
        return .unknown
    }
}

actor DiagnosticStore {
    let directory: URL
    private let session = UUID()
    private let build: Int64
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let limitScale: Int
    private var pendingUntil: Date?
    private var lastPrune = Date.distantPast
    private(set) var available = true
    private var dropped = 0
    private let fm = FileManager.default

    init(paths: AppPaths, limitScale: Int = 1_048_576, build: Int64 = Int64(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0) {
        directory = paths.logs; self.limitScale = limitScale
        self.build = max(0, build)
        encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.sortedKeys]
        decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
    }
    private func file(_ stem: String, _ index: Int) -> URL { directory.appendingPathComponent("\(stem)-\(index).jsonl") }
    private func prepare() throws {
        if fm.fileExists(atPath: directory.path) {
            let attributes = try fm.attributesOfItem(atPath: directory.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw LinkError.message("日志目录不可用。") }
        } else {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }
    private func size(_ url: URL) throws -> Int {
        guard fm.fileExists(atPath: url.path) else { return 0 }
        let attributes = try fm.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw LinkError.message("日志文件不可用。") }
        return (attributes[.size] as? NSNumber)?.intValue ?? 0
    }
    private func rotate(_ stem: String, count: Int) throws {
        let last = file(stem, count - 1)
        if fm.fileExists(atPath: last.path) { _ = try size(last); try fm.removeItem(at: last) }
        for index in stride(from: count - 2, through: 0, by: -1) {
            let source = file(stem, index)
            if fm.fileExists(atPath: source.path) { _ = try size(source); try fm.moveItem(at: source, to: file(stem, index + 1)) }
        }
    }
    private func write(_ data: Data, to url: URL) throws {
        _ = try size(url)
        if !fm.fileExists(atPath: url.path) {
            guard fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw LinkError.message("日志暂时无法写入。") }
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd(); try handle.write(contentsOf: data)
    }
    private func prune(now: Date) throws {
        guard now.timeIntervalSince(lastPrune) > 60 else { return }
        for (stem, count) in [("app", 5), ("engine", 5), ("samples", 5), ("incident", 3)] {
            for index in 0..<count {
                let url = file(stem, index)
                if !fm.fileExists(atPath: url.path) { continue }
                _ = try size(url)
                let attributes = try fm.attributesOfItem(atPath: url.path)
                let created = attributes[.creationDate] as? Date ?? .distantPast
                if now.timeIntervalSince(created) > 7 * 86400 { try fm.removeItem(at: url) }
            }
        }
        lastPrune = now
    }
    @discardableResult func append(_ value: DiagnosticRecord) -> Bool {
        do {
            try prepare(); try prune(now: value.at)
            var record = value.sanitized; record.session = session
            record.numbers["build"] = build
            let data = try encoder.encode(record) + Data([10])
            guard data.count <= 4096 else { dropped += 1; return false }
            let stem: String, cap: Int
            switch record.kind {
            case .engineError: stem = "engine"; cap = 4 * limitScale
            case .probe, .traffic: stem = "samples"; cap = limitScale
            default: stem = "app"; cap = 2 * limitScale
            }
            let current = file(stem, 0)
            let created = (try? fm.attributesOfItem(atPath: current.path)[.creationDate]) as? Date
            if try size(current) + data.count > cap || created.map({ value.at.timeIntervalSince($0) > 86400 }) == true {
                try rotate(stem, count: 5)
            }
            guard data.count <= cap else { dropped += 1; return false }
            try write(data, to: current)
            if let until = pendingUntil, value.at <= until {
                let incident = file("incident", 0)
                if try size(incident) + data.count <= 5 * limitScale { try write(data, to: incident) }
            } else { pendingUntil = nil }
            available = true
            return true
        } catch { available = false; dropped += 1; return false }
    }
    private func records(stems: [(String, Int)], since: Date, byteLimit: Int) throws -> [DiagnosticRecord] {
        var result: [DiagnosticRecord] = []
        var used = 0
        for (stem, count) in stems {
            for index in 0..<count {
                let url = file(stem, index)
                guard fm.fileExists(atPath: url.path) else { continue }
                let length = try size(url)
                guard length <= 5 * limitScale else { continue }
                let data = try Data(contentsOf: url)
                for line in data.split(separator: 10).reversed() {
                    guard line.count <= 4096, let record = try? decoder.decode(DiagnosticRecord.self, from: Data(line)), record.at >= since, record.at <= Date().addingTimeInterval(5) else { continue }
                    // Re-encode typed records; never copy edited raw logs into reports.
                    let safe = record.sanitized
                    let length = try encoder.encode(safe).count
                    guard used + length < byteLimit else { return result.sorted { $0.at < $1.at } }
                    result.append(safe); used += length
                }
            }
        }
        return result.sorted { $0.at < $1.at }
    }
    func markIncident() throws {
        if let until = pendingUntil, until > Date() { return }
        try prepare(); try prune(now: Date())
        let recent = try records(stems: [("app", 5), ("engine", 5), ("samples", 5)], since: Date().addingTimeInterval(-600), byteLimit: 4 * limitScale)
        try rotate("incident", count: 3)
        for record in recent { try write(try encoder.encode(record) + Data([10]), to: file("incident", 0)) }
        pendingUntil = Date().addingTimeInterval(120)
        guard append(DiagnosticRecord(kind: .incident, status: .ok)) else { throw LinkError.message("暂时无法保存现场，请检查磁盘空间。") }
    }
    func report() throws -> Data {
        try prepare(); try prune(now: Date())
        let incidents = try records(stems: [("incident", 3)], since: Date().addingTimeInterval(-7 * 86400), byteLimit: 4 * 1_048_576)
        let recent = try records(stems: [("app", 5), ("engine", 5), ("samples", 5)], since: Date().addingTimeInterval(-86400), byteLimit: 4 * 1_048_576)
        struct Report: Encodable {
            let schema = 2
            let created: Date
            let appVersion: String
            let currentSession: UUID
            let notes = "仅含本机诊断统计与节点代号，不含服务器地址、配置、凭据或浏览网址。appVersion 是导出时版本，历史记录按 session 和 build 区分；旧记录缺少 build，0 表示未知。incidents 与 recent 可能重复，应先去重。测试站正常不代表视频 CDN 正常；零流量不等于卡顿。节点变化为观察时间，非精确切换时间；active 表示默认出站链，不保证每个请求都走该链。connection_ms 包含连接及握手，不能拆解为中转各段延迟；local_dns_ms 仅记录直连本机解析。引擎错误是分类计数，时间为汇总时间，dns 不代表已确定根因。GUI 未运行时不采集。"
            let collectionAvailable: Bool
            let droppedRecords: Int
            let collectingAfterIncident: Bool
            let incidents: [DiagnosticRecord]
            let recent: [DiagnosticRecord]
        }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let data = try encoder.encode(Report(created: Date(), appVersion: version.filter { "0123456789.".contains($0) }, currentSession: session, collectionAvailable: available, droppedRecords: dropped, collectingAfterIncident: pendingUntil.map { $0 > Date() } ?? false, incidents: incidents, recent: recent))
        guard data.count <= 10 * 1_048_576 else { throw LinkError.message("报告超过大小限制，请稍后重试。") }
        return data
    }
}
