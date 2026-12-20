import Foundation

private func isOnMainThread() -> Bool {
    Thread.isMainThread
}

private struct ThreadProbe: Codable, Equatable {
    let value: String
    let decodedOnMainThread: Bool

    init(value: String) {
        self.value = value
        self.decodedOnMainThread = false
    }

    enum CodingKeys: String, CodingKey {
        case value
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.value = try container.decode(String.self, forKey: .value)
        self.decodedOnMainThread = Thread.isMainThread
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(value, forKey: .value)
    }
}

/// Mirrors AGYStore's generation-token guards so stale async cache completions
/// can be verified deterministically without UIKit dependencies.
@MainActor
private final class HydrationGuardHarness {
    let cache: NativeCache
    var epoch = UUID()
    var selectionEpoch = UUID()
    var draftEpoch = UUID()
    var sessionsGeneration = 0
    var networkSnapshotEpoch: UUID?
    var sessions: [AGYSession] = []
    var selected: AGYSession?
    var draft = ""
    var references: [AGYFileEntry] = []

    init(cache: NativeCache) {
        self.cache = cache
    }

    func hydrateInitial() -> Task<Void, Never> {
        let account = epoch
        let selection = selectionEpoch
        let draftToken = draftEpoch
        let sessionsGen = sessionsGeneration
        return Task { [weak self] in
            guard let self else { return }
            async let savedDraft = self.cache.readAsync("draft-new", as: String.self)
            async let savedRefs = self.cache.readAsync("references-draft-new", as: [AGYFileEntry].self)
            async let savedSessions = self.cache.readAsync("sessions", as: [AGYSession].self)
            let (loadedDraft, loadedRefs, loadedSessions) = await (savedDraft, savedRefs, savedSessions)
            guard !Task.isCancelled, self.epoch == account else { return }
            if self.sessionsGeneration == sessionsGen, self.sessions.isEmpty, let loadedSessions, !loadedSessions.isEmpty {
                self.sessions = loadedSessions
            }
            guard self.selectionEpoch == selection, self.selected == nil, self.draftEpoch == draftToken else { return }
            if self.draft.isEmpty, let loadedDraft, !loadedDraft.isEmpty {
                self.draft = loadedDraft
            }
            if self.references.isEmpty, let loadedRefs, !loadedRefs.isEmpty {
                self.references = loadedRefs
            }
        }
    }

    func hydrateSelection(id: String) -> Task<Void, Never> {
        selectionEpoch = UUID()
        let token = selectionEpoch
        let account = epoch
        let draftToken = draftEpoch
        selected = nil
        draft = ""
        references = []
        let targetDraftKey = "draft-" + id
        return Task { [weak self] in
            guard let self else { return }
            async let cachedSession = self.cache.readAsync("session-" + id, as: AGYSession.self)
            async let cachedDraft = self.cache.readAsync(targetDraftKey, as: String.self)
            async let cachedRefs = self.cache.readAsync("references-" + targetDraftKey, as: [AGYFileEntry].self)
            let (loadedSession, loadedDraft, loadedRefs) = await (cachedSession, cachedDraft, cachedRefs)
            guard !Task.isCancelled, self.selectionEpoch == token, self.epoch == account else { return }
            if self.networkSnapshotEpoch != token, let cached = loadedSession {
                self.selected = cached
            }
            if self.draftEpoch == draftToken {
                if self.draft.isEmpty, let loadedDraft, !loadedDraft.isEmpty {
                    self.draft = loadedDraft
                }
                if self.references.isEmpty, let loadedRefs, !loadedRefs.isEmpty {
                    self.references = loadedRefs
                }
            }
        }
    }
}

private func makeSession(id: String, revision: Int, messageCount: Int = 1, payloadSize: Int = 64) -> AGYSession {
    let chunk = String(repeating: "x", count: payloadSize)
    let messages = (0..<messageCount).map { idx in
        AGYMessage(
            id: "\(id)-msg-\(idx)",
            role: idx % 2 == 0 ? "user" : "assistant",
            text: chunk,
            tools: idx % 2 == 1 ? [
                AGYTool(
                    id: "\(idx)",
                    name: "run_command",
                    state: "done",
                    parameters: .object(["cmd": .string("echo \(idx)")]),
                    output: chunk,
                    isError: false
                )
            ] : nil,
            attachments: nil,
            steps: nil,
            finalText: nil,
            guidance: nil
        )
    }
    return AGYSession(
        id: id,
        name: "Session \(id)",
        cwd: "/work/project",
        model: "gemini-high",
        mode: "plan",
        modified: 1_700_000_000,
        running: false,
        conversationID: "conv-\(id)",
        error: "",
        revision: revision,
        messages: messages,
        baseModel: "gemini",
        effort: "high",
        approvalMode: "review",
        approvals: nil,
        inbox: nil
    )
}

@main struct NativeCacheTests {
    @MainActor
    static func main() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("NativeCacheTests-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }

        let cache = NativeCache(folder: root)

        // 1. Verify readAsync decodes off @MainActor and resumes on @MainActor.
        cache.write(ThreadProbe(value: "off-main"), key: "thread-probe")
        let asyncProbe = await cache.readAsync("thread-probe", as: ThreadProbe.self)
        precondition(isOnMainThread(), "readAsync must resume on @MainActor")
        precondition(asyncProbe?.value == "off-main", "readAsync must decode written value")
        precondition(asyncProbe?.decodedOnMainThread == false, "readAsync must decode off @MainActor on ioQueue")
        let syncProbe = cache.read("thread-probe", as: ThreadProbe.self)
        precondition(syncProbe?.decodedOnMainThread == true, "Synchronous read baseline runs on @MainActor")

        // 2. Verify strict serial FIFO ordering behind write, remove, and clear.
        for i in 0..<25 {
            cache.write("value-\(i)", key: "ordered-key")
        }
        let latest = await cache.readAsync("ordered-key", as: String.self)
        precondition(latest == "value-24", "readAsync must observe the latest queued write in FIFO order")

        cache.remove("ordered-key")
        let afterRemove = await cache.readAsync("ordered-key", as: String.self)
        precondition(afterRemove == nil, "readAsync must observe queued remove")

        cache.write("a", key: "clear-1")
        cache.write("b", key: "clear-2")
        cache.clear()
        let afterClear1 = await cache.readAsync("clear-1", as: String.self)
        let afterClear2 = await cache.readAsync("clear-2", as: String.self)
        precondition(afterClear1 == nil && afterClear2 == nil, "readAsync must observe queued clear")

        // 3. Verify missing keys, corrupt JSON, and type mismatches return nil safely.
        let missing = await cache.readAsync("does-not-exist", as: String.self)
        precondition(missing == nil, "Missing key must return nil")

        let corruptKey = "corrupt-session"
        let encodedName = Data(corruptKey.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        let corruptURL = root.appendingPathComponent(String(encodedName.prefix(220)) + ".json")
        try Data("{not valid json".utf8).write(to: corruptURL)
        let corrupt = await cache.readAsync(corruptKey, as: AGYSession.self)
        precondition(corrupt == nil, "Corrupt JSON file must return nil without crashing")

        cache.write("plain-string", key: "wrong-type")
        let mismatched = await cache.readAsync("wrong-type", as: [AGYFileEntry].self)
        precondition(mismatched == nil, "Type mismatch must return nil")

        // 4. Verify generation-token guards ignore stale async completions.
        let cachedA = makeSession(id: "sess-a", revision: 1)
        let networkA = makeSession(id: "sess-a", revision: 5)
        let ref = AGYFileEntry(name: "README.md", path: "/work/project/README.md", directory: false, size: 128, modified: 1_700_000_000)
        cache.write(cachedA, key: "session-sess-a")
        cache.write("cached draft a", key: "draft-sess-a")
        cache.write([ref], key: "references-draft-sess-a")
        cache.write([cachedA], key: "sessions")
        cache.write("cached home draft", key: "draft-new")
        cache.write([ref], key: "references-draft-new")

        // 4a. Stale selectionEpoch drops cached session & draft.
        let harness1 = HydrationGuardHarness(cache: cache)
        let staleSelectTask = harness1.hydrateSelection(id: "sess-a")
        harness1.selectionEpoch = UUID()
        await staleSelectTask.value
        precondition(harness1.selected == nil && harness1.draft.isEmpty && harness1.references.isEmpty, "Stale selectionEpoch must drop cached selection")

        // 4b. Stale epoch (account switch) drops initial hydration.
        let harness2 = HydrationGuardHarness(cache: cache)
        let staleEpochTask = harness2.hydrateInitial()
        harness2.epoch = UUID()
        await staleEpochTask.value
        precondition(harness2.sessions.isEmpty && harness2.draft.isEmpty && harness2.references.isEmpty, "Stale epoch must drop initial hydration")

        // 4c. Network snapshot arriving first prevents cached AGYSession from overwriting it,
        //     while still allowing empty local draft & references to hydrate.
        let harness3 = HydrationGuardHarness(cache: cache)
        let networkWinsTask = harness3.hydrateSelection(id: "sess-a")
        harness3.networkSnapshotEpoch = harness3.selectionEpoch
        harness3.selected = networkA
        await networkWinsTask.value
        precondition(harness3.selected?.revision == 5, "Fresher network snapshot must not be overwritten by slower cache read")
        precondition(harness3.draft == "cached draft a" && harness3.references == [ref], "Local draft and references still hydrate when empty")

        // 4d. User composer edit (non-empty draft / draftEpoch bump) is never clobbered.
        let harness4 = HydrationGuardHarness(cache: cache)
        let userEditTask = harness4.hydrateInitial()
        harness4.draft = "user typing now"
        harness4.draftEpoch = UUID()
        await userEditTask.value
        precondition(harness4.draft == "user typing now", "Late cached draft must not clobber user input")

        // 4e. Completed server reload() prevents cached sessions from overwriting fresh server list.
        let harness5 = HydrationGuardHarness(cache: cache)
        let reloadWinsTask = harness5.hydrateInitial()
        harness5.sessionsGeneration &+= 1
        harness5.sessions = []
        await reloadWinsTask.value
        precondition(harness5.sessions.isEmpty, "Late cached sessions must not overwrite completed server reload")

        // 5. Measure main-thread dispatch time against a multi-megabyte cached AGYSession.
        let largeSession = makeSession(id: "large", revision: 42, messageCount: 60, payloadSize: 32_768)
        cache.write(largeSession, key: "session-large")
        let flushed = await cache.readAsync("session-large", as: AGYSession.self)
        precondition(flushed?.id == "large" && flushed?.messages?.count == 60, "Large session must round-trip cleanly")

        let syncStart = ProcessInfo.processInfo.systemUptime
        let syncLoaded = cache.read("session-large", as: AGYSession.self)
        let syncMs = (ProcessInfo.processInfo.systemUptime - syncStart) * 1000.0
        precondition(syncLoaded?.id == "large")

        let asyncDispatchStart = ProcessInfo.processInfo.systemUptime
        let asyncTask = Task { await cache.readAsync("session-large", as: AGYSession.self) }
        let asyncDispatchMs = (ProcessInfo.processInfo.systemUptime - asyncDispatchStart) * 1000.0
        let asyncLoaded = await asyncTask.value
        precondition(asyncLoaded?.id == "large" && asyncLoaded?.revision == 42)

        print(String(format: "NativeCache async tests passed (large session main-thread sync=%.2f ms vs async-dispatch=%.3f ms)", syncMs, asyncDispatchMs))
    }
}
