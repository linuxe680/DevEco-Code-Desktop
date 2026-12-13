import Foundation
import SwiftUI

struct SkillInfo: Decodable, Identifiable, Equatable {
    let name: String
    let description: String?
    let slash: Bool?
    let location: String
    let content: String

    var id: String { "\(location)/\(name)" }
}

struct SkillListResponse: Decodable {
    let data: [SkillInfo]
}

struct AgentModelInfo: Decodable, Equatable {
    let id: String
    let providerID: String
    let variant: String?
}

struct AgentInfo: Decodable, Identifiable, Equatable {
    let id: String
    let model: AgentModelInfo?
    let description: String?
    let system: String?
    let mode: String?
    let hidden: Bool?
    let color: String?
    let steps: Int?
}

/// Legacy `/agent` payload. It uses `name` instead of `id` and omits the
/// system prompt, but it is the endpoint that still exposes every built-in
/// primary agent (notably `goal` and `ask`).
struct LegacyAgentInfo: Decodable, Equatable {
    let name: String
    let description: String?
    let mode: String?
    let hidden: Bool?
    let color: String?

    var agentInfo: AgentInfo {
        AgentInfo(
            id: name,
            model: nil,
            description: description,
            system: nil,
            mode: mode,
            hidden: hidden,
            color: color,
            steps: nil
        )
    }
}

struct AgentListResponse: Decodable {
    let data: [AgentInfo]
}

enum MCPStatus: Decodable, Equatable {
    case connected
    case disabled
    case failed(String)
    case needsAuth
    case needsClientRegistration(String)
    case unknown(String)

    var label: String {
        switch self {
        case .connected: return "Connected"
        case .disabled: return "Disabled"
        case .failed: return "Failed"
        case .needsAuth: return "Needs authentication"
        case .needsClientRegistration: return "Needs client registration"
        case .unknown(let status): return status
        }
    }

    /// Localized label for the fixed states. `.unknown` is a server-reported
    /// string we cannot have a translation for, so it is surfaced verbatim
    /// instead of being run through `NSLocalizedString` (pointless for a
    /// dynamic value, and it left the fixed states untranslated at the call
    /// site when the raw `label` was passed in there).
    var localizedLabel: String {
        switch self {
        case .connected: return NSLocalizedString("Connected", comment: "MCP status")
        case .disabled: return NSLocalizedString("Disabled", comment: "MCP status")
        case .failed: return NSLocalizedString("Failed", comment: "MCP status")
        case .needsAuth: return NSLocalizedString("Needs authentication", comment: "MCP status")
        case .needsClientRegistration: return NSLocalizedString("Needs client registration", comment: "MCP status")
        case .unknown(let status): return status.isEmpty ? NSLocalizedString("Unknown", comment: "MCP status") : status
        }
    }

    var detail: String? {
        switch self {
        case .failed(let message), .needsClientRegistration(let message): return message
        default: return nil
        }
    }

    var statusColor: Color {
        switch self {
        case .connected: return .green
        case .failed: return .red
        case .needsAuth, .needsClientRegistration: return .orange
        case .disabled: return .secondary
        case .unknown: return .secondary
        }
    }

    var canConnect: Bool {
        switch self {
        case .connected, .needsAuth, .needsClientRegistration: return false
        default: return true
        }
    }

    var canDisconnect: Bool {
        if case .connected = self { return true }
        return false
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let status = try container.decodeIfPresent(String.self, forKey: .status) ?? ""
        let error = try container.decodeIfPresent(String.self, forKey: .error)
        switch status {
        case "connected": self = .connected
        case "disabled": self = .disabled
        case "failed": self = .failed(error ?? "")
        case "needs_auth": self = .needsAuth
        case "needs_client_registration": self = .needsClientRegistration(error ?? "")
        default: self = .unknown(status.isEmpty ? "Unknown" : status)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case status, error
    }
}

struct VcsStatus: Decodable, Identifiable, Equatable {
    let file: String
    let additions: Double
    let deletions: Double
    let status: String

    enum CodingKeys: String, CodingKey { case file, additions, deletions, status }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        file = try container.decode(String.self, forKey: .file)
        additions = try container.decodeIfPresent(Double.self, forKey: .additions) ?? 0
        deletions = try container.decodeIfPresent(Double.self, forKey: .deletions) ?? 0
        status = try container.decodeIfPresent(String.self, forKey: .status) ?? ""
    }

    var id: String { file }
}

struct VcsDiff: Decodable, Identifiable, Equatable {
    let file: String
    let patch: String?
    let additions: Double?
    let deletions: Double?
    let status: String?

    var id: String { file }
}

struct VcsApplyResponse: Decodable {
    let applied: Bool
}

struct FileSystemEntry: Decodable, Identifiable, Equatable {
    let path: String
    let type: String
    let mime: String

    enum CodingKeys: String, CodingKey { case path, type, mime }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decode(String.self, forKey: .path)
        type = try container.decodeIfPresent(String.self, forKey: .type) ?? "file"
        mime = try container.decodeIfPresent(String.self, forKey: .mime) ?? ""
    }

    var id: String { path }
    var isDirectory: Bool { type == "directory" }
}

struct FileListResponse: Decodable {
    let data: [FileSystemEntry]
}

struct ExperimentalCapabilities: Decodable, Equatable {
    let backgroundSubagents: Bool?
}

struct SessionShareInfo: Codable, Equatable {
    let url: String?
}

struct VcsApplyRequest: Encodable {
    let patch: String
}

struct SessionSummarizeRequest: Encodable {
    let providerID: String
    let modelID: String
    let auto: Bool?
}
