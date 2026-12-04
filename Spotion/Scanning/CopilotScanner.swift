import Foundation

/// Local GitHub Copilot CLI sessions under `~/.copilot/session-state/<uuid>/`.
///
/// Spotion reads only `events.jsonl` and allowlisted `workspace.yaml` fields.
/// It never opens `session-store.db`, never treats directory existence alone as
/// resumable evidence, and never writes Copilot files.
struct CopilotScanner: SessionScanner {
    let agent: AgentKind = .copilot
    let sessionStateRoot: URL

    var rootPath: String { sessionStateRoot.path }

    init(copilotHome: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".copilot")) {
        self.sessionStateRoot = copilotHome.appendingPathComponent("session-state")
    }

    func enumerateFiles() -> [ScannedFile]? {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: sessionStateRoot.path, isDirectory: &isDirectory) else {
            return []
        }
        guard isDirectory.boolValue else {
            // Root present but not a directory: do not treat as legitimately empty.
            return nil
        }
        guard let entries = try? fm.contentsOfDirectory(
            at: sessionStateRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        var out: [ScannedFile] = []
        for entry in entries {
            guard CopilotSessionEvidence.isCanonicalSessionID(entry.lastPathComponent),
                  (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
                continue
            }
            let events = entry.appendingPathComponent("events.jsonl")
            guard fm.fileExists(atPath: events.path), let file = statted(events) else { continue }
            out.append(file)
        }
        return out
    }

    private static let maxHeadCap = 4 * 1024 * 1024
    private static let workspaceReadCap = 32 * 1024

    func parse(
        _ file: ScannedFile,
        includeLaterPrompts: Bool,
        includeTouchedFiles: Bool
    ) -> ParseOutcome {
        _ = includeTouchedFiles
        guard let sessionID = sessionID(for: file.path) else {
            return .unusable
        }

        let workspaceURL = URL(fileURLWithPath: file.path)
            .deletingLastPathComponent()
            .appendingPathComponent("workspace.yaml")
        let workspace = CopilotWorkspaceReader.loadAllowlisted(url: workspaceURL, cap: Self.workspaceReadCap)

        var cap = 256 * 1024
        var best: SessionRecord?
        while true {
            switch parse(file, sessionID: sessionID, workspace: workspace, headCap: cap) {
            case .ioFailure:
                return .ioFailure
            case .unusable:
                best = nil
            case .record(let record):
                best = record
            }
            if let record = best, record.firstPrompt != nil {
                return addingLaterPrompts(to: record, file: file, includeLaterPrompts: includeLaterPrompts)
            }
            if Int64(cap) >= file.size || cap >= Self.maxHeadCap {
                guard let best else { return .unusable }
                return addingLaterPrompts(to: best, file: file, includeLaterPrompts: includeLaterPrompts)
            }
            cap *= 2
        }
    }

    private enum HeadParse {
        case ioFailure
        case unusable
        case record(SessionRecord)
    }

    private func parse(
        _ file: ScannedFile,
        sessionID: String,
        workspace: CopilotWorkspaceSnapshot?,
        headCap: Int
    ) -> HeadParse {
        let url = URL(fileURLWithPath: file.path)
        guard let headLines = try? JSONLReader.headLines(of: url, cap: headCap) else {
            return .ioFailure
        }

        var start: CopilotSessionEvidence.Start?
        var firstPrompt: String?
        var lastEventAt: Date?
        var sawUnknownEventSchema = false

        for data in headLines {
            guard let line = CopilotSessionEvidence.decodeLine(data) else {
                sawUnknownEventSchema = true
                continue
            }
            if let timestamp = ISO8601.date(from: line.timestamp) {
                lastEventAt = max(lastEventAt ?? .distantPast, timestamp)
            }
            switch line.kind {
            case .sessionStart(let payload):
                guard start == nil else { continue }
                start = payload
            case .userMessage(let text):
                if firstPrompt == nil, let text = PromptSnippetPolicy.userText(text) {
                    firstPrompt = String(text.prefix(300))
                }
            case .ignored:
                break
            case .unsupportedType(let type):
                NSLog("Spotion: copilot session %@ skipped unsupported event type %@", sessionID, type)
                sawUnknownEventSchema = true
            }
        }
        _ = sawUnknownEventSchema

        guard var start else { return .unusable }
        guard CopilotSessionEvidence.validate(start: &start, sessionID: sessionID, workspace: workspace) else {
            return .unusable
        }

        guard let cwd = start.cwd, !cwd.isEmpty else { return .unusable }

        let projectName = (cwd as NSString).lastPathComponent
        let startedAt = start.startTime.flatMap(ISO8601.date(from:))
        let lastActivityAt = [file.mtime, lastEventAt, workspace?.updatedAt, workspace?.createdAt]
            .compactMap { $0 }
            .max() ?? file.mtime

        return .record(SessionRecord(
            id: SessionRecord.makeID(agent: .copilot, sessionID: sessionID),
            agent: .copilot,
            sessionID: sessionID,
            fallbackTitle: workspace?.name?.titleSanitized.nilIfEmpty ?? start.workspaceName?.titleSanitized.nilIfEmpty,
            firstPrompt: firstPrompt,
            laterPromptSnippets: [],
            cwd: cwd,
            projectName: projectName.isEmpty ? sessionID : projectName,
            gitBranch: start.branch ?? workspace?.branch?.nilIfEmpty,
            startedAt: startedAt,
            lastActivityAt: lastActivityAt,
            filePath: file.path,
            fileSize: file.size
        ))
    }

    private func addingLaterPrompts(
        to record: SessionRecord,
        file: ScannedFile,
        includeLaterPrompts: Bool
    ) -> ParseOutcome {
        guard includeLaterPrompts else { return .record(record) }
        guard let lines = try? JSONLReader.tailLines(
            of: URL(fileURLWithPath: file.path),
            cap: PromptSnippetPolicy.tailReadCap
        ) else { return .ioFailure }

        var prompts: [String] = []
        for data in lines {
            guard case .userMessage(let text) = CopilotSessionEvidence.decodeLine(data)?.kind else { continue }
            if let prompt = PromptSnippetPolicy.userText(text) {
                prompts.append(prompt)
            }
        }
        var updated = record
        updated.laterPromptSnippets = PromptSnippetPolicy.mostRecent(
            prompts, excluding: record.firstPrompt)
        return .record(updated)
    }

    private func sessionID(for eventsPath: String) -> String? {
        let dir = (eventsPath as NSString).deletingLastPathComponent
        let id = (dir as NSString).lastPathComponent
        return CopilotSessionEvidence.isCanonicalSessionID(id) ? id : nil
    }
}

// MARK: - Schema

enum CopilotSessionEvidence {
    static let supportedStartVersions: Set<Int> = [1]

    static func isCanonicalSessionID(_ value: String) -> Bool {
        UUID(uuidString: value) != nil
    }

    struct Start: Sendable {
        var sessionID: String
        var version: Int
        var startTime: String?
        var cwd: String?
        var branch: String?
        var workspaceName: String?
    }

    enum LineKind: Sendable {
        case sessionStart(Start)
        case userMessage(String)
        case ignored
        case unsupportedType(String)
    }

    struct Line: Sendable {
        var timestamp: String
        var kind: LineKind
    }

    static func decodeLine(_ data: Data) -> Line? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = root["type"] as? String,
              let timestamp = root["timestamp"] as? String else { return nil }

        switch type {
        case "session.start":
            guard let data = root["data"] as? [String: Any] else { return nil }
            guard let start = parseSessionStart(data) else { return nil }
            return Line(timestamp: timestamp, kind: .sessionStart(start))
        case "user.message":
            guard let data = root["data"] as? [String: Any],
                  let content = data["content"] as? String else { return nil }
            return Line(timestamp: timestamp, kind: .userMessage(content))
        case "session.resume", "session.shutdown", "system.message", "assistant.message":
            return Line(timestamp: timestamp, kind: .ignored)
        default:
            if type.hasPrefix("tool.") || type.hasPrefix("assistant.") || type.hasPrefix("model.") {
                return Line(timestamp: timestamp, kind: .ignored)
            }
            return Line(timestamp: timestamp, kind: .unsupportedType(type))
        }
    }

    static func parseSessionStart(_ data: [String: Any]) -> Start? {
        let version: Int? = {
            if let value = data["version"] as? Int { return value }
            if let number = data["version"] as? NSNumber { return number.intValue }
            return nil
        }()
        guard let sessionID = data["sessionId"] as? String,
              isCanonicalSessionID(sessionID) else { return nil }
        guard let version, supportedStartVersions.contains(version) else {
            NSLog("Spotion: copilot session %@ skipped unsupported session.start version", sessionID)
            return nil
        }

        var context = data["context"] as? [String: Any]
        if context == nil, let nested = data["context"] as? NSDictionary {
            context = nested as? [String: Any]
        }
        let cwd = stringValue(context?["cwd"])
        let branch = stringValue(context?["branch"])

        return Start(
            sessionID: sessionID,
            version: version,
            startTime: stringValue(data["startTime"]),
            cwd: cwd,
            branch: branch,
            workspaceName: nil
        )
    }

    static func validate(
        start: inout Start,
        sessionID: String,
        workspace: CopilotWorkspaceSnapshot?
    ) -> Bool {
        guard start.sessionID == sessionID else {
            NSLog("Spotion: copilot session %@ rejected: session.start id mismatch", sessionID)
            return false
        }
        if let workspaceID = workspace?.id, workspaceID != sessionID {
            NSLog("Spotion: copilot session %@ rejected: workspace id mismatch", sessionID)
            return false
        }

        if start.cwd == nil || start.cwd?.isEmpty == true {
            start.cwd = workspace?.cwd
        }
        if let workspaceCwd = workspace?.cwd, !workspaceCwd.isEmpty,
           let startCwd = start.cwd, !startCwd.isEmpty,
           normalizedPath(workspaceCwd) != normalizedPath(startCwd) {
            NSLog("Spotion: copilot session %@ rejected: conflicting cwd evidence", sessionID)
            return false
        }

        if start.branch == nil || start.branch?.isEmpty == true {
            start.branch = workspace?.branch
        }
        return true
    }

    private static func stringValue(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func normalizedPath(_ path: String) -> String {
        (path as NSString).standardizingPath
    }
}

struct CopilotWorkspaceSnapshot: Sendable {
    var id: String?
    var cwd: String?
    var branch: String?
    var name: String?
    var createdAt: Date?
    var updatedAt: Date?
}

enum CopilotWorkspaceReader {
    private static let allowlistedKeys: Set<String> = [
        "id", "cwd", "branch", "name", "created_at", "updated_at",
    ]

    static func loadAllowlisted(url: URL, cap: Int) -> CopilotWorkspaceSnapshot? {
        guard let data = try? readPrefix(url: url, cap: cap),
              let text = String(data: data, encoding: .utf8) else { return nil }

        var snapshot = CopilotWorkspaceSnapshot()
        var found = false
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            guard allowlistedKeys.contains(key) else { continue }
            let value = String(line[line.index(after: colon)...])
                .trimmingCharacters(in: .whitespaces)
                .trimmingQuotes()
            guard !value.isEmpty else { continue }
            found = true
            switch key {
            case "id": snapshot.id = value
            case "cwd": snapshot.cwd = value
            case "branch": snapshot.branch = value
            case "name": snapshot.name = value
            case "created_at": snapshot.createdAt = ISO8601.date(from: value)
            case "updated_at": snapshot.updatedAt = ISO8601.date(from: value)
            default: break
            }
        }
        return found ? snapshot : nil
    }

    private static func readPrefix(url: URL, cap: Int) throws -> Data {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        return try fh.read(upToCount: cap) ?? Data()
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }

    func trimmingQuotes() -> String {
        var value = self
        if (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")) {
            value = String(value.dropFirst().dropLast())
        }
        return value
    }
}