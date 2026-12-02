import Foundation

extension AppModel {
    /// 所有命令在主线程执行，保证与界面共用最新配置并串行保存。
    func handleCommand(_ request: [String: Any]) -> [String: Any] {
        do {
            guard configurationIssue == nil else { throw TunnelError.message("配置读取失败，请先在界面修复。") }
            guard let action = request["action"] as? String else { throw TunnelError.message("缺少命令。") }
            switch action {
            case "list":
                return ["ok": true, "capabilities": ["description"], "hosts": profiles.map { profile in
                    var host: [String: Any] = ["id": profile.id.uuidString, "name": profile.name, "hostname": profile.connection.hostname,
                        "status": state(for: profile.id).phase.rawValue,
                        "forwards": profile.forwards.map { commandRule($0, profile: profile) }]
                    if let message = state(for: profile.id).message { host["message"] = message }
                    return host
                }]
            case "add":
                guard let host = request["host"] as? String, !host.isEmpty else { throw TunnelError.message("请指定主机。") }
                let matches = profiles.filter { $0.id.uuidString.lowercased() == host.lowercased() || $0.name == host || $0.connection.hostname == host }
                guard matches.count == 1, var profile = matches.first else {
                    throw TunnelError.message(matches.isEmpty ? "未找到主机，请先在 TunnelBar 添加主机。" : "主机名称或别名不唯一，请使用主机 ID。")
                }
                guard let local = request["localPort"] as? Int, let remote = request["remotePort"] as? Int,
                      let remoteHost = request["remoteHost"] as? String else { throw TunnelError.message("缺少有效的端口或目标地址。") }
                var rule = ForwardRule()
                rule.name = (request["name"] as? String ?? "命令行转发").trimmingCharacters(in: .whitespacesAndNewlines)
                rule.bindAddress = request["bindAddress"] as? String ?? "127.0.0.1"
                rule.localPort = local
                rule.remoteHost = remoteHost
                rule.remotePort = remote
                rule.source = "cli"
                if let description = request["description"] as? String { rule.description = description }
                if let seconds = request["ttl"] as? Int {
                    guard (1...31_536_000).contains(seconds) else { throw TunnelError.message("有效期必须在 1 秒至 365 天之间。") }
                    rule.expiresAt = Date().addingTimeInterval(TimeInterval(seconds))
                }
                profile.forwards.append(rule)
                errorMessage = nil
                saveProfile(profile)
                if let error = errorMessage { throw TunnelError.message(error) }
                connect(profile.id)
                return ["ok": true, "saved": true, "hostId": profile.id.uuidString, "forward": commandRule(rule, profile: profile)]
            case "remove-status":
                guard let raw = request["id"] as? String, let id = UUID(uuidString: raw),
                      let status = removalStatus(id) else { throw TunnelError.message("未找到本次删除操作。") }
                return ["ok": true, "id": id.uuidString, "status": status]
            case "remove", "extend", "describe":
                guard let raw = request["id"] as? String, let id = UUID(uuidString: raw) else { throw TunnelError.message("请提供完整的转发 ID。") }
                guard var profile = profiles.first(where: { $0.forwards.contains(where: { $0.id == id }) }),
                      let index = profile.forwards.firstIndex(where: { $0.id == id }) else { throw TunnelError.message("未找到转发规则。") }
                if action == "remove" {
                    profile.forwards.remove(at: index)
                } else if action == "extend" {
                    guard profile.forwards[index].source == "cli" else { throw TunnelError.message("只能为命令行创建的规则设置有效期。") }
                    guard let seconds = request["ttl"] as? Int, (1...31_536_000).contains(seconds) else {
                        throw TunnelError.message("有效期必须在 1 秒至 365 天之间。")
                    }
                    profile.forwards[index].expiresAt = Date().addingTimeInterval(TimeInterval(seconds))
                } else {
                    guard let description = request["description"] as? String else { throw TunnelError.message("请提供转发描述。") }
                    profile.forwards[index].description = description.isEmpty ? nil : description
                }
                errorMessage = nil
                saveProfile(profile)
                if let error = errorMessage { throw TunnelError.message(error) }
                if action == "remove" {
                    trackRemoval(profileID: profile.id, ruleID: id)
                    return ["ok": true, "id": id.uuidString, "saved": true, "status": "pending"]
                }
                return ["ok": true, "id": id.uuidString, "message": action == "extend" ? "有效期已更新。" : "描述已更新。"]
            default:
                throw TunnelError.message("未知命令。")
            }
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    /// 明确返回持久配置与异步运行状态，避免把已保存误报为已监听。
    private func commandRule(_ rule: ForwardRule, profile: TunnelProfile) -> [String: Any] {
        let runtime = ruleState(profileID: profile.id, rule: rule)
        var result: [String: Any] = ["id": rule.id.uuidString, "name": rule.name, "bindAddress": rule.bindAddress,
            "localPort": rule.localPort, "remoteHost": rule.remoteHost, "remotePort": rule.remotePort,
            "enabled": rule.isEnabled, "source": rule.source ?? "ui", "status": runtime.phase.commandValue]
        if let message = runtime.message { result["message"] = message }
        if let expires = rule.expiresAt { result["expiresAt"] = ISO8601DateFormatter().string(from: expires) }
        if let description = rule.description { result["description"] = description }
        return result
    }
}

private extension ForwardPhase {
    /// 命令输出使用稳定的机器可读状态。
    var commandValue: String {
        switch self {
        case .disabled: return "disabled"
        case .waiting: return "waiting"
        case .listening: return "listening"
        case .failed: return "failed"
        }
    }
}
