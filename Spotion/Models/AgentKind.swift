import Foundation

enum AgentKind: String, Codable, CaseIterable, Sendable {
    case codex
    case claude
    case copilot

    /// Agents indexed by default on first launch. Copilot remains opt-in beta.
    static let defaultIndexed: Set<AgentKind> = [.codex, .claude]

    var displayName: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .copilot: "GitHub Copilot CLI"
        }
    }
}
