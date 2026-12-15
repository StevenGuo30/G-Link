import Foundation
import CryptoKit

struct ProxyNode: Identifiable, Equatable, Sendable {
    let id: Int  // Same 1-based outbound number used by diagnostics.
    let tag: String
    let protocolName: String
}

struct NodeCatalog: Equatable, Sendable {
    let fingerprint: Data
    let nodes: [ProxyNode]
    let selector: String?
    let defaultTarget: String
    let automatic: Bool
    var defaultTitle: String { automatic ? "自动选择" : "配置默认" }

    static func make(root: [String: Any], source: Data) -> NodeCatalog? {
        guard let outbounds = root["outbounds"] as? [[String: Any]] else { return nil }
        var tagged: [String: [String: Any]] = [:]
        var nodes: [ProxyNode] = []
        for (index, item) in outbounds.enumerated() {
            guard let tag = item["tag"] as? String, !tag.isEmpty, let type = item["type"] as? String else { continue }
            guard tagged.updateValue(item, forKey: tag) == nil else { return nil }
            guard !["direct", "block", "dns", "selector", "urltest"].contains(type) else { continue }
            let tls = item["tls"] as? [String: Any]
            let reality = (tls?["reality"] as? [String: Any])?["enabled"] as? Bool == true
            let name = type == "hysteria2" ? "Hysteria2" : type.uppercased() + (reality ? " · Reality" : "")
            nodes.append(ProxyNode(id: index + 1, tag: tag, protocolName: name))
        }
        guard let final = (root["route"] as? [String: Any])?["final"] as? String ?? outbounds.first?["tag"] as? String,
              let item = tagged[final], let type = item["type"] as? String else { return nil }
        let target: String
        let selector: String?
        if type == "selector" || type == "urltest" {
            // Only expose leaves reachable from the default group, never an unrelated
            // rule-specific proxy, a direct bypass, or a group as a fixed node.
            var pending = [final], visited = Set<String>()
            while let tag = pending.popLast() {
                guard visited.insert(tag).inserted, let group = tagged[tag],
                      let kind = group["type"] as? String, kind == "selector" || kind == "urltest" else { continue }
                pending += group["outbounds"] as? [String] ?? []
            }
            nodes.removeAll { !visited.contains($0.tag) }
            if type == "selector" {
                guard let first = (item["outbounds"] as? [String])?.first else { return nil }
                let configured = item["default"] as? String ?? ""
                target = configured.isEmpty ? first : configured
            } else { target = final }
        } else {
            guard nodes.contains(where: { $0.tag == final }) else { return nil }
            target = final
            // A simple list of standalone servers can also be switched.
            if tagged.values.contains(where: { $0["detour"] != nil || $0["outbounds"] != nil }) {
                nodes.removeAll { $0.tag != final }
            }
        }
        guard !nodes.isEmpty else { return nil }
        if type == "selector" { selector = final }
        else if type == "urltest" || nodes.count > 1 {
            let endpoints = root["endpoints"] as? [[String: Any]] ?? []
            var tag = "G-Link-Selector"
            while tagged[tag] != nil || endpoints.contains(where: { $0["tag"] as? String == tag }) { tag += "-" }
            selector = tag
        } else { selector = nil }
        return NodeCatalog(fingerprint: Data(SHA256.hash(data: source)), nodes: nodes, selector: selector,
                           defaultTarget: target, automatic: tagged[target]?["type"] as? String == "urltest")
    }

    func prepare(_ root: inout [String: Any], savedTarget: String?) {
        guard let selector, var outbounds = root["outbounds"] as? [[String: Any]] else { return }
        let target = savedTarget ?? defaultTarget
        if let index = outbounds.firstIndex(where: { $0["tag"] as? String == selector }) {
            var members = outbounds[index]["outbounds"] as? [String] ?? []
            let existing = Set(members)
            members += nodes.map(\.tag).filter { !existing.contains($0) }
            outbounds[index]["outbounds"] = members
            outbounds[index]["default"] = target
        } else {
            let members = [defaultTarget] + nodes.map(\.tag).filter { $0 != defaultTarget }
            outbounds.append(["type": "selector", "tag": selector, "outbounds": members,
                              "default": target, "interrupt_exist_connections": false])
            var route = root["route"] as? [String: Any] ?? [:]
            route["final"] = selector
            root["route"] = route
        }
        root["outbounds"] = outbounds
    }

    // Bind an index to the exact imported bytes so replacing/reordering the
    // configuration cannot silently pin a different server. Do not store labels.
    private struct Preference: Codable {
        let fingerprint: Data
        let index: Int
    }
    func savedTarget(in paths: AppPaths) -> String? {
        guard let data = try? Data(contentsOf: paths.nodePreference),
              let value = try? JSONDecoder().decode(Preference.self, from: data),
              value.fingerprint == fingerprint else { return nil }
        if value.index == 0 { return defaultTarget }
        return nodes.first { $0.id == value.index }?.tag
    }
    func save(_ node: ProxyNode?, in paths: AppPaths) throws {
        guard selector != nil, node.map(nodes.contains) ?? true,
              Data(SHA256.hash(data: try Data(contentsOf: paths.config))) == fingerprint else {
            throw LinkError.message("配置已更换，请重新选择节点。")
        }
        let value = Preference(fingerprint: fingerprint, index: node?.id ?? 0)
        try paths.save(JSONEncoder().encode(value), to: paths.nodePreference)
    }
}

struct NodeSnapshot: Equatable, Sendable {
    let target: String?
    let current: String?
    let delays: [String: Int]
    let chain: Set<String>

    init(final: String?, proxies: [String: [String: Any]]) {
        var visited = Set<String>()
        var selected = final
        var leaf: String?
        while let tag = selected, visited.insert(tag).inserted, let entry = proxies[tag] {
            guard let next = entry["now"] as? String else {
                if entry["all"] == nil { leaf = tag }
                break
            }
            selected = next
        }
        chain = visited
        target = final.flatMap { proxies[$0]?["now"] as? String }
        current = leaf
        delays = proxies.compactMapValues { entry in
            guard let history = entry["history"] as? [[String: Any]],
                  let delay = history.last?["delay"] as? Int, delay > 0 else { return nil }
            return delay
        }
    }
}
