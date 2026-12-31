import Foundation

enum NativeOutputMode: String, CaseIterable, Identifiable {
    case original, steps, conclusion
    var id: String { rawValue }
    var title: String {
        switch self { case .original: return "原版"; case .steps: return "思考与执行"; case .conclusion: return "结论优先" }
    }
}

struct NativeSettledProcessSummary: Equatable {
    let title: String
    let detail: String
    let totalAdded: Int
    let totalRemoved: Int
    let editFileCount: Int
    let readCount: Int
    let commandCount: Int
    let searchCount: Int
    let otherToolCount: Int
    let thinkingCount: Int
    let failedCount: Int
    let totalToolCount: Int
}

struct NativeConversationTurn: Identifiable, Equatable {
    let id: String
    var user: ChatMessage?
    var process: [ChatMessage]
    var conclusion: ChatMessage?
    var running: Bool
    var sections: [NativeProcessSection] = []
    var thinkingMessages: [ChatMessage] = []
    var executionSections: [NativeProcessSection] = []
    var toolMessages: [ChatMessage] = []
    var fileChanges: [NativeFileDiffStat] = []
    var toolDiffCounts: [String: NativeDiffCounts] = [:]
    var surfacedToolSVGs: [String] = []
    var settledSummary: NativeSettledProcessSummary? = nil
    var fingerprint: Int = 0

    static func == (lhs: NativeConversationTurn, rhs: NativeConversationTurn) -> Bool {
        lhs.id == rhs.id && lhs.running == rhs.running && lhs.fingerprint == rhs.fingerprint
    }
}

struct NativeToolBrief: Equatable {
    let action: String
    let detail: String
    let icon: String

    var combined: String {
        detail.isEmpty ? action : "\(action) · \(detail)"
    }
}

enum NativeConversationPresentation {
    static func isTurnBoundary(_ message: ChatMessage) -> Bool {
        message.role == "user" && message.value["presentationKind"].string != "guidance"
    }

    static func buildTurn(_ group: [ChatMessage], active: Bool) -> NativeConversationTurn {
        precondition(!group.isEmpty, "Turn group must not be empty")
        let user = group.first?.role == "user" ? group.first : nil
        var process = user == nil ? group : Array(group.dropFirst())
        var finalMessage: ChatMessage?
        // Only the trailing assistant response after all tool results can be
        // final. Do not promote an earlier progress message or running text.
        if !active, let last = process.last, last.role == "assistant",
           !last.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !["summary", "thinking"].contains(last.value["presentationKind"].string),
           !last.content.contains(where: { $0["type"].string == "toolCall" }) {
            finalMessage = process.removeLast()
        }
        let sec = sections(process)
        let thinking = sec.filter { $0.kind == .thinking }.flatMap(\.messages)
        let exec = sec.filter { $0.kind != .thinking }
        let tools = exec.filter { $0.kind == .tools }.flatMap(\.messages)
        let diffResult = active
            ? (stats: [NativeFileDiffStat](), counts: [String: NativeDiffCounts]())
            : fileDiffStatsWithToolCounts(from: tools)
        let diffs = diffResult.stats
        let toolCounts = diffResult.counts
        let summary = (!active && !sec.isEmpty) ? summarizeSettled(sections: sec, fileChanges: diffs) : nil
        let svgs: [String]
        if active || tools.isEmpty {
            svgs = []
        } else {
            let conclusionText = finalMessage?.text ?? ""
            if conclusionText.lowercased().contains(".svg") {
                svgs = []
            } else {
                var seen = Set(NativeMediaReferences.svgs(conclusionText))
                var found: [String] = []
                for msg in tools {
                    for svg in NativeMediaReferences.writtenSVG(msg) where seen.insert(svg).inserted {
                        found.append(svg)
                    }
                }
                svgs = found
            }
        }
        var hasher = Hasher()
        hasher.combine(group.first!.id)
        hasher.combine(active)
        hasher.combine(user?.id)
        hasher.combine(user?.text.utf8.count ?? 0)
        hasher.combine(process.count)
        for item in process {
            hasher.combine(item.id)
            hasher.combine(item.value["toolState"].string)
            hasher.combine(item.value["isError"].bool)
            hasher.combine(item.value["toolOutput"].string.utf8.count)
            hasher.combine(item.text.utf8.count)
            if active {
                hasher.combine(item.text.suffix(24))
            }
        }
        hasher.combine(finalMessage?.id)
        hasher.combine(finalMessage?.text.utf8.count ?? 0)
        if let tail = finalMessage?.text.suffix(24) {
            hasher.combine(tail)
        }
        return NativeConversationTurn(
            id: group.first!.id,
            user: user,
            process: process,
            conclusion: finalMessage,
            running: active,
            sections: sec,
            thinkingMessages: thinking,
            executionSections: exec,
            toolMessages: tools,
            fileChanges: diffs,
            toolDiffCounts: toolCounts,
            surfacedToolSVGs: svgs,
            settledSummary: summary,
            fingerprint: hasher.finalize()
        )
    }

    static func turns(_ messages: [ChatMessage], live: ChatMessage?, running: Bool) -> [NativeConversationTurn] {
        var all = messages
        if let live { all.append(live) }
        var groups: [[ChatMessage]] = []
        for message in all {
            if groups.isEmpty || isTurnBoundary(message) { groups.append([]) }
            groups[groups.count - 1].append(message)
        }
        return groups.enumerated().map { index, group in
            buildTurn(group, active: running && index == groups.count - 1)
        }
    }

    static func step(_ message: ChatMessage) -> String {
        if message.value["isError"].bool || !message.value["errorMessage"].string.isEmpty { return "执行失败 · 展开查看详情" }
        if message.role == "toolResult" {
            return toolBrief(message).combined
        }
        if message.role == "bashExecution" {
            let cmd = compactCommand(message.value["command"].string)
            return cmd.isEmpty ? "执行命令" : "执行命令 · \(cmd)"
        }
        if let call = message.content.first(where: { $0["type"].string == "toolCall" }) {
            let name = call["name"].string.isEmpty ? "调用工具" : call["name"].string
            if message.text.isEmpty {
                return toolBrief(name: name, parameters: call["arguments"]).combined
            }
        }
        let text = message.text.components(separatedBy: "\n").first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.hasPrefix("```") })
        if let text { return String(text.trimmingCharacters(in: CharacterSet(charactersIn: "# *>-")).prefix(120)) }
        return message.content.contains(where: { $0["type"].string == "thinking" }) || message.value["presentationKind"].string == "thinking" ? "思考过程" : "处理步骤"
    }

    static func toolBrief(_ message: ChatMessage) -> NativeToolBrief {
        if let call = message.content.first(where: { $0["type"].string == "toolCall" }) {
            let name = call["name"].string.isEmpty ? call["toolName"].string : call["name"].string
            return toolBrief(name: name, parameters: call["arguments"])
        }
        return toolBrief(name: message.value["toolName"].string, parameters: message.value["details"])
    }

    private static let actionLabels: [String: (String, String)] = [
        "read": ("读取", "doc.text"),
        "read_file": ("读取", "doc.text"),
        "view_file": ("读取", "doc.text"),
        "write": ("写入", "square.and.pencil"),
        "write_file": ("写入", "square.and.pencil"),
        "write_to_file": ("写入", "square.and.pencil"),
        "edit": ("修改", "pencil.line"),
        "edit_file": ("修改", "pencil.line"),
        "replace_file_content": ("修改", "pencil.line"),
        "multi_replace_file_content": ("修改", "pencil.line"),
        "bash": ("命令", "terminal"),
        "run_command": ("命令", "terminal"),
        "grep": ("搜索内容", "doc.text.magnifyingglass"),
        "grep_search": ("搜索内容", "doc.text.magnifyingglass"),
        "find": ("查找文件", "folder.badge.questionmark"),
        "find_by_name": ("查找文件", "folder.badge.questionmark"),
        "list_dir": ("浏览目录", "folder"),
        "search_web": ("网页搜索", "globe"),
        "read_url_content": ("读取网页", "globe"),
        "invoke_subagent": ("子智能体", "person.2"),
        "define_subagent": ("定义子智能体", "person.badge.plus"),
        "manage_subagents": ("管理子智能体", "person.2"),
        "send_message": ("发送协作消息", "paperplane"),
        "manage_task": ("后台任务", "clock.arrow.circlepath"),
        "schedule": ("定时任务", "timer"),
        "ask_question": ("向你提问", "questionmark.bubble"),
        "run_workflow": ("运行工作流", "flowchart"),
        "swarm": ("协作编队", "person.3"),
        "update_steps": ("更新步骤", "checklist"),
        "mcp_agy-connected-devices_connected_device_inspect": ("本机设备探测", "laptopcomputer"),
        "mcp_agy-connected-devices_connected_device_build": ("本机构建执行", "hammer.fill")
    ]
    private static let whitespaceRegex = try! NSRegularExpression(pattern: #"\s+"#)

    static func toolBrief(name rawName: String, parameters: WireValue) -> NativeToolBrief {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let (action, icon): (String, String)
        if let mapped = actionLabels[name] {
            (action, icon) = mapped
        } else if name.lowercased().hasPrefix("mcp_") {
            (action, icon) = formatMcpToolAction(name)
        } else {
            (action, icon) = (name.isEmpty ? "工具执行" : name, "wrench.and.screwdriver")
        }

        if let summary = firstNonEmpty(parameters, keys: ["toolSummary", "Description"]),
           name == "run_command" || name == "run_workflow" || name.lowercased().hasPrefix("mcp_") {
            if name == "run_command", let cmd = firstNonEmpty(parameters, keys: ["CommandLine", "command"]) {
                let shortCmd = compactCommand(cmd, limit: 38)
                return NativeToolBrief(action: action, detail: shortCmd.isEmpty ? truncate(summary, 52) : "\(truncate(summary, 28)) (\(shortCmd))", icon: icon)
            }
            return NativeToolBrief(action: action, detail: truncate(summary, 56), icon: icon)
        }

        if let path = firstNonEmpty(parameters, keys: ["Path", "TargetFile", "AbsolutePath", "path", "file_path", "DirectoryPath", "SearchPath", "Cwd"]) {
            let short = compactPath(path)
            if let start = positiveInt(parameters["StartLine"]), let end = positiveInt(parameters["EndLine"]) {
                return NativeToolBrief(action: action, detail: "\(short) #L\(start)-\(end)", icon: icon)
            } else if let start = positiveInt(parameters["StartLine"]) {
                return NativeToolBrief(action: action, detail: "\(short) #L\(start)+", icon: icon)
            }
            return NativeToolBrief(action: action, detail: short, icon: icon)
        }

        if let cmd = firstNonEmpty(parameters, keys: ["CommandLine", "command", "cmd"]) {
            return NativeToolBrief(action: action, detail: compactCommand(cmd), icon: icon)
        }

        if let query = firstNonEmpty(parameters, keys: ["query", "Query", "Pattern", "pattern"]) {
            return NativeToolBrief(action: action, detail: truncate(query, 54), icon: icon)
        }

        if let url = firstNonEmpty(parameters, keys: ["Url", "url"]) {
            return NativeToolBrief(action: action, detail: truncate(url, 54), icon: icon)
        }

        if let role = firstNonEmpty(parameters, keys: ["Role", "TypeName", "Name"]) {
            return NativeToolBrief(action: action, detail: truncate(role, 48), icon: icon)
        }

        if let taskAction = firstNonEmpty(parameters, keys: ["Action", "action"]) {
            let tid = firstNonEmpty(parameters, keys: ["TaskId", "name"]) ?? ""
            return NativeToolBrief(action: action, detail: tid.isEmpty ? taskAction : "\(taskAction) · \(truncate(tid, 28))", icon: icon)
        }

        if let fallbackSummary = firstNonEmpty(parameters, keys: ["toolSummary", "Description", "subdirectory"]) {
            return NativeToolBrief(action: action, detail: truncate(fallbackSummary, 56), icon: icon)
        }

        return NativeToolBrief(action: action, detail: "", icon: icon)
    }

    private static func formatMcpToolAction(_ rawName: String) -> (String, String) {
        let rest = String(rawName.dropFirst(4))
        let toolPart: String
        if let sep = rest.firstIndex(of: "_") {
            let after = rest.index(after: sep)
            toolPart = after < rest.endIndex ? String(rest[after...]) : rest
        } else {
            toolPart = rest
        }
        let readable = toolPart.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return (readable.isEmpty ? "MCP 工具" : "MCP · \(truncate(readable, 24))", "puzzlepiece.extension")
    }

    private static func firstNonEmpty(_ value: WireValue, keys: [String]) -> String? {
        for key in keys {
            let text = value[key].string.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        return nil
    }

    private static func positiveInt(_ value: WireValue) -> Int? {
        let n = value.int
        return n > 0 ? n : nil
    }

    private static func compactPath(_ raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return "" }
        if normalized == "/" { return "/" }
        let parts = normalized.split(separator: "/").map(String.init)
        guard let last = parts.last else { return truncate(normalized, 48) }
        if parts.count >= 2 {
            let parent = parts[parts.count - 2]
            if ![".agy-uploads", "workspace", "ubuntu", "home", "Users"].contains(parent) {
                return truncate("\(parent)/\(last)", 52)
            }
        }
        return truncate(last, 48)
    }

    private static func compactCommand(_ raw: String, limit: Int = 56) -> String {
        var line = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("#") } ?? ""
        if line.hasPrefix("cd "), let range = line.range(of: "&&") {
            let rest = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty { line = rest }
        }
        let range = NSRange(line.startIndex..., in: line)
        line = whitespaceRegex.stringByReplacingMatches(in: line, range: range, withTemplate: " ")
        return truncate(line, limit)
    }

    private static func truncate(_ text: String, _ limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "…"
    }
}

struct NativeDiffCounts: Equatable {
    let added: Int
    let removed: Int
}

struct NativeDiffLine: Identifiable, Equatable {
    let id: Int
    let kind: Character // '+', '-', ' '
    let text: String
}

struct NativeFileDiffStat: Identifiable, Equatable {
    let path: String
    let fileName: String
    let directory: String
    let added: Int
    let removed: Int
    let lines: [NativeDiffLine]
    var id: String { path }
}

extension NativeConversationPresentation {
    private static let editToolNames: Set<String> = [
        "edit", "edit_file", "replace_file_content", "multi_replace_file_content"
    ]
    private static let writeToolNames: Set<String> = [
        "write", "write_file", "write_to_file"
    ]

    private static func valueCI(_ object: WireValue, keys: [String]) -> WireValue? {
        guard case .object(let dict) = object else { return nil }
        for key in keys {
            if let exact = dict[key], exact != .null { return exact }
        }
        let lowerMap = Dictionary(dict.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        for key in keys {
            if let found = lowerMap[key.lowercased()], found != .null { return found }
        }
        return nil
    }

    private static func stringCI(_ object: WireValue, keys: [String]) -> String? {
        guard let val = valueCI(object, keys: keys) else { return nil }
        if case .string(let s) = val { return s }
        return nil
    }

    private static let diffSummaryRegex = try! NSRegularExpression(pattern: #"\(\+(\d+)/-(\d+)\s+lines?\)"#)
    private static let writeContentKeys = ["Content", "CodeContent", "content", "text"]
    private static let editArrayKeys = ["Edits", "ReplacementChunks", "chunks"]
    private static let editTargetKeys = ["Target", "TargetContent", "old_string", "old_text", "oldText", "search"]
    private static let editReplacementKeys = ["Replacement", "ReplacementContent", "new_string", "new_text", "newText", "replace"]

    private static func toolCallInfo(_ message: ChatMessage) -> (name: String, parameters: WireValue) {
        if let call = message.content.first(where: { $0["type"].string == "toolCall" }) {
            let name = (call["name"].string.isEmpty ? call["toolName"].string : call["name"].string).trimmingCharacters(in: .whitespacesAndNewlines)
            return (name, call["arguments"])
        }
        return (message.value["toolName"].string.trimmingCharacters(in: .whitespacesAndNewlines), message.value["details"])
    }

    private struct ForwardLineCursor {
        let utf8: String.UTF8View
        var start: String.UTF8View.Index
        var hasNext: Bool

        init(_ utf8: String.UTF8View) {
            self.utf8 = utf8
            self.start = utf8.startIndex
            self.hasNext = utf8.startIndex < utf8.endIndex
        }

        mutating func nextLine() -> Range<String.UTF8View.Index>? {
            guard hasNext else { return nil }
            let lineStart = start
            var i = lineStart
            while i < utf8.endIndex {
                let byte = utf8[i]
                if byte == 0x0D { // \r
                    let afterCR = utf8.index(after: i)
                    if afterCR < utf8.endIndex && utf8[afterCR] == 0x0A {
                        start = utf8.index(after: afterCR)
                    } else {
                        start = afterCR
                    }
                    hasNext = true
                    return lineStart..<i
                } else if byte == 0x0A { // \n
                    start = utf8.index(after: i)
                    hasNext = true
                    return lineStart..<i
                }
                i = utf8.index(after: i)
            }
            start = utf8.endIndex
            hasNext = false
            return lineStart..<utf8.endIndex
        }
    }

    private struct BackwardLineCursor {
        let utf8: String.UTF8View
        let limit: String.UTF8View.Index
        var end: String.UTF8View.Index
        var hasPrev: Bool

        init(_ utf8: String.UTF8View, limit: String.UTF8View.Index) {
            self.utf8 = utf8
            self.limit = limit
            self.end = utf8.endIndex
            self.hasPrev = true
        }

        mutating func prevLine() -> Range<String.UTF8View.Index>? {
            guard hasPrev else { return nil }
            let lineEnd = end
            var i = lineEnd
            while i > limit {
                let prev = utf8.index(before: i)
                let byte = utf8[prev]
                if byte == 0x0A { // \n or \r\n
                    if prev > limit {
                        let beforeLF = utf8.index(before: prev)
                        if utf8[beforeLF] == 0x0D {
                            end = beforeLF
                            hasPrev = true
                            return i..<lineEnd
                        }
                    }
                    end = prev
                    hasPrev = true
                    return i..<lineEnd
                } else if byte == 0x0D { // \r
                    end = prev
                    hasPrev = true
                    return i..<lineEnd
                }
                i = prev
            }
            end = limit
            hasPrev = false
            return limit..<lineEnd
        }
    }

    private static func countLines(in utf8: String.UTF8View, from start: String.UTF8View.Index, to end: String.UTF8View.Index) -> Int {
        var count = 1
        var i = start
        while i < end {
            let byte = utf8[i]
            if byte == 0x0D { // \r
                count += 1
                let next = utf8.index(after: i)
                if next < end && utf8[next] == 0x0A {
                    i = utf8.index(after: next)
                    continue
                }
            } else if byte == 0x0A { // \n
                count += 1
            }
            i = utf8.index(after: i)
        }
        return count
    }

    private static func countLines(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        let utf8 = text.utf8
        return countLines(in: utf8, from: utf8.startIndex, to: utf8.endIndex)
    }

    private static func linesEqual(
        _ a: String,
        _ aRange: Range<String.UTF8View.Index>,
        _ b: String,
        _ bRange: Range<String.UTF8View.Index>
    ) -> Bool {
        a.utf8[aRange].elementsEqual(b.utf8[bRange]) || a[aRange] == b[bRange]
    }

    private static func diffBlockCounts(_ oldText: String?, _ newText: String?) -> (added: Int, removed: Int) {
        let oldStr = oldText ?? ""
        let newStr = newText ?? ""
        if oldStr.isEmpty {
            return (countLines(newStr), 0)
        }
        if newStr.isEmpty {
            return (0, countLines(oldStr))
        }

        let oldUTF8 = oldStr.utf8
        let newUTF8 = newStr.utf8
        var oldFwd = ForwardLineCursor(oldUTF8)
        var newFwd = ForwardLineCursor(newUTF8)

        var oldRemStart = oldFwd.start
        var oldHasRem = oldFwd.hasNext
        var newRemStart = newFwd.start
        var newHasRem = newFwd.hasNext

        while oldFwd.hasNext && newFwd.hasNext {
            guard let oldLine = oldFwd.nextLine(), let newLine = newFwd.nextLine() else { break }
            if linesEqual(oldStr, oldLine, newStr, newLine) {
                oldRemStart = oldFwd.start
                oldHasRem = oldFwd.hasNext
                newRemStart = newFwd.start
                newHasRem = newFwd.hasNext
            } else {
                break
            }
        }

        if !oldHasRem && !newHasRem {
            return (0, 0)
        }
        if !oldHasRem {
            return (countLines(in: newUTF8, from: newRemStart, to: newUTF8.endIndex), 0)
        }
        if !newHasRem {
            return (0, countLines(in: oldUTF8, from: oldRemStart, to: oldUTF8.endIndex))
        }

        var oldBwd = BackwardLineCursor(oldUTF8, limit: oldRemStart)
        var newBwd = BackwardLineCursor(newUTF8, limit: newRemStart)

        var oldRemEnd = oldBwd.end
        var oldHasRemAfterSuffix = oldBwd.hasPrev
        var newRemEnd = newBwd.end
        var newHasRemAfterSuffix = newBwd.hasPrev

        while oldBwd.hasPrev && newBwd.hasPrev {
            guard let oldLine = oldBwd.prevLine(), let newLine = newBwd.prevLine() else { break }
            if linesEqual(oldStr, oldLine, newStr, newLine) {
                oldRemEnd = oldBwd.end
                oldHasRemAfterSuffix = oldBwd.hasPrev
                newRemEnd = newBwd.end
                newHasRemAfterSuffix = newBwd.hasPrev
            } else {
                break
            }
        }

        let removed = oldHasRemAfterSuffix ? countLines(in: oldUTF8, from: oldRemStart, to: oldRemEnd) : 0
        let added = newHasRemAfterSuffix ? countLines(in: newUTF8, from: newRemStart, to: newRemEnd) : 0
        return (added, removed)
    }

    private static func diffSummaryCounts(in output: String) -> (added: Int, removed: Int) {
        var added = 0
        var removed = 0
        let ns = output as NSString
        let matches = diffSummaryRegex.matches(in: output, range: NSRange(location: 0, length: ns.length))
        for m in matches where m.numberOfRanges >= 3 {
            if let a = Int(ns.substring(with: m.range(at: 1))) { added += a }
            if let r = Int(ns.substring(with: m.range(at: 2))) { removed += r }
        }
        return (added, removed)
    }

    static func computeToolDiffCounts(_ message: ChatMessage) -> NativeDiffCounts {
        let (name, parameters) = toolCallInfo(message)
        let isEdit = editToolNames.contains(name)
        let isWrite = writeToolNames.contains(name)
        guard isEdit || isWrite else { return NativeDiffCounts(added: 0, removed: 0) }

        var added = 0
        var removed = 0

        if case .object = parameters {
            if isWrite {
                if let content = stringCI(parameters, keys: writeContentKeys), !content.isEmpty {
                    added += countLines(content)
                }
            } else {
                if let editsVal = valueCI(parameters, keys: editArrayKeys), case .array(let edits) = editsVal {
                    for item in edits {
                        let t = stringCI(item, keys: editTargetKeys)
                        let r = stringCI(item, keys: editReplacementKeys)
                        if t != nil || r != nil {
                            let block = diffBlockCounts(t, r)
                            added += block.added
                            removed += block.removed
                        }
                    }
                } else {
                    let t = stringCI(parameters, keys: editTargetKeys)
                    let r = stringCI(parameters, keys: editReplacementKeys)
                    if t != nil || r != nil {
                        let block = diffBlockCounts(t, r)
                        added += block.added
                        removed += block.removed
                    }
                }
            }
        }

        let output = message.value["toolOutput"].string
        if added == 0 && removed == 0 && !output.isEmpty && output.contains("(+") {
            let summary = diffSummaryCounts(in: output)
            added += summary.added
            removed += summary.removed
        }

        if added == 0 && removed == 0 && !output.isEmpty {
            let utf8 = output.utf8
            var lineStart = utf8.startIndex
            while true {
                var lineEnd = lineStart
                while lineEnd < utf8.endIndex && utf8[lineEnd] != 0x0A {
                    lineEnd = utf8.index(after: lineEnd)
                }
                if lineStart < lineEnd {
                    let b0 = utf8[lineStart]
                    if b0 == 0x2B || b0 == 0x2D { // '+' or '-'
                        let i1 = utf8.index(after: lineStart)
                        let isTriple: Bool
                        if i1 < lineEnd && utf8[i1] == b0 {
                            let i2 = utf8.index(after: i1)
                            isTriple = i2 < lineEnd && utf8[i2] == b0
                        } else {
                            isTriple = false
                        }
                        if !isTriple {
                            if b0 == 0x2B { added += 1 } else { removed += 1 }
                        }
                    }
                }
                if lineEnd == utf8.endIndex { break }
                lineStart = utf8.index(after: lineEnd)
            }
        }

        return NativeDiffCounts(added: added, removed: removed)
    }

    static func computeToolDiff(_ message: ChatMessage) -> (added: Int, removed: Int, lines: [NativeDiffLine]) {
        let (name, parameters) = toolCallInfo(message)

        let isEdit = editToolNames.contains(name)
        let isWrite = writeToolNames.contains(name)
        guard isEdit || isWrite else { return (0, 0, []) }

        var diffLines: [NativeDiffLine] = []
        var added = 0
        var removed = 0

        func appendLine(_ kind: Character, _ text: String, cap: Int = 160) {
            guard diffLines.count < cap else { return }
            diffLines.append(NativeDiffLine(id: diffLines.count, kind: kind, text: text))
        }

        func addBlock(_ oldText: String?, _ newText: String?) {
            let oldNormalized = (oldText ?? "").replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            let newNormalized = (newText ?? "").replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            let oldLines = oldNormalized.isEmpty ? [] : oldNormalized.components(separatedBy: "\n")
            let newLines = newNormalized.isEmpty ? [] : newNormalized.components(separatedBy: "\n")

            var prefix = 0
            while prefix < oldLines.count && prefix < newLines.count && oldLines[prefix] == newLines[prefix] {
                prefix += 1
            }
            var oldEnd = oldLines.count - 1
            var newEnd = newLines.count - 1
            while oldEnd >= prefix && newEnd >= prefix && oldLines[oldEnd] == newLines[newEnd] {
                oldEnd -= 1
                newEnd -= 1
            }

            if prefix > 0 {
                appendLine(" ", oldLines[prefix - 1])
            }
            if prefix <= oldEnd {
                for i in prefix...oldEnd {
                    removed += 1
                    appendLine("-", oldLines[i])
                }
            }
            if prefix <= newEnd {
                for i in prefix...newEnd {
                    added += 1
                    appendLine("+", newLines[i])
                }
            }
            if oldEnd + 1 < oldLines.count {
                appendLine(" ", oldLines[oldEnd + 1])
            }
        }

        if case .object = parameters {
            if isWrite {
                if let content = stringCI(parameters, keys: writeContentKeys), !content.isEmpty {
                    let lines = content.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
                    added += lines.count
                    for line in lines.prefix(120) {
                        appendLine("+", line, cap: 120)
                    }
                }
            } else {
                if let editsVal = valueCI(parameters, keys: editArrayKeys), case .array(let edits) = editsVal {
                    for item in edits {
                        let t = stringCI(item, keys: editTargetKeys)
                        let r = stringCI(item, keys: editReplacementKeys)
                        if t != nil || r != nil { addBlock(t, r) }
                    }
                } else {
                    let t = stringCI(parameters, keys: editTargetKeys)
                    let r = stringCI(parameters, keys: editReplacementKeys)
                    if t != nil || r != nil { addBlock(t, r) }
                }
            }
        }

        let output = message.value["toolOutput"].string
        if added == 0 && removed == 0 && !output.isEmpty && output.contains("(+") {
            let summary = diffSummaryCounts(in: output)
            added += summary.added
            removed += summary.removed
        }

        if added == 0 && removed == 0 && !output.isEmpty {
            for rawLine in output.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
                if rawLine.hasPrefix("+") && !rawLine.hasPrefix("+++") {
                    added += 1
                    appendLine("+", String(rawLine.dropFirst()))
                } else if rawLine.hasPrefix("-") && !rawLine.hasPrefix("---") {
                    removed += 1
                    appendLine("-", String(rawLine.dropFirst()))
                }
            }
        }

        return (added, removed, diffLines)
    }

    static func fileDiffStats(from messages: [ChatMessage]) -> [NativeFileDiffStat] {
        fileDiffStatsWithToolCounts(from: messages).stats
    }

    private static func fileDiffStatsWithToolCounts(from messages: [ChatMessage]) -> (stats: [NativeFileDiffStat], counts: [String: NativeDiffCounts]) {
        var order: [String] = []
        var grouped: [String: (added: Int, removed: Int, lines: [NativeDiffLine])] = [:]
        var toolCounts: [String: NativeDiffCounts] = [:]

        for message in messages {
            let name = message.value["toolName"].string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard editToolNames.contains(name) || writeToolNames.contains(name) else { continue }
            guard let rawPath = firstNonEmpty(message.value["details"], keys: ["Path", "TargetFile", "AbsolutePath", "path", "file_path"]) else { continue }
            let normalized = rawPath.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty else { continue }

            let diff = computeToolDiff(message)
            toolCounts[message.id] = NativeDiffCounts(added: diff.added, removed: diff.removed)
            if grouped[normalized] == nil {
                order.append(normalized)
                grouped[normalized] = (0, 0, [])
            }
            var entry = grouped[normalized]!
            entry.added += diff.added
            entry.removed += diff.removed
            if !diff.lines.isEmpty && entry.lines.count < 240 {
                let offset = entry.lines.count
                for line in diff.lines.prefix(240 - offset) {
                    entry.lines.append(NativeDiffLine(id: entry.lines.count, kind: line.kind, text: line.text))
                }
            }
            grouped[normalized] = entry
        }

        let stats: [NativeFileDiffStat] = order.compactMap { path in
            guard let entry = grouped[path] else { return nil }
            let (fileName, directory) = splitTwoTonePath(path)
            return NativeFileDiffStat(
                path: path,
                fileName: fileName,
                directory: directory,
                added: entry.added,
                removed: entry.removed,
                lines: entry.lines
            )
        }
        return (stats, toolCounts)
    }

    static func splitTwoTonePath(_ normalizedPath: String) -> (fileName: String, directory: String) {
        let parts = normalizedPath.split(separator: "/").map(String.init)
        guard let fileName = parts.last else { return (normalizedPath, "") }
        guard parts.count >= 2 else { return (fileName, "") }
        let skipPrefixes: Set<String> = ["home", "ubuntu", "Users", "workspace", "test"]
        let dirParts = Array(parts.dropLast())
        let meaningful = dirParts.drop { skipPrefixes.contains($0) }
        let tail = meaningful.isEmpty ? dirParts.suffix(2) : meaningful.suffix(3)
        return (fileName, tail.joined(separator: "/"))
    }
}

struct NativeProcessSection: Identifiable, Equatable {
    enum Kind: Equatable { case thinking, summary, tools, guidance }
    let id: String
    let kind: Kind
    var messages: [ChatMessage]
}

extension NativeConversationPresentation {
    static func summarizeSettled(sections: [NativeProcessSection], fileChanges: [NativeFileDiffStat]) -> NativeSettledProcessSummary {
        var thinkingCount = 0
        var readFiles = Set<String>()
        var readOps = 0
        var editOps = 0
        var commandCount = 0
        var searchCount = 0
        var otherToolCount = 0
        var failedCount = 0
        var allTools: [ChatMessage] = []

        for section in sections {
            if section.kind == .thinking {
                thinkingCount += section.messages.count
                continue
            }
            guard section.kind == .tools else { continue }
            for message in section.messages {
                allTools.append(message)
                if message.value["isError"].bool || !message.value["errorMessage"].string.isEmpty {
                    failedCount += 1
                }
                let name: String
                let params: WireValue
                if message.role == "bashExecution" {
                    name = "bash"
                    params = .null
                } else if let call = message.content.first(where: { $0["type"].string == "toolCall" }) {
                    name = (call["name"].string.isEmpty ? call["toolName"].string : call["name"].string).trimmingCharacters(in: .whitespacesAndNewlines)
                    params = call["arguments"]
                } else {
                    name = message.value["toolName"].string.trimmingCharacters(in: .whitespacesAndNewlines)
                    params = message.value["details"]
                }

                switch name {
                case "edit", "edit_file", "replace_file_content", "multi_replace_file_content",
                     "write", "write_file", "write_to_file":
                    editOps += 1
                case "read", "read_file", "view_file":
                    readOps += 1
                    if let rawPath = stringCI(params, keys: ["Path", "TargetFile", "AbsolutePath", "path", "file_path"]) {
                        let short = compactPath(rawPath)
                        if !short.isEmpty { readFiles.insert(short.lowercased()) }
                    }
                case "bash", "run_command":
                    commandCount += 1
                case "grep", "grep_search", "find", "find_by_name", "list_dir",
                     "search_web", "read_url_content":
                    searchCount += 1
                default:
                    otherToolCount += 1
                }
            }
        }

        let totalAdded = fileChanges.reduce(0) { $0 + $1.added }
        let totalRemoved = fileChanges.reduce(0) { $0 + $1.removed }
        let effectiveReads = readFiles.isEmpty ? readOps : readFiles.count

        var parts: [String] = []
        if !fileChanges.isEmpty {
            parts.append("修改 \(fileChanges.count) 个文件")
        } else if editOps > 0 {
            parts.append("修改文件 \(editOps) 次")
        }
        if effectiveReads > 0 { parts.append("读取 \(effectiveReads) 个文件") }
        if commandCount > 0 { parts.append("执行 \(commandCount) 条命令") }
        if searchCount > 0 { parts.append("检索 \(searchCount) 次") }
        if otherToolCount > 0 { parts.append("调用 \(otherToolCount) 项工具") }
        if failedCount > 0 { parts.append("\(failedCount) 项失败") }
        if thinkingCount > 0 { parts.append("\(thinkingCount) 段思考") }

        let title = parts.isEmpty ? "共 \(sections.count) 组过程" : parts.joined(separator: " · ")

        let detail: String
        if !fileChanges.isEmpty {
            let shown = fileChanges.prefix(3).map(\.fileName)
            let more = fileChanges.count > shown.count ? " 等 \(fileChanges.count) 个文件" : ""
            detail = shown.joined(separator: "、") + more
        } else if !allTools.isEmpty {
            detail = toolGroupPreview(allTools)
        } else if let firstThink = sections.first(where: { $0.kind == .thinking })?.messages.first {
            let line = firstThink.text
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "# *>- ")) }
                .first { !$0.isEmpty } ?? ""
            detail = truncate(line, 72)
        } else {
            detail = "点击展开完整思考与执行步骤"
        }

        return NativeSettledProcessSummary(
            title: title,
            detail: detail,
            totalAdded: totalAdded,
            totalRemoved: totalRemoved,
            editFileCount: fileChanges.count,
            readCount: effectiveReads,
            commandCount: commandCount,
            searchCount: searchCount,
            otherToolCount: otherToolCount,
            thinkingCount: thinkingCount,
            failedCount: failedCount,
            totalToolCount: allTools.count
        )
    }

    static func summaryExcerpt(_ text: String) -> String {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let paragraph = normalized.components(separatedBy: "\n\n").first ?? normalized
        let excerpt = String(paragraph.prefix(320))
        return excerpt.count < normalized.count ? excerpt + "…" : excerpt
    }

    static func toolGroupPreview(_ messages: [ChatMessage]) -> String {
        var seen: [String] = []
        for message in messages {
            let brief = toolBrief(message)
            let item = brief.detail.isEmpty ? brief.action : "\(brief.action) \(brief.detail)"
            if !item.isEmpty, !seen.contains(item) {
                seen.append(item)
            }
            if seen.count >= 2 { break }
        }
        if seen.isEmpty { return "共 \(messages.count) 项操作" }
        let suffix = messages.count > seen.count ? " 等 \(messages.count) 项" : ""
        return seen.joined(separator: " · ") + suffix
    }

    static func sections(_ process: [ChatMessage]) -> [NativeProcessSection] {
        var result: [NativeProcessSection] = []
        for message in process {
            let kindKey = message.value["presentationKind"].string
            if kindKey == "guidance" {
                result.append(NativeProcessSection(id: message.id, kind: .guidance, messages: [message]))
                continue
            }
            if kindKey == "thinking" {
                result.append(NativeProcessSection(id: message.id, kind: .thinking, messages: [message]))
                continue
            }
            let tool = message.role == "toolResult" || message.role == "bashExecution" || message.content.contains { $0["type"].string == "toolCall" }
            if tool, result.last?.kind == .tools {
                result[result.count - 1].messages.append(message)
            } else {
                result.append(NativeProcessSection(id: message.id, kind: tool ? .tools : .summary, messages: [message]))
            }
        }
        return result
    }
}

struct NativeConversationPresentationCache {
    struct RebuildStats: Equatable {
        var reusedTurns: Int = 0
        var rebuiltTurns: Int = 0
        var reusedMessages: Int = 0
        var recomputedMessages: Int = 0
    }

    private struct CachedPresentedMessage {
        let fingerprint: Int
        let items: [ChatMessage]
        let startsNewTurn: Bool
        let hasInternalBoundary: Bool
    }

    private struct CachedTurnEntry {
        let turn: NativeConversationTurn
        let groupFingerprint: Int
        let active: Bool
    }

    private struct TurnGroupDescriptor {
        let turnID: String
        let start: Int
        var end: Int
        var hasher: Hasher
    }

    private(set) var presentedMessages: [ChatMessage] = []
    private(set) var turns: [NativeConversationTurn] = []
    private(set) var lastRebuildStats = RebuildStats()

    private var presentedMessageCache: [String: CachedPresentedMessage] = [:]
    private var cachedTurnEntries: [CachedTurnEntry] = []
    private var lastSessionID = ""
    private var lastRevision = -1
    private var lastRunning = false

    var cachedMessageCount: Int { presentedMessageCache.count }
    var cachedTurnCount: Int { cachedTurnEntries.count }

    static func messageFingerprint(_ m: AGYMessage) -> Int {
        var h = Hasher()
        h.combine(m.id)
        h.combine(m.role)
        h.combine(m.text.utf8.count)
        h.combine(m.text.suffix(16))
        h.combine(m.finalText?.utf8.count ?? -1)
        if let finalText = m.finalText {
            h.combine(finalText.suffix(16))
        }
        h.combine(m.tools?.count ?? 0)
        if let tools = m.tools {
            for t in tools {
                h.combine(t.id)
                h.combine(t.name)
                h.combine(t.state)
                h.combine(t.output.utf8.count)
                h.combine(t.output.suffix(16))
                h.combine(t.isError)
                if case .object(let params) = t.parameters {
                    h.combine(params.count)
                }
            }
        }
        h.combine(m.steps?.count ?? 0)
        if let lastStep = m.steps?.last {
            h.combine(lastStep.index)
            h.combine(lastStep.text.utf8.count)
            h.combine(lastStep.text.suffix(16))
            h.combine(lastStep.thinking?.utf8.count ?? -1)
            if let thinking = lastStep.thinking {
                h.combine(thinking.suffix(16))
            }
        }
        h.combine(m.guidance?.count ?? 0)
        if let guidance = m.guidance {
            for g in guidance {
                h.combine(g.id)
                h.combine(g.index)
                h.combine(g.text.utf8.count)
                h.combine(g.text.suffix(16))
            }
        }
        h.combine(m.attachments?.count ?? 0)
        if let attachments = m.attachments {
            for a in attachments {
                h.combine(a.id)
                h.combine(a.path ?? "")
            }
        }
        return h.finalize()
    }

    mutating func clear(keepingCapacity: Bool = false) {
        presentedMessages.removeAll(keepingCapacity: keepingCapacity)
        turns.removeAll(keepingCapacity: keepingCapacity)
        presentedMessageCache.removeAll(keepingCapacity: keepingCapacity)
        cachedTurnEntries.removeAll(keepingCapacity: keepingCapacity)
        lastSessionID = ""
        lastRevision = -1
        lastRunning = false
        lastRebuildStats = RebuildStats()
    }

    mutating func update(session: AGYSession?) {
        guard let s = session else {
            clear(keepingCapacity: false)
            return
        }
        if s.id == lastSessionID && s.revision == lastRevision && s.running == lastRunning {
            lastRebuildStats = RebuildStats(
                reusedTurns: turns.count,
                rebuiltTurns: 0,
                reusedMessages: presentedMessages.count,
                recomputedMessages: 0
            )
            return
        }
        if s.id != lastSessionID {
            presentedMessageCache.removeAll(keepingCapacity: true)
            cachedTurnEntries.removeAll(keepingCapacity: true)
            lastRevision = -1
            lastRunning = false
        }

        var stats = RebuildStats()
        let rawMessages = s.messages ?? []
        var flat: [ChatMessage] = []
        flat.reserveCapacity(max(presentedMessages.count, rawMessages.count * 2))

        var groups: [TurnGroupDescriptor] = []
        groups.reserveCapacity(max(cachedTurnEntries.count, rawMessages.count / 2 + 1))

        for msg in rawMessages {
            let fp = Self.messageFingerprint(msg)
            let entry: CachedPresentedMessage
            if let hit = presentedMessageCache[msg.id], hit.fingerprint == fp {
                entry = hit
                stats.reusedMessages += 1
            } else {
                let items = msg.presented
                let startsNewTurn = items.first.map(NativeConversationPresentation.isTurnBoundary) ?? false
                let hasInternalBoundary = items.count > 1 && items.dropFirst().contains(where: NativeConversationPresentation.isTurnBoundary)
                entry = CachedPresentedMessage(
                    fingerprint: fp,
                    items: items,
                    startsNewTurn: startsNewTurn,
                    hasInternalBoundary: hasInternalBoundary
                )
                presentedMessageCache[msg.id] = entry
                stats.recomputedMessages += 1
            }

            guard !entry.items.isEmpty else { continue }
            let itemStart = flat.count
            flat.append(contentsOf: entry.items)
            let itemEnd = flat.count

            if !entry.hasInternalBoundary {
                if groups.isEmpty || entry.startsNewTurn {
                    var hasher = Hasher()
                    hasher.combine(msg.id)
                    hasher.combine(fp)
                    groups.append(TurnGroupDescriptor(
                        turnID: entry.items[0].id,
                        start: itemStart,
                        end: itemEnd,
                        hasher: hasher
                    ))
                } else {
                    groups[groups.count - 1].end = itemEnd
                    groups[groups.count - 1].hasher.combine(msg.id)
                    groups[groups.count - 1].hasher.combine(fp)
                }
            } else {
                for (offset, item) in entry.items.enumerated() {
                    let pos = itemStart + offset
                    if groups.isEmpty || NativeConversationPresentation.isTurnBoundary(item) {
                        var hasher = Hasher()
                        hasher.combine(msg.id)
                        hasher.combine(fp)
                        hasher.combine(offset)
                        hasher.combine(item.id)
                        groups.append(TurnGroupDescriptor(
                            turnID: item.id,
                            start: pos,
                            end: pos + 1,
                            hasher: hasher
                        ))
                    } else {
                        groups[groups.count - 1].end = pos + 1
                        groups[groups.count - 1].hasher.combine(msg.id)
                        groups[groups.count - 1].hasher.combine(fp)
                        groups[groups.count - 1].hasher.combine(offset)
                        groups[groups.count - 1].hasher.combine(item.id)
                    }
                }
            }
        }

        let oldEntries = cachedTurnEntries
        var oldEntriesByID: [String: CachedTurnEntry]?
        var newEntries: [CachedTurnEntry] = []
        newEntries.reserveCapacity(groups.count)
        var newTurns: [NativeConversationTurn] = []
        newTurns.reserveCapacity(groups.count)

        let totalGroups = groups.count
        for index in 0..<totalGroups {
            var group = groups[index]
            group.hasher.combine(group.end - group.start)
            let groupFP = group.hasher.finalize()
            let isActive = s.running && index == totalGroups - 1

            if index < oldEntries.count && oldEntries[index].turn.id == group.turnID {
                let candidate = oldEntries[index]
                if candidate.groupFingerprint == groupFP && candidate.active == isActive {
                    newEntries.append(candidate)
                    newTurns.append(candidate.turn)
                    stats.reusedTurns += 1
                    continue
                }
            } else if !oldEntries.isEmpty {
                if oldEntriesByID == nil {
                    var map: [String: CachedTurnEntry] = [:]
                    map.reserveCapacity(oldEntries.count)
                    for entry in oldEntries {
                        map[entry.turn.id] = entry
                    }
                    oldEntriesByID = map
                }
                if let hit = oldEntriesByID?[group.turnID],
                   hit.groupFingerprint == groupFP,
                   hit.active == isActive {
                    newEntries.append(hit)
                    newTurns.append(hit.turn)
                    stats.reusedTurns += 1
                    continue
                }
            }

            let slice = Array(flat[group.start..<group.end])
            let built = NativeConversationPresentation.buildTurn(slice, active: isActive)
            let cached = CachedTurnEntry(turn: built, groupFingerprint: groupFP, active: isActive)
            newEntries.append(cached)
            newTurns.append(built)
            stats.rebuiltTurns += 1
        }

        presentedMessages = flat
        turns = newTurns
        cachedTurnEntries = newEntries
        lastSessionID = s.id
        lastRevision = s.revision
        lastRunning = s.running
        lastRebuildStats = stats
    }
}
