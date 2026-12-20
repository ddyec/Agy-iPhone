import Foundation
import Observation

private final class Counter: @unchecked Sendable {
    var value = 0
}

@Observable
private final class TestObservableStore {
    var tab = 0
    var chatPath: [String] = []
    var sessions: [AGYSession] = []
    var roots: [String] = ["/workspace"]
    var connection = "尚未连接"
    private(set) var storedURL = ""
    private(set) var selectedSessionID: String?
    var selected: AGYSession? {
        didSet {
            let nextID = selected?.id
            if selectedSessionID != nextID {
                selectedSessionID = nextID
            }
        }
    }
    @ObservationIgnored var lastRevision = -1

    init(readKeychain: (String) -> Data?) {
        storedURL = AGYConnectionURLCache.load(read: readKeychain)
    }

    func connect(_ credentials: AGYCredentials) {
        storedURL = credentials.url.absoluteString
        connection = "已就绪"
    }

    func disconnect() {
        storedURL = ""
        selected = nil
        connection = "尚未连接"
    }

    func applyStreamSnapshot(_ snapshot: AGYSession) {
        guard selected?.id == snapshot.id else { return }
        if let current = selected, snapshot.revision <= current.revision { return }
        selected = snapshot
        lastRevision = snapshot.revision
        let nextConnection = AGYStreamSnapshotPolicy.connectionStatus(for: snapshot)
        if connection != nextConnection {
            connection = nextConnection
        }
    }
}

@main struct AGYStoreObservationTests {
    static func main() throws {
        let initialCredentials = AGYCredentials(
            url: URL(string: "https://agy.example.com")!,
            token: String(repeating: "a", count: 32)
        )
        let encodedCredentials = try JSONEncoder().encode(initialCredentials)
        let keychainReads = Counter()
        let reader: (String) -> Data? = { account in
            precondition(account == AGYConnectionURLCache.account)
            keychainReads.value += 1
            return encodedCredentials
        }

        let store = TestObservableStore(readKeychain: reader)
        precondition(keychainReads.value == 1, "init should read Keychain once")
        precondition(store.storedURL == "https://agy.example.com", "init should cache storedURL")

        // Repeated reads of storedURL must never invoke Keychain again.
        for _ in 0..<25 {
            precondition(store.storedURL == "https://agy.example.com")
        }
        precondition(keychainReads.value == 1, "reading storedURL must not trigger Keychain reads")

        func makeSession(id: String = "s1", revision: Int, running: Bool = true, approvals: [AGYApproval]? = nil) -> AGYSession {
            AGYSession(
                id: id,
                name: "Test",
                cwd: "/workspace",
                model: "gemini-high",
                mode: "plan",
                modified: Double(revision),
                running: running,
                conversationID: "conv-1",
                error: "",
                revision: revision,
                messages: nil,
                baseModel: "gemini",
                effort: "high",
                approvalMode: "review",
                approvals: approvals,
                inbox: nil
            )
        }

        store.selected = makeSession(revision: 1, running: true)
        store.connection = AGYStreamSnapshotPolicy.connectionStatus(for: store.selected!)
        precondition(store.selectedSessionID == "s1")
        precondition(store.connection == "AGY 正在运行")

        // Track unrelated properties read by AGYRootContent, AGYChat, AGYFiles, AGYHistory, AGYSettings.
        let unrelatedInvalidations = Counter()
        let selectedInvalidations = Counter()

        withObservationTracking {
            _ = store.selectedSessionID
            _ = store.connection
            _ = store.storedURL
            _ = store.roots
            _ = store.sessions
            _ = store.tab
            _ = store.chatPath
        } onChange: {
            unrelatedInvalidations.value += 1
        }

        withObservationTracking {
            _ = store.selected
        } onChange: {
            selectedInvalidations.value += 1
        }

        // Simulate streaming ticks with unchanged session ID and unchanged status.
        for rev in 2...10 {
            store.applyStreamSnapshot(makeSession(revision: rev, running: true))
        }

        precondition(selectedInvalidations.value == 1, "selected observer should be notified on streaming snapshot")
        precondition(unrelatedInvalidations.value == 0, "streaming ticks must not invalidate unrelated observers")
        precondition(keychainReads.value == 1, "streaming ticks must never read Keychain")

        // Changing approval status should notify connection observers.
        let connectionInvalidations = Counter()
        withObservationTracking {
            _ = store.connection
        } onChange: {
            connectionInvalidations.value += 1
        }
        let approval = AGYApproval(id: "ap1", sessionID: "s1", tool: "bash", parameters: .object([:]), createdAt: 1, expiresAt: 100)
        store.applyStreamSnapshot(makeSession(revision: 11, running: true, approvals: [approval]))
        precondition(store.connection == "等待你审批")
        precondition(connectionInvalidations.value == 1, "status change should notify connection observer")

        // Completing the run transitions status to ready.
        store.applyStreamSnapshot(makeSession(revision: 12, running: false))
        precondition(store.connection == "已就绪")

        // Changing session ID should notify selectedSessionID observers.
        let sessionIDInvalidations = Counter()
        withObservationTracking {
            _ = store.selectedSessionID
        } onChange: {
            sessionIDInvalidations.value += 1
        }
        store.selected = makeSession(id: "s2", revision: 1, running: false)
        precondition(store.selectedSessionID == "s2")
        precondition(sessionIDInvalidations.value == 1, "switching sessions should notify selectedSessionID observer")

        // connect(_:) and disconnect() keep storedURL synchronized without extra Keychain reads.
        let updatedCredentials = AGYCredentials(
            url: URL(string: "https://new-host.example.com")!,
            token: String(repeating: "b", count: 32)
        )
        store.connect(updatedCredentials)
        precondition(store.storedURL == "https://new-host.example.com")
        store.disconnect()
        precondition(store.storedURL.isEmpty)
        precondition(store.selectedSessionID == nil)
        precondition(keychainReads.value == 1, "connect/disconnect must not re-read Keychain")

        print("AGYStore observation tracking and cached credential checks passed")
    }
}
