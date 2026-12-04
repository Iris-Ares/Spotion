import Foundation

/// Pure shell-command construction shared by the terminal launcher and its
/// hostless tests. The caller resolves the binary and determines whether the
/// saved cwd still exists; this type never touches the filesystem or a session.
enum SessionLaunchCommand {
    struct MissingDirectoryError: LocalizedError, Equatable {
        var path: String

        var errorDescription: String? {
            "会话目录已不存在：\(path)（claude --resume 必须在原目录运行）"
        }
    }

    struct UnsupportedOperationError: LocalizedError, Equatable {
        var agent: AgentKind
        var operation: String

        var errorDescription: String? {
            "\(agent.displayName) 不支持 \(operation)。"
        }
    }

    static func resume(
        _ record: SessionRecord,
        binary: String,
        existingDirectory cwd: String?
    ) throws -> String {
        switch record.agent {
        case .codex:
            if let cwd {
                // Official docs: --cd takes precedence over the saved session dir.
                return "cd \(q(cwd)) && exec \(q(binary)) --cd \(q(cwd)) resume \(q(record.sessionID))"
            }
            // Original directory is gone: defer to Codex's saved-dir logic.
            return "exec \(q(binary)) resume \(q(record.sessionID))"
        case .claude:
            // claude --resume has no cwd flag and lookup is scoped to the
            // process cwd, so a missing directory cannot safely fall back.
            guard let cwd else { throw MissingDirectoryError(path: record.cwd) }
            return "cd \(q(cwd)) && exec \(q(binary)) --resume \(q(record.sessionID))"
        case .copilot:
            guard let cwd else { throw MissingDirectoryError(path: record.cwd) }
            return "cd \(q(cwd)) && exec \(q(binary)) --resume=\(q(record.sessionID))"
        }
    }

    static func fork(
        _ record: SessionRecord,
        binary: String,
        existingDirectory cwd: String?
    ) throws -> String {
        switch record.agent {
        case .codex:
            // `--` keeps even a leading-dash identifier positional. Codex can
            // still recover its saved cwd when the original directory vanished.
            let fork = "exec \(q(binary)) fork -- \(q(record.sessionID))"
            guard let cwd else { return fork }
            return "cd \(q(cwd)) && exec \(q(binary)) --cd \(q(cwd)) fork -- \(q(record.sessionID))"
        case .claude:
            guard let cwd else { throw MissingDirectoryError(path: record.cwd) }
            // Long-option assignment keeps a leading-dash identifier bound to
            // --resume instead of letting the CLI reinterpret it as an option.
            return "cd \(q(cwd)) && exec \(q(binary)) --resume=\(q(record.sessionID)) --fork-session"
        case .copilot:
            throw UnsupportedOperationError(agent: .copilot, operation: "fork")
        }
    }

    private static func q(_ value: String) -> String {
        ShellQuoting.posixQuoted(value)
    }
}
