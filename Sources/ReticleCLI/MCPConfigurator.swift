import Foundation
import ReticleCore

enum MCPClientKind: String, CaseIterable {
    case claude
    case codex
    case cursor
    case agy
    case neon
    case all
}

struct MCPClientRegistrationStatus: Codable {
    let client: String
    let configPath: String
    let configExists: Bool
    let configured: Bool
}

enum MCPConfigurator {
    static let codexStartMarker = "# >>> reticle-dev-mcp >>>"
    static let codexEndMarker = "# <<< reticle-dev-mcp <<<"

    static func defaultConfigPath(for client: MCPClientKind) -> String {
        let home = SecurityFS.resolveHomeDirectory()
        switch client {
        case .claude:
            let claudeJSON = "\(home)/.claude.json"
            let claudeSettings = "\(home)/.claude/settings.json"
            if FileManager.default.fileExists(atPath: claudeJSON) {
                return claudeJSON
            }
            if FileManager.default.fileExists(atPath: claudeSettings) {
                return claudeSettings
            }
            return claudeJSON
        case .codex:
            return "\(home)/.codex/config.toml"
        case .cursor:
            return "\(home)/.cursor/mcp.json"
        case .agy:
            return "\(home)/.gemini/config/mcp_config.json"
        case .neon, .all:
            return "\(home)/.config/neon/mcp.json"
        }
    }

    static func inspectClientRegistrations() -> [MCPClientRegistrationStatus] {
        let clients: [MCPClientKind] = [.claude, .codex, .cursor, .agy]
        return clients.map { client in
            let path = defaultConfigPath(for: client)
            let exists = FileManager.default.fileExists(atPath: path)
            var configured = false
            if exists, let content = try? String(contentsOfFile: path, encoding: .utf8) {
                if client == .codex {
                    configured = containsCodexRegistration(content)
                } else if let data = content.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let servers = obj["mcpServers"] as? [String: Any],
                          servers["reticle-dev"] != nil {
                    configured = true
                }
            }
            return MCPClientRegistrationStatus(
                client: client.rawValue,
                configPath: path,
                configExists: exists,
                configured: configured
            )
        }
    }

    static func genericJSONSnippet(command: String) -> String {
        let obj: [String: Any] = [
            "mcpServers": [
                "reticle-dev": [
                    "command": command,
                    "args": [] as [String],
                ],
            ],
        ]
        let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    static func codexBlock(command: String) -> String {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        \(codexStartMarker)
        [mcp_servers.reticle-dev]
        command = "\(escaped)"
        args = []
        \(codexEndMarker)
        """
    }

    struct ApplyResult {
        let path: String
        let changed: Bool
        let existed: Bool
    }

    static func apply(
        client: MCPClientKind,
        explicitConfigPath: String?,
        command: String,
        uninstall: Bool,
        dryRun: Bool
    ) throws -> ApplyResult {
        let targetPath = SecurityFS.standardizeExpandedPath(
            explicitConfigPath ?? defaultConfigPath(for: client)
        )
        try SecurityFS.ensureNotSymlink(targetPath)

        let fileExists = FileManager.default.fileExists(atPath: targetPath)
        if uninstall && !fileExists {
            return ApplyResult(path: targetPath, changed: false, existed: false)
        }

        let updatedContent: String
        let changed: Bool
        if client == .codex {
            let existing = fileExists ? try String(contentsOfFile: targetPath, encoding: .utf8) : ""
            let res = try mergeCodexTOML(existing: existing, command: command, uninstall: uninstall)
            updatedContent = res.content
            changed = res.changed
        } else {
            let res = try mergeJSONConfig(atPath: targetPath, command: command, uninstall: uninstall)
            updatedContent = res.content
            changed = res.changed
        }

        if !changed {
            return ApplyResult(path: targetPath, changed: false, existed: fileExists)
        }

        if !dryRun {
            let parent = (targetPath as NSString).deletingLastPathComponent
            if !parent.isEmpty && !FileManager.default.fileExists(atPath: parent) {
                try FileManager.default.createDirectory(
                    atPath: parent,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
            guard let data = updatedContent.data(using: .utf8) else {
                throw SecurityFSError.ioFailed("UTF-8 encoding failed for \(targetPath)")
            }
            try SecurityFS.atomicWrite(data, to: targetPath, mode: 0o600)
        }

        return ApplyResult(path: targetPath, changed: true, existed: fileExists)
    }

    private static func mergeJSONConfig(
        atPath path: String,
        command: String,
        uninstall: Bool
    ) throws -> (content: String, changed: Bool) {
        var root: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: path) {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            if !data.isEmpty {
                let parsed = try JSONSerialization.jsonObject(with: data)
                guard let dict = parsed as? [String: Any] else {
                    throw SecurityFSError.ioFailed("Existing config at \(path) is not a JSON object.")
                }
                root = dict
            }
        }

        var servers: [String: Any]
        if let rawServers = root["mcpServers"] {
            guard let dict = rawServers as? [String: Any] else {
                throw SecurityFSError.ioFailed("Existing 'mcpServers' entry in \(path) is not a JSON object.")
            }
            servers = dict
        } else {
            servers = [:]
        }

        if uninstall {
            guard servers["reticle-dev"] != nil else {
                return ("", false)
            }
            servers.removeValue(forKey: "reticle-dev")
        } else {
            if let registered = servers["reticle-dev"] as? [String: Any],
               registered["command"] as? String == command,
               (registered["args"] as? [Any])?.isEmpty == true {
                return ("", false)
            }
            servers["reticle-dev"] = [
                "command": command,
                "args": [] as [String],
            ]
        }
        root["mcpServers"] = servers

        let outData = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        var str = String(data: outData, encoding: .utf8) ?? "{}"
        if !str.hasSuffix("\n") {
            str.append("\n")
        }
        return (str, true)
    }

    private static func containsCodexRegistration(_ text: String) -> Bool {
        text.range(
            of: #"(?m)^\h*\[\h*["']?mcp_servers["']?\h*\.\h*["']?reticle-dev["']?\h*\]\h*(?:#.*)?$"#,
            options: .regularExpression
        ) != nil
    }

    private static func mergeCodexTOML(
        existing: String,
        command: String,
        uninstall: Bool
    ) throws -> (content: String, changed: Bool) {
        var cleaned = stripMarkerBlock(in: existing)
        if cleaned.contains(codexStartMarker) || cleaned.contains(codexEndMarker) {
            throw SecurityFSError.ioFailed("Check the reticle-dev-mcp markers in your Codex config before editing it.")
        }
        if uninstall {
            return (cleaned, cleaned != existing)
        }
        // Manual TOML registrations must not be duplicated or taken over.
        if containsCodexRegistration(cleaned) {
            return (existing, false)
        }

        let block = codexBlock(command: command)
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return (block + "\n", existing != block + "\n")
        }
        if !cleaned.hasSuffix("\n") {
            cleaned.append("\n")
        }
        if !cleaned.hasSuffix("\n\n") {
            cleaned.append("\n")
        }
        let updated = cleaned + block + "\n"
        return (updated, updated != existing)
    }

    private static func stripMarkerBlock(in text: String) -> String {
        guard let startRange = text.range(of: codexStartMarker),
              let endRange = text.range(of: codexEndMarker, range: startRange.upperBound..<text.endIndex) else {
            return text
        }
        var upper = endRange.upperBound
        if upper < text.endIndex && text[upper] == "\n" {
            upper = text.index(after: upper)
        }
        var result = text
        result.removeSubrange(startRange.lowerBound..<upper)
        return result
    }
}
