import Foundation

struct AGYModel: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    var family: String { name.components(separatedBy: " (").first ?? name }
}
struct AGYAttachment: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let mime: String
    let size: Int
    var path: String?
}
struct AGYModelVariant: Codable, Hashable { let id: String; let effort: String }
struct AGYModelFamily: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let variants: [AGYModelVariant]
    let efforts: [String]
    let defaultEffort: String
}
enum AGYThinking {
    static func title(_ value: String) -> String {
        ["low": "低", "medium": "中", "high": "高", "xhigh": "更高", "max": "最高", "": "由模型决定"][value] ?? value
    }
}
enum AGYApprovalMode: String, CaseIterable, Identifiable {
    case review, turbo
    var id: String { rawValue }
    var title: String { self == .review ? "Restriction Mode · 逐项审批" : "Turbo Mode · 自动执行" }
    var detail: String { self == .review ? "每次工具操作都等待你的允许或拒绝，包括读取文件。审批超时或断开时拒绝执行。" : "无需逐项审批即可读写文件、执行命令和使用工具；服务器明确禁止的规则仍有效。" }
}
struct AGYApproval: Codable, Identifiable, Equatable {
    let id: String
    let sessionID: String
    let tool: String
    let parameters: WireValue
    let createdAt: Double
    let expiresAt: Double
}
struct AGYGuidance: Codable, Equatable { let id: String; let index: Int; let text: String }
struct AGYInboxItem: Codable, Identifiable, Equatable {
    let id: String
    let sessionID: String
    let delivery: String
    let status: String
    let text: String
    let createdAt: Double
    let error: String
    let attachmentCount: Int
    var pending: Bool { ["pending", "held", "unknown", "dispatching", "running"].contains(status) }
    var visibleInComposer: Bool {
        ["pending", "held", "unknown"].contains(status)
    }
    var label: String {
        switch status {
        case "pending": return delivery == "steer" ? "等待下一次思考生效" : "已排队 · 本轮结束后发送"
        case "delivered": return "引导已递交"
        case "running": return "正在执行这条跟进"
        case "held": return "已暂停 · 等待你继续"
        case "unknown": return "递交结果待确认 · 请核对会话"
        case "done": return "该轮已结束"
        default: return "正在递交"
        }
    }
}
struct AGYResponseStep: Codable, Equatable { let index: Int; let text: String; var thinking: String? }
struct AGYLimits: Decodable {
    let fetchedAt: Double
    let source: String
    let groups: [AGYLimitGroup]
}
struct AGYLimitGroup: Decodable, Identifiable {
    let name: String
    var description: String?
    let buckets: [AGYLimitBucket]
    var id: String { name }
}
struct AGYLimitBucket: Decodable, Identifiable {
    let id: String
    let name: String
    var remaining_fraction: Double?
    var reset_time: String?
    var window: String?
    private static let isoFormatter = ISO8601DateFormatter()
    var reset: Date? { reset_time.flatMap { Self.isoFormatter.date(from: $0) } }
    var title: String { window == "5h" ? "5 小时额度" : window == "weekly" ? "每周额度" : name }
}
struct AGYTool: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let state: String
    let parameters: WireValue
    let output: String
    var isError: Bool?
}
struct AGYMessage: Codable, Identifiable, Equatable {
    let id: String
    let role: String
    let text: String
    var tools: [AGYTool]?
    var attachments: [AGYAttachment]?
    var steps: [AGYResponseStep]?
    var finalText: String?
    var guidance: [AGYGuidance]?
    var rendered: ChatMessage {
        var blocks: [WireValue] = [.object(["type": .string("text"), "text": .string(text)])]
        for a in attachments ?? [] {
            guard let path = a.path else { continue }
            let url = URL(fileURLWithPath: path).absoluteString
            if a.mime == "inode/directory" { blocks.append(.object(["type": .string("text"), "text": .string("@ " + a.name + "/")])) }
            else if a.mime.hasPrefix("image/") { blocks.append(.object(["type": .string("image"), "url": .string(url)])) }
            else { blocks.append(.object(["type": .string("text"), "text": .string("[\(a.name)](\(url))")])) }
        }
        return ChatMessage(id: id, value: .object(["role": .string(role), "content": .array(blocks)]))
    }
    var presented: [ChatMessage] {
        guard role == "assistant" else { return [rendered] }
        let orderedSteps = (steps ?? []).sorted { $0.index < $1.index }
        let lastTool = (tools ?? []).compactMap { Int($0.id) }.max() ?? -1
        // Old records lack finalText. Infer a final only when its matching text
        // follows every tool; never move an earlier summary past later actions.
        let lastResponse = orderedSteps.last
        let legacyFinal = finalText == nil && (orderedSteps.isEmpty || text != lastResponse?.text || (lastResponse?.index ?? -1) > lastTool)
        let answer = finalText ?? (legacyFinal ? text : "")
        let repeatedFinalIndex = orderedSteps.last.flatMap { step -> Int? in
            step.text.trimmingCharacters(in: .whitespacesAndNewlines) == answer.trimmingCharacters(in: .whitespacesAndNewlines) && step.index > lastTool ? step.index : nil
        }
        var middle: [(order: Int, rank: Int, message: ChatMessage)] = []
        for item in guidance ?? [] {
            middle.append((item.index, 1, ChatMessage(id: item.id, value: .object([
                "role": .string("user"), "presentationKind": .string("guidance"), "content": .string(item.text)]))))
        }
        for tool in tools ?? [] {
            // Keep tool parameters raw in `details` and format pretty JSON lazily
            // only when the user expands a tool row, avoiding O(N) JSONEncoder runs per frame.
            middle.append((Int(tool.id) ?? 0, 3, ChatMessage(id: id + "-tool-" + tool.id, value: .object([
                "role": .string("toolResult"), "toolName": .string(tool.name), "toolState": .string(tool.state), "details": tool.parameters,
                "toolOutput": .string(tool.output),
                "isError": .bool(tool.isError ?? false), "content": .string(tool.output)]))))
        }
        for step in orderedSteps {
            if let thinking = step.thinking, !thinking.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                middle.append((step.index, 0, ChatMessage(id: id + "-thinking-\(step.index)", value: .object([
                    "role": .string("assistant"), "presentationKind": .string("thinking"), "content": .string(thinking)]))))
            }
            guard !step.text.isEmpty, step.index != repeatedFinalIndex else { continue }
            middle.append((step.index, 2, ChatMessage(id: id + "-step-\(step.index)", value: .object([
                "role": .string("assistant"), "presentationKind": .string("summary"), "content": .string(step.text)]))))
        }
        let process = middle.enumerated().sorted {
            if $0.element.order != $1.element.order { return $0.element.order < $1.element.order }
            if $0.element.rank != $1.element.rank { return $0.element.rank < $1.element.rank }
            return $0.offset < $1.offset
        }.map { $0.element.message }
        guard !answer.isEmpty else { return process }
        var answerMessage = rendered
        if case .object(var fields) = answerMessage.value {
            var content = fields["content"]?.array ?? []
            if !content.isEmpty { content[0] = .object(["type": .string("text"), "text": .string(answer)]) }
            fields["content"] = .array(content); answerMessage.value = .object(fields)
        }
        return process + [answerMessage]
    }

}
struct AGYSession: Codable, Identifiable, Equatable {
    let id: String
    var name: String
    let cwd: String
    let model: String
    let mode: String
    let modified: Double
    let running: Bool
    let conversationID: String
    let error: String
    let revision: Int
    var messages: [AGYMessage]?
    var baseModel: String?
    var effort: String?
    var approvalMode: String?
    var approvals: [AGYApproval]?
    var inbox: [AGYInboxItem]?
}
struct AGYStatus: Decodable {
    let name: String
    let version: Int
    let roots: [String]
    let defaultModel: String
    var accountProfile: String?
    var capabilities: AGYCapabilities?
}
struct AGYCapabilities: Decodable { let separateEffort: Bool; let nativeApprovals: Bool; let artifacts: Bool; var fileBrowser: Bool?; var directoryMentions: Bool?; var queue: Bool?; var steering: Bool? }
struct AGYModels: Decodable { let models: [AGYModel]; var families: [AGYModelFamily]? }
struct AGYSessions: Decodable { let sessions: [AGYSession] }
struct AGYCredentials: Codable {
    let url: URL
    let token: String
    static func validated(_ rawURL: String, token: String) throws -> Self {
        guard let url = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "https", url.host != nil, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, ["", "/"].contains(url.path), token.count >= 32,
              !token.contains("\n"), !token.contains("\r") else { throw AGYError.message("请输入 HTTPS 服务器地址和完整连接密钥。") }
        return Self(url: url, token: token)
    }
}
enum AGYError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

extension Error {
    /// True when an async request or Swift Task was intentionally cancelled
    /// (e.g. pull-to-refresh restart, tab/view switch, or backgrounding) and
    /// should not surface a scary "已取消" error banner to the user.
    var isBenignCancellation: Bool {
        if self is CancellationError { return true }
        if let urlError = self as? URLError, urlError.code == .cancelled { return true }
        let nsError = self as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }
}

struct AGYFileEntry: Codable, Identifiable, Equatable {
    let name: String
    let path: String
    let directory: Bool
    let size: Int64
    let modified: Double
    var id: String { path }
}
struct AGYFileListing: Decodable {
    let root: String
    let path: String
    let entries: [AGYFileEntry]
}
