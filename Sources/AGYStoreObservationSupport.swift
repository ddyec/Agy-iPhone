import Foundation

enum AGYConnectionURLCache {
    static let account = "connection"

    static func load(read: (String) -> Data?) -> String {
        guard let data = read(account),
              let credentials = try? JSONDecoder().decode(AGYCredentials.self, from: data) else {
            return ""
        }
        return credentials.url.absoluteString
    }
}

enum AGYStreamSnapshotPolicy {
    static func connectionStatus(for snapshot: AGYSession) -> String {
        if snapshot.approvals?.isEmpty == false {
            return "等待你审批"
        }
        return snapshot.running ? "AGY 正在运行" : "已就绪"
    }
}
