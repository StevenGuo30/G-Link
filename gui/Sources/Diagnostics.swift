import Foundation
import Network

struct ProbeEndpoint: Sendable {
    let target: ProbeTarget
    let url: URL
    let expectedStatus: Int
    static let apple = ProbeEndpoint(target: .apple, url: URL(string: "https://www.apple.com/library/test/success.html")!, expectedStatus: 200)
    static let gstatic = ProbeEndpoint(target: .gstatic, url: URL(string: "https://www.gstatic.com/generate_204")!, expectedStatus: 204)
    static let cloudflare = ProbeEndpoint(target: .cloudflare, url: URL(string: "https://cp.cloudflare.com/generate_204")!, expectedStatus: 204)
}

private final class LocalAPIDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

// One ephemeral session per probe: no cookies, cache, redirects, credentials or system proxy inheritance.
final class NetworkProbe: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let endpoint: ProbeEndpoint
    private let path: ProbePath
    private let port: Int
    private let lock = NSLock()
    private var cancelled = false
    private var task: URLSessionDataTask?
    private var session: URLSession?
    private var continuation: CheckedContinuation<DiagnosticRecord, Never>?
    private var bytes = 0
    private var body = Data()
    private var status = 0
    private var forcedStatus: DiagnosticStatus?
    private var metrics: URLSessionTaskMetrics?
    private var started = ProcessInfo.processInfo.systemUptime

    init(endpoint: ProbeEndpoint, path: ProbePath, port: Int) { self.endpoint = endpoint; self.path = path; self.port = port }
    func cancel() {
        lock.lock(); cancelled = true; let running = task; lock.unlock()
        running?.cancel()
    }
    func run() async -> DiagnosticRecord {
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { completion in
                lock.lock()
                if cancelled { lock.unlock(); completion.resume(returning: DiagnosticRecord(kind: .probe, status: .cancelled, path: path, target: endpoint.target)); return }
                continuation = completion
                let config = URLSessionConfiguration.ephemeral
                config.urlCache = nil; config.httpCookieStorage = nil; config.urlCredentialStorage = nil
                config.requestCachePolicy = .reloadIgnoringLocalCacheData
                config.timeoutIntervalForRequest = 6; config.timeoutIntervalForResource = 7
                config.connectionProxyDictionary = path == .proxy ? ["HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": port, "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": port, "SOCKSEnable": 0, "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0, "ExceptionsList": []] : ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0, "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
                let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1
                let session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
                self.session = session
                var request = URLRequest(url: endpoint.url)
                request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                request.setValue("G-Link-Diagnostics/1", forHTTPHeaderField: "User-Agent")
                let task = session.dataTask(with: request)
                self.task = task; started = ProcessInfo.processInfo.systemUptime
                task.resume(); lock.unlock()
            }
        }, onCancel: { self.cancel() })
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if response.expectedContentLength > 16_384 { forcedStatus = .oversized; completionHandler(.cancel) }
        else { completionHandler(.allow) }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        bytes += data.count
        if bytes > 16_384 { forcedStatus = .oversized; dataTask.cancel() }
        else { body.append(data) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) { self.metrics = metrics }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        var result: DiagnosticStatus = .ok
        if let forcedStatus { result = forcedStatus }
        else if let error = error as? URLError {
            switch error.code {
            case .cancelled: result = .cancelled
            case .timedOut: result = .timeout
            case .cannotFindHost, .dnsLookupFailed: result = .dns
            case .cannotConnectToHost: result = .refused
            case .networkConnectionLost: result = .reset
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid: result = .tls
            default: result = .unavailable
            }
        } else if error != nil { result = .other }
        else if status != endpoint.expectedStatus || (endpoint.target == .apple && !String(decoding: body, as: UTF8.self).contains("Success")) { result = .http }
        var values: [String: Int64] = ["duration_ms": Int64((ProcessInfo.processInfo.systemUptime - started) * 1000), "http_status": Int64(status), "bytes": Int64(bytes)]
        if let transaction = metrics?.transactionMetrics.last {
            func interval(_ start: Date?, _ end: Date?) -> Int64? {
                guard let start, let end else { return nil }; return max(0, Int64(end.timeIntervalSince(start) * 1000))
            }
            // Foundation's connectEndDate includes security/other handshakes.
            values["connection_ms"] = interval(transaction.connectStartDate, transaction.connectEndDate)
            if path == .direct { values["local_dns_ms"] = interval(transaction.domainLookupStartDate, transaction.domainLookupEndDate) }
            values["tls_ms"] = interval(transaction.secureConnectionStartDate, transaction.secureConnectionEndDate)
            values["first_byte_ms"] = interval(transaction.fetchStartDate, transaction.responseStartDate)
        }
        lock.lock(); let completion = continuation; continuation = nil; self.task = nil; self.session = nil; lock.unlock()
        session.invalidateAndCancel()
        completion?.resume(returning: DiagnosticRecord(kind: .probe, status: result, path: path, target: endpoint.target, numbers: values))
    }
}

enum DiagnosticConclusion: String {
    case normal = "测试网站可访问。"
    case slow = "测试网站可访问，响应较慢。"
    case proxy = "代理连接异常，可记录问题并导出报告。"
    case network = "直连和代理连接均有异常。"
    case partial = "部分检测异常，建议稍后重试。"
    case unknown = "暂时无法完成检测。"
    static func evaluate(_ records: [DiagnosticRecord]) -> DiagnosticConclusion {
        let direct = records.filter { $0.path == .direct && $0.status != .cancelled }
        let proxy = records.filter { $0.path == .proxy && $0.status != .cancelled }
        guard !direct.isEmpty && !proxy.isEmpty else { return .unknown }
        if records.allSatisfy({ $0.status == .ok }) {
            // This is response time for tiny test requests, not video bandwidth or a ping RTT.
            return records.contains { ($0.numbers["duration_ms"] ?? 0) >= 2000 } ? .slow : .normal
        }
        if direct.contains(where: { $0.status == .ok }) && proxy.allSatisfy({ $0.status != .ok }) { return .proxy }
        if direct.allSatisfy({ $0.status != .ok }) && proxy.allSatisfy({ $0.status != .ok }) { return .network }
        return .partial
    }
}

actor Diagnostics {
    private struct ErrorBucket: Hashable {
        let status: DiagnosticStatus
        let stage: DiagnosticStage
        let node: Int?
    }
    let store: DiagnosticStore
    private var api: EngineAPI?
    private var port: Int?
    private var generation = UUID()
    private var monitorTask: Task<Void, Never>?
    private var logTask: Task<Void, Never>?
    private var automaticTask: Task<Void, Never>?
    private var apiSession: URLSession?
    private var logSession: URLSession?
    private var checking = false
    private var automaticEnabled = true
    private var pathUsable = true
    private var pathCostly = false
    private var asleep = false
    private var pathStatus: DiagnosticStatus?
    private var pathMonitor: NWPathMonitor?
    private var selections: [Int: Int] = [:]
    private var counters: [ErrorBucket: Int64] = [:]
    private var droppedLines: Int64 = 0
    private var previousTraffic: (Int64, Int64)?
    private var previousTrafficTime: TimeInterval?
    private var samplingEpoch = UUID()
    private var activeNode: Int?
    private var selectionRevision = 0
    private var nodeUpdate: (@MainActor @Sendable (NodeSnapshot?) -> Void)?
    private var automaticRound = 0
    private var alternateTarget = false
    private var inFlightProbes: [NetworkProbe] = []
    private var manualCheck = false

    init(paths: AppPaths) { store = DiagnosticStore(paths: paths) }
    func begin(automatic: Bool) async {
        automaticEnabled = automatic
        await store.append(DiagnosticRecord(kind: .appStarted))
        let monitor = NWPathMonitor(); pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let status: DiagnosticStatus = path.status != .satisfied ? .offline : path.usesInterfaceType(.wifi) ? .wifi : path.usesInterfaceType(.wiredEthernet) ? .wired : .changed
            let usable = path.status == .satisfied, costly = path.isExpensive || path.isConstrained
            Task { await self?.networkChanged(status, usable: usable, costly: costly) }
        }
        monitor.start(queue: DispatchQueue(label: "GLink.network-events", qos: .utility))
    }
    private func networkChanged(_ status: DiagnosticStatus, usable: Bool, costly: Bool) async {
        pathUsable = usable; pathCostly = costly
        if (!usable || costly) && !manualCheck { inFlightProbes.forEach { $0.cancel() } }
        if status != pathStatus { pathStatus = status; await store.append(DiagnosticRecord(kind: .network, status: status)) }
    }
    func setAutomatic(_ enabled: Bool) {
        automaticEnabled = enabled
        if !enabled && !manualCheck { inFlightProbes.forEach { $0.cancel() } }
    }
    func setSleeping(_ value: Bool) async {
        guard asleep != value else { return }
        asleep = value
        if value { inFlightProbes.forEach { $0.cancel() } }
        // A sample crossing sleep cannot be interpreted as a continuous transfer rate.
        previousTraffic = nil; previousTrafficTime = nil
        samplingEpoch = UUID()
        await store.append(DiagnosticRecord(kind: .captureGap, status: value ? .unavailable : .ok, gapReason: value ? .sleep : .wake))
    }
    func record(_ kind: DiagnosticKind, _ status: DiagnosticStatus) async { await store.append(DiagnosticRecord(kind: kind, status: status)) }
    func setConnection(port: Int?, api: EngineAPI?, nodeUpdate: (@MainActor @Sendable (NodeSnapshot?) -> Void)? = nil) async {
        self.nodeUpdate = nodeUpdate
        guard self.port != port || self.api != api else { return }
        generation = UUID()
        monitorTask?.cancel(); logTask?.cancel(); automaticTask?.cancel()
        apiSession?.invalidateAndCancel(); logSession?.invalidateAndCancel()
        self.port = port; self.api = api; selections = [:]; previousTraffic = nil; previousTrafficTime = nil; activeNode = nil; counters = [:]
        guard let port else { return }
        let id = generation
        await store.append(DiagnosticRecord(kind: .captureGap, status: api == nil ? .unavailable : .ok, gapReason: .engineConnection))
        guard id == generation else { return }
        if let api {
            for settings in api.groups.values {
                guard id == generation else { return }
                await store.append(DiagnosticRecord(kind: .configuration, numbers: settings))
            }
            guard id == generation else { return }
            let config = localConfiguration()
            let session = URLSession(configuration: config, delegate: LocalAPIDelegate(), delegateQueue: nil); apiSession = session
            let streamConfig = config.copy() as! URLSessionConfiguration
            streamConfig.timeoutIntervalForRequest = 86400; streamConfig.timeoutIntervalForResource = 86400
            let streamSession = URLSession(configuration: streamConfig, delegate: LocalAPIDelegate(), delegateQueue: nil); logSession = streamSession
            monitorTask = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.poll(api: api, session: session, generation: id)
                    do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { break }
                }
            }
            logTask = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.readLogs(api: api, session: streamSession, generation: id)
                    do { try await Task.sleep(nanoseconds: 10_000_000_000) } catch { break }
                }
            }
        }
        automaticTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 120_000_000_000) } catch { break }
                await self?.automaticCheck(port: port, generation: id)
            }
        }
    }
    private func localConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0, "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
        config.urlCache = nil; config.httpCookieStorage = nil; config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 3; config.timeoutIntervalForResource = 5
        return config
    }

    // sing-box can prefer a cached selector over its configured default. Confirm
    // any explicit saved choice before enabling the system proxy on a new start.
    func restoreSelection(api: EngineAPI, catalog: NodeCatalog, target: String) async throws {
        let session = URLSession(configuration: localConfiguration(), delegate: LocalAPIDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        _ = try await select(api: api, catalog: catalog, target: target, session: session)
    }

    func switchNode(api: EngineAPI, catalog: NodeCatalog, target: String) async throws -> NodeSnapshot {
        guard api == self.api, let session = apiSession, !asleep else { throw URLError(.notConnectedToInternet) }
        let id = generation
        selectionRevision += 1
        defer { selectionRevision += 1 }
        let snapshot = try await select(api: api, catalog: catalog, target: target, session: session)
        guard id == generation, !asleep else { throw URLError(.cancelled) }
        return snapshot
    }

    private func select(api: EngineAPI, catalog: NodeCatalog, target: String, session: URLSession) async throws -> NodeSnapshot {
        guard let selector = catalog.selector, api.final == selector, let group = api.nodes[selector],
              api.groups[group]?["interrupts"] == 0,
              target == catalog.defaultTarget || catalog.nodes.contains(where: { $0.tag == target }),
              selector != ".", selector != "..",
              let component = selector.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
            throw URLError(.unsupportedURL)
        }
        var change = request(api: api, path: "/proxies/" + component)
        change.httpMethod = "PUT"
        change.setValue("application/json", forHTTPHeaderField: "Content-Type")
        change.httpBody = try JSONSerialization.data(withJSONObject: ["name": target])
        let (_, response) = try await session.bytes(for: change)
        guard (response as? HTTPURLResponse)?.statusCode == 204 else { throw URLError(.badServerResponse) }
        let proxies = try await readJSON(api: api, path: "/proxies", session: session)["proxies"] as? [String: [String: Any]] ?? [:]
        let status = NodeSnapshot(final: api.final, proxies: proxies)
        guard status.target == target else { throw URLError(.badServerResponse) }
        return status
    }

    private func request(api: EngineAPI, path: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(api.port)\(path)")!)
        request.setValue("Bearer " + api.secret, forHTTPHeaderField: "Authorization")
        return request
    }
    private func readJSON(api: EngineAPI, path: String, session: URLSession) async throws -> [String: Any] {
        let (stream, response) = try await session.bytes(for: request(api: api, path: path))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in stream {
            try Task.checkCancellation()
            guard data.count < 2 * 1_048_576 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }
    private func poll(api: EngineAPI, session: URLSession, generation id: UUID) async {
        guard id == generation && !asleep else { return }
        let epoch = samplingEpoch, revision = selectionRevision
        var receivedNodes = false
        do {
            let proxies = try await readJSON(api: api, path: "/proxies", session: session)["proxies"] as? [String: [String: Any]] ?? [:]
            guard id == generation && !asleep && epoch == samplingEpoch else { return }
            guard revision == selectionRevision, revision.isMultiple(of: 2) else { return }
            let snapshot = NodeSnapshot(final: api.final, proxies: proxies)
            receivedNodes = true
            await nodeUpdate?(snapshot)
            guard id == generation, revision == selectionRevision else { return }
            if let tag = snapshot.current, let node = api.nodes[tag], node != activeNode {
                var numbers: [String: Int64] = ["node": Int64(node), "active": 1]
                if let old = activeNode { numbers["previous"] = Int64(old) }
                activeNode = node
                await store.append(DiagnosticRecord(kind: .nodeSelection, numbers: numbers))
            }
            for (tag, value) in proxies {
                guard id == generation && !Task.isCancelled else { return }
                guard let group = api.nodes[tag], let chosen = value["now"] as? String, let node = api.nodes[chosen] else { continue }
                if selections[group] != node {
                    var numbers: [String: Int64] = ["group": Int64(group), "node": Int64(node), "active": snapshot.chain.contains(tag) ? 1 : 0]
                    if let previous = selections[group] { numbers["previous"] = Int64(previous) }
                    selections[group] = node
                    await store.append(DiagnosticRecord(kind: .nodeSelection, numbers: numbers))
                }
            }
            // Addresses/metadata in this response are never retained or serialized.
            let traffic = try await readJSON(api: api, path: "/connections", session: session)
            guard id == generation && !asleep && epoch == samplingEpoch else { return }
            let down = (traffic["downloadTotal"] as? NSNumber)?.int64Value ?? 0
            let up = (traffic["uploadTotal"] as? NSNumber)?.int64Value ?? 0
            let count = (traffic["connections"] as? [Any])?.count ?? 0
            let now = ProcessInfo.processInfo.systemUptime
            if let previous = previousTraffic {
                await store.append(DiagnosticRecord(kind: .traffic, numbers: ["down": max(0, down - previous.0), "up": max(0, up - previous.1), "connections": Int64(count), "duration_ms": Int64((now - (previousTrafficTime ?? now)) * 1000)]))
            }
            guard id == generation && !asleep && epoch == samplingEpoch else { return }
            previousTraffic = (down, up); previousTrafficTime = now
        } catch {
            if !Task.isCancelled && id == generation && revision == selectionRevision {
                if !receivedNodes { await nodeUpdate?(nil) }
                await store.append(DiagnosticRecord(kind: .captureGap, status: .unavailable, gapReason: .poll))
            }
        }
        guard id == generation && !Task.isCancelled else { return }
        let counts = counters; counters = [:]
        for (bucket, count) in counts {
            var numbers: [String: Int64] = ["count": count]
            if let node = bucket.node { numbers["node"] = Int64(node) }
            await store.append(DiagnosticRecord(kind: .engineError, status: bucket.status, stage: bucket.stage, numbers: numbers))
        }
        if droppedLines > 0 { await store.append(DiagnosticRecord(kind: .engineError, status: .oversized, numbers: ["dropped": droppedLines])); droppedLines = 0 }
    }
    private func readLogs(api: EngineAPI, session: URLSession, generation id: UUID) async {
        do {
            let (stream, response) = try await session.bytes(for: request(api: api, path: "/logs?level=warn"))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            var line = Data(); var oversized = false
            for try await byte in stream {
                if Task.isCancelled || id != generation { return }
                if byte == 10 {
                    if !oversized, let value = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let raw = value["payload"] as? String {
                        var node: Int?
                        if let start = raw.range(of: "outbound/"), let bracket = raw[start.upperBound...].firstIndex(of: "["), let end = raw[bracket...].firstIndex(of: "]") {
                            node = api.nodes[String(raw[raw.index(after: bracket)..<end])]
                        }
                        let bucket = ErrorBucket(status: DiagnosticRecord.classify(raw), stage: DiagnosticRecord.stage(raw), node: node)
                        // At most a bounded number of buckets even for unusually large configurations.
                        if counters[bucket] != nil || counters.count < 512 { counters[bucket] = min(1_000_000_000, (counters[bucket] ?? 0) + 1) }
                        else { droppedLines += 1 }
                    }
                    line.removeAll(keepingCapacity: true); oversized = false
                } else if line.count < 16_384 && !oversized { line.append(byte) }
                else if !oversized { oversized = true; droppedLines += 1; line.removeAll(keepingCapacity: true) }
            }
        } catch {
            if !Task.isCancelled && id == generation { await store.append(DiagnosticRecord(kind: .captureGap, status: .unavailable, gapReason: .logStream)) }
        }
    }
    private func automaticCheck(port: Int, generation id: UUID) async {
        guard id == generation, automaticEnabled, pathUsable, !pathCostly, !asleep, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        automaticRound += 1
        // Back off after failures; passive local records continue.
        if automaticRound < 0 { return }
        alternateTarget.toggle()
        let result = await check(port: port, full: false, alternate: alternateTarget)
        if let result, result != .normal && result != .slow { automaticRound = -4 }
    }
    func check(port: Int, full: Bool, alternate: Bool = false) async -> DiagnosticConclusion? {
        guard !checking else { return nil }; checking = true
        manualCheck = full
        defer { checking = false; manualCheck = false; inFlightProbes = [] }
        let id = generation
        var results: [DiagnosticRecord] = []
        for round in 0..<(full ? 2 : 1) {
            if Task.isCancelled || id != generation { return nil }
            let directProbe = NetworkProbe(endpoint: .apple, path: .direct, port: port)
            let proxyProbe = NetworkProbe(endpoint: round == 0 && !alternate ? .gstatic : .cloudflare, path: .proxy, port: port)
            inFlightProbes = [directProbe, proxyProbe]
            async let direct = directProbe.run()
            async let proxy = proxyProbe.run()
            let records = await [direct, proxy]
            guard id == generation && !Task.isCancelled else { return nil }
            for record in records { await store.append(record); results.append(record) }
        }
        return DiagnosticConclusion.evaluate(results)
    }
}
