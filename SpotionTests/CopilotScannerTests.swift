import Foundation
import Testing

@Suite struct CopilotScannerTests {
    static let uuid = "37820960-9057-4bd4-9c9f-47cfa12b9bf0"

    static func sessionStart(
        id: String = uuid,
        cwd: String = "/tmp/copilot-proj",
        branch: String = "feat/index",
        version: Int = 1
    ) -> String {
        """
        {"id":"11111111-1111-4111-8111-111111111111","parentId":null,"timestamp":"2026-08-05T10:08:52.613Z","type":"session.start","data":{"sessionId":"\(id)","version":\(version),"startTime":"2026-08-05T10:08:50.000Z","context":{"cwd":"\(cwd)","branch":"\(branch)"}}}
        """
    }

    static func userMessage(_ text: String) -> String {
        """
        {"id":"22222222-2222-4222-8222-222222222222","parentId":"11111111-1111-4111-8111-111111111111","timestamp":"2026-08-05T10:08:54.000Z","type":"user.message","data":{"content":"\(text)"}}
        """
    }

    static func assistantMessage(_ text: String) -> String {
        """
        {"id":"33333333-3333-4333-8333-333333333333","parentId":"22222222-2222-4222-8222-222222222222","timestamp":"2026-08-05T10:08:55.000Z","type":"assistant.message","data":{"content":"\(text)"}}
        """
    }

    private func writeSession(
        home: URL,
        id: String = uuid,
        events: String,
        workspace: String? = nil
    ) throws -> URL {
        let dir = home.appendingPathComponent("session-state/\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let eventsURL = dir.appendingPathComponent("events.jsonl")
        try TestSupport.write(events, to: eventsURL)
        if let workspace {
            try TestSupport.write(workspace, to: dir.appendingPathComponent("workspace.yaml"))
        }
        return eventsURL
    }

    private func makeScanner(home: URL) -> CopilotScanner {
        CopilotScanner(copilotHome: home)
    }

    @Test func parsesValidSessionOnce() throws {
        let home = try TestSupport.makeTempDir()
        _ = try writeSession(
            home: home,
            events: [Self.sessionStart(), Self.userMessage("fix login bug")].joined(separator: "\n") + "\n",
            workspace: """
            id: \(Self.uuid)
            cwd: /tmp/copilot-proj
            branch: feat/index
            name: Auth cleanup
            updated_at: 2026-08-05T10:09:00.000Z
            """
        )
        let scanner = makeScanner(home: home)
        let files = try #require(scanner.enumerateFiles())
        #expect(files.count == 1)
        let record = try #require(scanner.parse(files[0]).record)
        #expect(record.id == "copilot:\(Self.uuid)")
        #expect(record.sessionID == Self.uuid)
        #expect(record.cwd == "/tmp/copilot-proj")
        #expect(record.gitBranch == "feat/index")
        #expect(record.firstPrompt == "fix login bug")
        #expect(record.fallbackTitle == "Auth cleanup")
        #expect(record.laterPromptSnippets.isEmpty)

        let second = scanner.parse(files[0]).record
        #expect(second?.id == record.id)
    }

    @Test func emptyResumeArtifactDoesNotEnumerate() throws {
        let home = try TestSupport.makeTempDir()
        let dir = home.appendingPathComponent("session-state/\(Self.uuid)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let scanner = makeScanner(home: home)
        #expect(scanner.enumerateFiles() == [])
        #expect(scanner.parse(ScannedFile(path: dir.appendingPathComponent("events.jsonl").path, mtime: Date(), size: 0)).record == nil)
    }

    @Test func emptyEventsFileIsUnusableNotIndexed() throws {
        let home = try TestSupport.makeTempDir()
        let events = try writeSession(home: home, events: "")
        let scanner = makeScanner(home: home)
        let file = try #require(scanner.enumerateFiles()?.first)
        #expect(
            URL(fileURLWithPath: file.path).standardizedFileURL
                == URL(fileURLWithPath: events.path).standardizedFileURL
        )
        #expect(scanner.parse(file).record == nil)
    }

    @Test func truncatedJSONLWithoutStartIsUnusable() throws {
        let home = try TestSupport.makeTempDir()
        _ = try writeSession(home: home, events: Self.userMessage("orphan prompt") + "\n")
        let scanner = makeScanner(home: home)
        let file = try #require(scanner.enumerateFiles()?.first)
        #expect(scanner.parse(file).record == nil)
    }

    @Test func partialWriteAndSchemaDriftStayFailClosed() throws {
        let home = try TestSupport.makeTempDir()
        _ = try writeSession(
            home: home,
            events: String(Self.sessionStart(version: 99).prefix(120)),
            workspace: "id: \(Self.uuid)\ncwd: /tmp/copilot-proj\n")
        let scanner = makeScanner(home: home)
        let file = try #require(scanner.enumerateFiles()?.first)
        #expect(scanner.parse(file).record == nil)

        let home2 = try TestSupport.makeTempDir()
        _ = try writeSession(home: home2, events: Self.sessionStart(version: 99) + "\n")
        let driftFile = try #require(makeScanner(home: home2).enumerateFiles()?.first)
        #expect(makeScanner(home: home2).parse(driftFile).record == nil)
    }

    @Test func privacyExcludesAssistantAndHonorsLaterPromptOptIn() throws {
        let home = try TestSupport.makeTempDir()
        _ = try writeSession(
            home: home,
            events: [
                Self.sessionStart(),
                Self.userMessage("first prompt"),
                Self.assistantMessage("SECRET_ASSISTANT"),
                Self.userMessage("later prompt one"),
            ].joined(separator: "\n") + "\n"
        )
        let scanner = makeScanner(home: home)
        let file = try #require(scanner.enumerateFiles()?.first)
        let record = try #require(scanner.parse(file, includeLaterPrompts: true).record)
        #expect(record.laterPromptSnippets == ["later prompt one"])
        let description = record.spotlightContentDescription(includeLaterPrompts: true)
        #expect(!description.contains("SECRET_ASSISTANT"))
    }

    @Test func duplicateScansKeepStableIdentifier() async throws {
        let home = try TestSupport.makeTempDir()
        let eventsURL = try writeSession(
            home: home,
            events: [Self.sessionStart(), Self.userMessage("stable")].joined(separator: "\n") + "\n"
        )
        let store = SessionStore(
            cacheURL: home.appendingPathComponent("cache.json"),
            codexScanner: nil,
            claudeScanner: nil,
            copilotScanner: CopilotScanner(copilotHome: home))
        await store.bootstrap()
        let first = await store.refresh(enabledAgents: [.copilot])
        #expect(first.upserts.count == 1)
        #expect(first.upserts[0].id == "copilot:\(Self.uuid)")
        await store.markIndexed(first)

        try TestSupport.write(
            [
                Self.sessionStart(),
                Self.userMessage("stable"),
                Self.userMessage("grown log line"),
            ].joined(separator: "\n") + "\n",
            to: eventsURL
        )
        let second = await store.refresh(enabledAgents: [.copilot])
        #expect(second.upserts.count == 1)
        #expect(second.upserts[0].id == "copilot:\(Self.uuid)")
        #expect(second.deletedIDs.isEmpty)
    }

    @Test func disableRemovesWithoutTouchingSourceAndReenableConverges() async throws {
        let home = try TestSupport.makeTempDir()
        _ = try writeSession(
            home: home,
            events: [Self.sessionStart(), Self.userMessage("resume me")].joined(separator: "\n") + "\n"
        )
        let store = SessionStore(
            cacheURL: home.appendingPathComponent("cache.json"),
            codexScanner: nil,
            claudeScanner: nil,
            copilotScanner: CopilotScanner(copilotHome: home))
        await store.bootstrap()
        let enabled = await store.refresh(enabledAgents: [.copilot])
        await store.markIndexed(enabled)

        let disabled = await store.refresh(enabledAgents: [])
        #expect(disabled.deletedIDs == ["copilot:\(Self.uuid)"])

        let eventsPath = home.appendingPathComponent("session-state/\(Self.uuid)/events.jsonl").path
        #expect(FileManager.default.fileExists(atPath: eventsPath))

        let reenabled = await store.refresh(enabledAgents: [.copilot])
        #expect(reenabled.upserts.count == 1)
        #expect(reenabled.deletedIDs.isEmpty)
    }

    @Test func cacheMigrationBumpsVersionForCopilotAdapter() async throws {
        let home = try TestSupport.makeTempDir()
        let cacheURL = home.appendingPathComponent("cache.json")
        let legacy = ScanCache(version: 10)
        let data = try JSONEncoder().encode(legacy)
        try data.write(to: cacheURL)

        let store = SessionStore(
            cacheURL: cacheURL,
            codexScanner: nil,
            claudeScanner: nil,
            copilotScanner: CopilotScanner(copilotHome: home))
        await store.bootstrap()
        #expect(await store.consumePendingFullRebuild())
    }

    @Test func resumeCommandShellQuotingAndMissingDirectory() throws {
        let record = SessionRecord(
            id: "copilot:\(Self.uuid)",
            agent: .copilot,
            sessionID: Self.uuid,
            fallbackTitle: nil,
            firstPrompt: "x",
            laterPromptSnippets: [],
            cwd: "/tmp/A project's worktree",
            projectName: "worktree",
            gitBranch: nil,
            startedAt: nil,
            lastActivityAt: Date(),
            filePath: "/tmp/events.jsonl",
            fileSize: 1
        )
        let command = try SessionLaunchCommand.resume(
            record,
            binary: "/tmp/Agent tools/copilot",
            existingDirectory: record.cwd
        )
        #expect(command.contains("--resume='\(Self.uuid)'"))
        #expect(command.contains("cd '/tmp/A project'\\''s worktree'"))

        #expect(throws: SessionLaunchCommand.MissingDirectoryError(path: record.cwd)) {
            try SessionLaunchCommand.resume(
                record, binary: "/opt/homebrew/bin/copilot", existingDirectory: nil)
        }
    }

    @Test func binaryResolverFindsCopilotOverride() throws {
        let resolver = AgentBinaryResolver(
            overridePath: { agent in agent == .copilot ? "~/bin/copilot" : nil },
            homeDirectory: "/Users/test",
            searchPath: nil,
            executableCheck: { $0 == "/Users/test/bin/copilot" },
            shellLookup: { _ in nil }
        )
        #expect(try resolver.resolve(.copilot) == "/Users/test/bin/copilot")
    }

    @Test func watcherPathsIncludeCopilotSessionState() {
        let paths = SessionWatchPaths.all(home: URL(fileURLWithPath: "/Users/tester"))
        #expect(paths.contains("/Users/tester/.copilot/session-state"))
    }

    @Test func unreadableRootYieldsNilEnumeration() throws {
        let home = try TestSupport.makeTempDir()
        let root = home.appendingPathComponent("session-state")
        try Data().write(to: root)
        let scanner = makeScanner(home: home)
        #expect(scanner.enumerateFiles() == nil)
    }

    @Test func directoryDisappearanceDeletesIndexedSession() async throws {
        let home = try TestSupport.makeTempDir()
        let eventsURL = try writeSession(
            home: home,
            events: [Self.sessionStart(), Self.userMessage("gone")].joined(separator: "\n") + "\n"
        )
        let store = SessionStore(
            cacheURL: home.appendingPathComponent("cache.json"),
            codexScanner: nil,
            claudeScanner: nil,
            copilotScanner: CopilotScanner(copilotHome: home))
        await store.bootstrap()
        let initial = await store.refresh(enabledAgents: [.copilot])
        await store.markIndexed(initial)

        try FileManager.default.removeItem(at: eventsURL.deletingLastPathComponent())
        let removed = await store.refresh(enabledAgents: [.copilot])
        #expect(removed.deletedIDs == ["copilot:\(Self.uuid)"])
    }
}