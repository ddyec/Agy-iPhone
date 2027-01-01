import Foundation

enum NativeToolCategory: String, Equatable {
    case command
    case deviceBuild
    case deviceInspect
    case read
    case edit
    case search
    case web
    case checklist
    case subagent
    case task
    case generic
}

enum NativeToolOutcomeTone: String, Equatable {
    case running
    case success
    case warning
    case error
    case neutral
}

struct NativeToolMetaItem: Identifiable, Equatable {
    let id: String
    let label: String
    let value: String
    var monospace: Bool = false
    var openPath: String? = nil
}

struct NativeToolStepItem: Identifiable, Equatable {
    let id: String
    let title: String
    let status: String
}

struct NativeToolDeviceSummary: Identifiable, Equatable {
    let id: String
    let platform: String
    let architecture: String
    let tools: [String]
    let elevated: Bool
    let scpAvailable: Bool
    let lastSeenAgo: Double?
}

/// Lightweight summary rendered on collapsed tool rows (no pretty JSON formatting or full diff allocation).
struct NativeToolRowSummary: Equatable {
    let brief: NativeToolBrief
    let category: NativeToolCategory
    let active: Bool
    let failed: Bool
    let headline: String
    let subline: String
    let outcomeBadge: String
    let outcomeTone: NativeToolOutcomeTone
    let diffAdded: Int
    let diffRemoved: Int
    let targetPath: String?
}

/// Full structured execution detail computed lazily when a user expands a tool row.
struct NativeToolExecutionDetail: Equatable {
    let summary: NativeToolRowSummary
    let exitCode: Int?
    let primaryCommand: String?
    let commandSegments: [String]
    let workingDirectory: String?
    let targetPath: String?
    let lineRangeLabel: String?
    let outputBody: String
    let outputLineCount: Int
    let emptyOutputHint: String
    let metadata: [NativeToolMetaItem]
    let checklistSteps: [NativeToolStepItem]
    let devices: [NativeToolDeviceSummary]
    let artifacts: [String]
    let diffLines: [NativeDiffLine]
    let rawParameters: WireValue
    let hasRawParameters: Bool
}

enum NativeToolExecutionAnalyzer {
    private static let commandExitRegex = try! NSRegularExpression(
        pattern: #"^Command exited with code\s+(-?\d+)\.?\s*"#,
        options: [.caseInsensitive]
    )

    private static let showingLinesRegex = try! NSRegularExpression(
        pattern: #"^(?:Partial read \(lines (\d+)-(\d+) of (\d+)\)\.|Showing lines (\d+)-(\d+) of (\d+))"#,
        options: [.caseInsensitive]
    )

    private static let binaryFileRegex = try! NSRegularExpression(
        pattern: #"^Showing binary file of type ([^\s(]+)"#,
        options: [.caseInsensitive]
    )

    private static let leadingBinaryPathRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:/usr/local/bin/|/usr/bin/|/bin/|/home/[^/\s]+/\.local/bin/|/opt/homebrew/bin/))([A-Za-z0-9._-]+)(?=\s|$)"#
    )

    private static let leadingCdRegex = try! NSRegularExpression(
        pattern: #"^cd\s+(?:"([^"]+)"|'([^']+)'|(\S+))\s*&&\s*(.+)$"#,
        options: [.dotMatchesLineSeparators]
    )

    private static let multiWhitespaceRegex = try! NSRegularExpression(pattern: #"\s+"#)

    private static let hiddenGenericKeys: Set<String> = [
        "waitmsbeforeasync", "notificationtimeoutseconds", "toolsummary"
    ]

    private static let knownParamLabels: [String: String] = [
        "commandline": "执行命令",
        "command": "执行命令",
        "cmd": "执行命令",
        "path": "路径",
        "targetfile": "目标文件",
        "absolutepath": "路径",
        "file_path": "文件路径",
        "directorypath": "目录路径",
        "searchpath": "搜索路径",
        "cwd": "工作目录",
        "subdirectory": "子目录",
        "startline": "起始行",
        "endline": "结束行",
        "query": "搜索关键词",
        "pattern": "匹配模式",
        "domain": "限定域名",
        "url": "网址",
        "role": "子代理角色",
        "typename": "代理类型",
        "prompt": "任务指令",
        "model": "模型",
        "workspace": "工作区模式",
        "action": "操作",
        "taskid": "任务 ID",
        "input": "输入内容",
        "recipient": "接收方",
        "message": "消息内容",
        "durationseconds": "延时（秒）",
        "cronexpression": "定时规则",
        "isdaemon": "后台常驻",
        "platform": "目标平台",
        "syncworkspace": "同步工作区",
        "artifactdestination": "产物位置",
        "reason": "提权说明",
        "description": "说明",
        "name": "名称",
        "overwrite": "覆盖写入",
        "append": "追加写入"
    ]

    // MARK: - Classification

    static func classify(_ rawName: String) -> NativeToolCategory {
        switch rawName.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "bash", "run_command":
            return .command
        case "mcp_agy-connected-devices_connected_device_build":
            return .deviceBuild
        case "mcp_agy-connected-devices_connected_device_inspect":
            return .deviceInspect
        case "read", "read_file", "view_file":
            return .read
        case "write", "write_file", "write_to_file", "edit", "edit_file", "replace_file_content", "multi_replace_file_content":
            return .edit
        case "grep", "grep_search", "find", "find_by_name", "list_dir":
            return .search
        case "search_web", "read_url_content":
            return .web
        case "update_steps":
            return .checklist
        case "invoke_subagent", "define_subagent", "manage_subagents", "send_message", "swarm", "run_workflow":
            return .subagent
        case "manage_task", "schedule":
            return .task
        default:
            return .generic
        }
    }

    // MARK: - Public Analysis Entry Points

    /// Fast, lightweight summary for collapsed tool rows.
    static func analyzeSummary(_ message: ChatMessage, precomputedDiffCounts: NativeDiffCounts? = nil) -> NativeToolRowSummary {
        let extracted = extractPayload(message)
        let brief = NativeConversationPresentation.toolBrief(name: extracted.name, parameters: extracted.parameters)
        let category = classify(extracted.name)

        switch category {
        case .command:
            return buildCommandSummary(extracted, brief: brief)
        case .deviceBuild:
            return buildDeviceBuildSummary(extracted, brief: brief)
        case .deviceInspect:
            return buildDeviceInspectSummary(extracted, brief: brief)
        case .read:
            return buildReadSummary(extracted, brief: brief)
        case .edit:
            let counts = precomputedDiffCounts ?? NativeConversationPresentation.computeToolDiffCounts(message)
            return buildEditSummary(extracted, brief: brief, added: counts.added, removed: counts.removed)
        case .search:
            return buildSearchSummary(extracted, brief: brief)
        case .web:
            return buildWebSummary(extracted, brief: brief)
        case .checklist:
            return buildChecklistSummary(extracted, brief: brief)
        default:
            return buildGenericSummary(extracted, brief: brief, category: category)
        }
    }

    /// Full structured analysis for expanded tool rows (lazy on demand).
    static func analyzeDetail(_ message: ChatMessage, precomputed: NativeToolRowSummary? = nil) -> NativeToolExecutionDetail {
        let extracted = extractPayload(message)
        let summary = precomputed ?? analyzeSummary(message)

        switch summary.category {
        case .command:
            return buildCommandDetail(extracted, summary: summary)
        case .deviceBuild:
            return buildDeviceBuildDetail(extracted, summary: summary)
        case .deviceInspect:
            return buildDeviceInspectDetail(extracted, summary: summary)
        case .read:
            return buildReadDetail(extracted, summary: summary)
        case .edit:
            let diff = NativeConversationPresentation.computeToolDiff(message)
            let updatedSummary = NativeToolRowSummary(
                brief: summary.brief,
                category: summary.category,
                active: summary.active,
                failed: summary.failed,
                headline: summary.headline,
                subline: summary.subline,
                outcomeBadge: summary.outcomeBadge,
                outcomeTone: summary.outcomeTone,
                diffAdded: diff.added,
                diffRemoved: diff.removed,
                targetPath: summary.targetPath
            )
            return buildEditDetail(extracted, summary: updatedSummary, diffLines: diff.lines)
        case .search:
            return buildSearchDetail(extracted, summary: summary)
        case .web:
            return buildWebDetail(extracted, summary: summary)
        case .checklist:
            return buildChecklistDetail(extracted, summary: summary)
        default:
            return buildGenericDetail(extracted, summary: summary)
        }
    }

    // MARK: - Command Parsing Helpers (internal for tests)

    static func parseCommandOutput(_ rawOutput: String) -> (exitCode: Int?, outputBody: String, isBackground: Bool) {
        let trimmed = rawOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, "", false) }
        let normalized = trimmed
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var exitCode: Int? = nil
        var rest = normalized
        let ns = normalized as NSString
        if let match = commandExitRegex.firstMatch(in: normalized, range: NSRange(location: 0, length: ns.length)),
           match.numberOfRanges >= 2 {
            let codeStr = ns.substring(with: match.range(at: 1))
            exitCode = Int(codeStr)
            let afterIdx = match.range.location + match.range.length
            rest = ns.substring(from: afterIdx).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if rest.lowercased().hasPrefix("command output:") {
            rest = String(rest.dropFirst("Command output:".count))
            while rest.first == "\r" || rest.first == "\n" {
                rest.removeFirst()
            }
        }

        let lower = normalized.lowercased()
        let isBg = exitCode == nil && (lower.contains("running in the background") || lower.contains("background task"))
        let body = trimTrailingWhitespaceAndNewlines(rest)
        return (exitCode, body, isBg)
    }

    static func splitCommandChain(_ command: String) -> [String] {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if trimmed.contains("\n") || trimmed.contains("<<") {
            return [trimmed]
        }

        var result: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        var parenDepth = 0

        let chars = Array(trimmed)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if escaped {
                current.append(ch)
                escaped = false
                i += 1
                continue
            }
            if ch == "\\" && !inSingle {
                current.append(ch)
                escaped = true
                i += 1
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                current.append(ch)
                i += 1
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                current.append(ch)
                i += 1
                continue
            }
            if !inSingle && !inDouble {
                if ch == "(" || ch == "{" {
                    parenDepth += 1
                } else if (ch == ")" || ch == "}") && parenDepth > 0 {
                    parenDepth -= 1
                }
                if parenDepth == 0 {
                    if ch == ";" {
                        let seg = current.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !seg.isEmpty { result.append(seg) }
                        current = ""
                        i += 1
                        continue
                    }
                    if ch == "&" && i + 1 < chars.count && chars[i + 1] == "&" {
                        let seg = current.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !seg.isEmpty { result.append(seg) }
                        current = ""
                        i += 2
                        continue
                    }
                }
            }
            current.append(ch)
            i += 1
        }

        let last = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !last.isEmpty { result.append(last) }
        return result.isEmpty ? [trimmed] : result
    }

    static func cleanCommandPreview(_ segment: String, maxLen: Int = 60) -> String {
        let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let firstLine = trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("#") } ?? ""
        guard !firstLine.isEmpty else { return "" }
        var compact = replaceRegex(multiWhitespaceRegex, in: firstLine, with: " ")
        compact = replaceRegex(leadingBinaryPathRegex, in: compact, with: "$1")
        return truncate(compact, maxLen)
    }

    // MARK: - Payload Extraction

    private struct ExtractedPayload {
        let name: String
        let parameters: WireValue
        let rawOutput: String
        let active: Bool
        let failed: Bool
        let hasRawParameters: Bool
    }

    private static func extractPayload(_ message: ChatMessage) -> ExtractedPayload {
        let state = message.value["toolState"].string.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let active = state == "ACTIVE" || state == "RUNNING"
        let failed = message.value["isError"].bool || !message.value["errorMessage"].string.isEmpty

        if message.role == "bashExecution" {
            let cmd = message.value["command"].string
            let out = message.value["output"].string
            let params: WireValue = cmd.isEmpty ? .null : .object(["command": .string(cmd)])
            return ExtractedPayload(
                name: "bash",
                parameters: params,
                rawOutput: out.trimmingCharacters(in: .whitespacesAndNewlines),
                active: active,
                failed: failed,
                hasRawParameters: !cmd.isEmpty
            )
        }

        let name: String
        let params: WireValue
        if let call = message.content.first(where: { $0["type"].string == "toolCall" }) {
            name = (call["name"].string.isEmpty ? call["toolName"].string : call["name"].string).trimmingCharacters(in: .whitespacesAndNewlines)
            params = call["arguments"]
        } else {
            name = message.value["toolName"].string.trimmingCharacters(in: .whitespacesAndNewlines)
            params = message.value["details"]
        }

        let toolOut = message.value["toolOutput"].string
        let rawOutput = (toolOut.isEmpty ? message.text : toolOut).trimmingCharacters(in: .whitespacesAndNewlines)

        let hasRaw: Bool
        if case .object(let dict) = params {
            hasRaw = !dict.isEmpty
        } else if case .array(let arr) = params {
            hasRaw = !arr.isEmpty
        } else {
            hasRaw = false
        }

        return ExtractedPayload(
            name: name,
            parameters: params,
            rawOutput: rawOutput,
            active: active,
            failed: failed,
            hasRawParameters: hasRaw
        )
    }

    // MARK: - Category Builders: Command

    private static func stripLeadingCd(_ rawCmd: String, fallbackCwd: String?) -> (cwd: String?, effectiveCmd: String) {
        let trimmed = rawCmd.trimmingCharacters(in: .whitespacesAndNewlines)
        let ns = trimmed as NSString
        if let match = leadingCdRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)),
           match.numberOfRanges >= 5 {
            var cdDir: String? = nil
            for idx in 1...3 {
                let r = match.range(at: idx)
                if r.location != NSNotFound && r.length > 0 {
                    cdDir = ns.substring(with: r)
                    break
                }
            }
            let rest = ns.substring(with: match.range(at: 4)).trimmingCharacters(in: .whitespacesAndNewlines)
            return (fallbackCwd ?? cdDir, rest)
        }
        return (fallbackCwd, trimmed)
    }

    private static func buildCommandHeadline(summary: String, segments: [String], effectiveCmd: String) -> (String, String) {
        let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let previewLimit = cleanSummary.isEmpty ? 58 : 42
        let firstPreview = segments.first.map { cleanCommandPreview($0, maxLen: previewLimit) }
            ?? cleanCommandPreview(effectiveCmd, maxLen: previewLimit)
        let extraSuffix = segments.count > 1 ? " (+\(segments.count - 1))" : ""

        if !cleanSummary.isEmpty {
            return (truncate(cleanSummary, 46), firstPreview.isEmpty ? "" : firstPreview + extraSuffix)
        }
        return (firstPreview.isEmpty ? "执行终端命令" : firstPreview + extraSuffix, "")
    }

    private static func computeCommandOutcome(active: Bool, failed: Bool, exitCode: Int?, lineCount: Int, isBackground: Bool, isDaemon: Bool) -> (String, NativeToolOutcomeTone) {
        if active { return ("运行中", .running) }
        if isBackground || isDaemon { return ("后台运行", .running) }
        if let code = exitCode {
            if code == 0 && !failed {
                return (lineCount > 0 ? "退出码 0 · \(lineCount) 行" : "退出码 0", .success)
            }
            return ("退出码 \(code)", .error)
        }
        if failed { return ("执行失败", .error) }
        return (lineCount > 0 ? "完成 · \(lineCount) 行" : "已完成", .success)
    }

    private static func buildCommandSummary(_ p: ExtractedPayload, brief: NativeToolBrief) -> NativeToolRowSummary {
        let rawCmd = stringCI(p.parameters, keys: ["CommandLine", "command", "cmd"]) ?? ""
        let summaryText = stringCI(p.parameters, keys: ["toolSummary", "Description"]) ?? ""
        let isDaemon = boolCI(p.parameters, keys: ["IsDaemon"]) == true
        let (_, effectiveCmd) = stripLeadingCd(rawCmd, fallbackCwd: stringCI(p.parameters, keys: ["Cwd", "cwd"]))
        let segments = splitCommandChain(effectiveCmd)
        let parsed = parseCommandOutput(p.rawOutput)
        let lineCount = countNonEmptyLines(parsed.outputBody)
        let (headline, subline) = buildCommandHeadline(summary: summaryText, segments: segments, effectiveCmd: effectiveCmd)
        let (badge, tone) = computeCommandOutcome(active: p.active, failed: p.failed, exitCode: parsed.exitCode, lineCount: lineCount, isBackground: parsed.isBackground, isDaemon: isDaemon)
        return NativeToolRowSummary(
            brief: brief,
            category: .command,
            active: p.active,
            failed: p.failed,
            headline: headline,
            subline: subline,
            outcomeBadge: badge,
            outcomeTone: tone,
            diffAdded: 0,
            diffRemoved: 0,
            targetPath: nil
        )
    }

    private static func buildCommandDetail(_ p: ExtractedPayload, summary: NativeToolRowSummary) -> NativeToolExecutionDetail {
        let rawCmd = stringCI(p.parameters, keys: ["CommandLine", "command", "cmd"]) ?? ""
        let isDaemon = boolCI(p.parameters, keys: ["IsDaemon"]) == true
        let (cwd, effectiveCmd) = stripLeadingCd(rawCmd, fallbackCwd: stringCI(p.parameters, keys: ["Cwd", "cwd"]))
        let segments = splitCommandChain(effectiveCmd)
        let parsed = parseCommandOutput(p.rawOutput)
        let lineCount = countNonEmptyLines(parsed.outputBody)

        var meta: [NativeToolMetaItem] = []
        if let cwd, !cwd.isEmpty {
            meta.append(NativeToolMetaItem(id: "cwd", label: "目录", value: compactPath(cwd), monospace: true))
        }
        if segments.count > 1 {
            meta.append(NativeToolMetaItem(id: "steps", label: "步骤", value: "\(segments.count) 条串联命令"))
        }
        if isDaemon || parsed.isBackground {
            meta.append(NativeToolMetaItem(id: "mode", label: "模式", value: isDaemon ? "后台守护进程" : "后台任务"))
        }
        if lineCount > 0 {
            meta.append(NativeToolMetaItem(id: "out", label: "输出", value: "\(lineCount) 行"))
        }

        let emptyHint: String
        if p.active {
            emptyHint = "命令正在执行中，等待终端输出…"
        } else if parsed.isBackground {
            emptyHint = "命令已转入后台运行，完成后将自动回报结果。"
        } else if let code = parsed.exitCode {
            emptyHint = code == 0 ? "命令已正常结束（退出码 0），无标准输出。" : "命令执行失败（退出码 \(code)），无额外错误输出。"
        } else {
            emptyHint = "命令已执行完成，无额外输出。"
        }

        return NativeToolExecutionDetail(
            summary: summary,
            exitCode: parsed.exitCode,
            primaryCommand: rawCmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : rawCmd.trimmingCharacters(in: .whitespacesAndNewlines),
            commandSegments: segments,
            workingDirectory: cwd,
            targetPath: nil,
            lineRangeLabel: nil,
            outputBody: parsed.outputBody,
            outputLineCount: lineCount,
            emptyOutputHint: emptyHint,
            metadata: meta,
            checklistSteps: [],
            devices: [],
            artifacts: [],
            diffLines: [],
            rawParameters: p.parameters,
            hasRawParameters: p.hasRawParameters
        )
    }

    // MARK: - Category Builders: DeviceBuild

    private struct ParsedDeviceBuild {
        var exitCode: Int? = nil
        var logText: String? = nil
        var statusText: String? = nil
        var platform: String? = nil
        var durationMs: Double? = nil
        var artifacts: [String] = []
    }

    private static func parseDeviceBuildJSON(_ rawOutput: String, fallbackPlatform: String?) -> ParsedDeviceBuild {
        var out = ParsedDeviceBuild(platform: fallbackPlatform)
        guard rawOutput.hasPrefix("{"), let root = try? WireValue.parse(rawOutput) else {
            return out
        }
        let resultObj: WireValue = {
            if case .object = root["result"] { return root["result"] }
            return root
        }()
        out.exitCode = intCI(resultObj, keys: ["exitCode", "exit_code", "returncode"]) ?? intCI(root, keys: ["exitCode", "exit_code"])
        var logText = stringCI(resultObj, keys: ["log", "output", "stdout"]) ?? stringCI(root, keys: ["log", "error", "message"])
        if let stderr = stringCI(resultObj, keys: ["stderr"]), !stderr.isEmpty {
            logText = (logText?.isEmpty == false) ? "\(logText!)\n\n[stderr]\n\(stderr)" : stderr
        }
        out.logText = logText
        out.statusText = stringCI(root, keys: ["status"]) ?? stringCI(resultObj, keys: ["status"])
        out.platform = out.platform ?? stringCI(root, keys: ["platform"]) ?? stringCI(resultObj, keys: ["platform"])
        out.durationMs = doubleCI(resultObj, keys: ["durationMs", "duration_ms"])
        if let artVal = valueCI(resultObj, keys: ["artifacts", "savedArtifacts"]), case .array(let arr) = artVal {
            for item in arr {
                if case .string(let s) = item, !s.isEmpty {
                    out.artifacts.append(s)
                } else if case .object = item, let path = stringCI(item, keys: ["path", "name", "localPath"]), !path.isEmpty {
                    out.artifacts.append(path)
                }
            }
        }
        return out
    }

    private static func formatDuration(_ ms: Double) -> String {
        ms >= 1000 ? String(format: "%.1fs", ms / 1000.0) : "\(Int(ms))ms"
    }

    private static func formatPlatform(_ raw: String) -> String {
        switch raw.lowercased() {
        case "windows": return "Windows"
        case "macos": return "macOS"
        default: return raw
        }
    }

    private static func buildDeviceBuildSummary(_ p: ExtractedPayload, brief: NativeToolBrief) -> NativeToolRowSummary {
        let cmd = stringCI(p.parameters, keys: ["command", "CommandLine"]) ?? ""
        let summaryText = stringCI(p.parameters, keys: ["toolSummary"]) ?? ""
        let parsed = parseDeviceBuildJSON(p.rawOutput, fallbackPlatform: stringCI(p.parameters, keys: ["platform"]))
        let segments = splitCommandChain(cmd)
        let (headline, subline) = buildCommandHeadline(summary: summaryText, segments: segments, effectiveCmd: cmd)

        let badge: String
        let tone: NativeToolOutcomeTone
        if p.active {
            badge = "构建中"
            tone = .running
        } else if p.failed || (parsed.exitCode != nil && parsed.exitCode != 0) || parsed.statusText?.lowercased() == "failed" {
            badge = parsed.exitCode.map { "退出码 \($0)" } ?? "执行失败"
            tone = .error
        } else if parsed.exitCode == 0 || ["succeeded", "completed"].contains(parsed.statusText?.lowercased() ?? "") {
            if let ms = parsed.durationMs, ms > 0 {
                badge = "成功 · \(formatDuration(ms))"
            } else {
                badge = "执行成功"
            }
            tone = .success
        } else {
            badge = "已完成"
            tone = .success
        }

        return NativeToolRowSummary(
            brief: brief,
            category: .deviceBuild,
            active: p.active,
            failed: p.failed,
            headline: headline.isEmpty ? "连接设备执行" : headline,
            subline: subline,
            outcomeBadge: badge,
            outcomeTone: tone,
            diffAdded: 0,
            diffRemoved: 0,
            targetPath: nil
        )
    }

    private static func buildDeviceBuildDetail(_ p: ExtractedPayload, summary: NativeToolRowSummary) -> NativeToolExecutionDetail {
        let cmd = stringCI(p.parameters, keys: ["command", "CommandLine"]) ?? ""
        let subdir = stringCI(p.parameters, keys: ["subdirectory"])
        let reason = stringCI(p.parameters, keys: ["reason"])
        let syncWorkspace = boolCI(p.parameters, keys: ["syncWorkspace"])
        let parsed = parseDeviceBuildJSON(p.rawOutput, fallbackPlatform: stringCI(p.parameters, keys: ["platform"]))

        let body = (parsed.logText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? parsed.logText!.trimmingCharacters(in: .whitespacesAndNewlines)
            : p.rawOutput
        let lineCount = countNonEmptyLines(body)
        let segments = splitCommandChain(cmd)

        var meta: [NativeToolMetaItem] = []
        if let plat = parsed.platform, !plat.isEmpty {
            meta.append(NativeToolMetaItem(id: "plat", label: "目标平台", value: formatPlatform(plat)))
        }
        if let subdir, !subdir.isEmpty, subdir != "." {
            meta.append(NativeToolMetaItem(id: "subdir", label: "项目目录", value: subdir, monospace: true))
        }
        if syncWorkspace == false {
            meta.append(NativeToolMetaItem(id: "sync", label: "同步", value: "纯系统查询（跳过同步）"))
        }
        if let ms = parsed.durationMs, ms > 0 {
            meta.append(NativeToolMetaItem(id: "dur", label: "耗时", value: formatDuration(ms)))
        }
        if let reason, !reason.isEmpty {
            meta.append(NativeToolMetaItem(id: "reason", label: "提权理由", value: reason))
        }

        return NativeToolExecutionDetail(
            summary: summary,
            exitCode: parsed.exitCode,
            primaryCommand: cmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : cmd.trimmingCharacters(in: .whitespacesAndNewlines),
            commandSegments: segments,
            workingDirectory: subdir,
            targetPath: nil,
            lineRangeLabel: nil,
            outputBody: body,
            outputLineCount: lineCount,
            emptyOutputHint: p.active ? "正在连接本机设备执行任务…" : "设备任务已完成，无额外日志输出。",
            metadata: meta,
            checklistSteps: [],
            devices: [],
            artifacts: parsed.artifacts,
            diffLines: [],
            rawParameters: p.parameters,
            hasRawParameters: p.hasRawParameters
        )
    }

    // MARK: - Category Builders: DeviceInspect

    private static func parseDevices(_ rawOutput: String) -> [NativeToolDeviceSummary] {
        guard rawOutput.hasPrefix("{"), let root = try? WireValue.parse(rawOutput),
              case .array(let arr) = root["devices"] else {
            return []
        }
        var out: [NativeToolDeviceSummary] = []
        for (idx, item) in arr.enumerated() {
            guard case .object = item else { continue }
            let plat = stringCI(item, keys: ["platform"]) ?? "unknown"
            let arch = stringCI(item, keys: ["architecture"]) ?? ""
            var tools: [String] = []
            if case .array(let tl) = item["tools"] {
                for t in tl {
                    if case .string(let ts) = t, !ts.isEmpty { tools.append(ts) }
                }
            }
            let elev = boolCI(item, keys: ["elevated"]) == true
            let scp = boolCI(item, keys: ["scpAvailable"]) == true
            let lastSeen = doubleCI(item, keys: ["lastSeenAgo"])
            let id = stringCI(item, keys: ["deviceID", "id"]) ?? "dev-\(idx)"
            out.append(NativeToolDeviceSummary(id: id, platform: plat, architecture: arch, tools: tools, elevated: elev, scpAvailable: scp, lastSeenAgo: lastSeen))
        }
        return out
    }

    private static func buildDeviceInspectSummary(_ p: ExtractedPayload, brief: NativeToolBrief) -> NativeToolRowSummary {
        let summaryText = stringCI(p.parameters, keys: ["toolSummary"]) ?? "探测在线构建设备"
        let devices = parseDevices(p.rawOutput)

        let badge: String
        let tone: NativeToolOutcomeTone
        if p.active {
            badge = "探测中"
            tone = .running
        } else if p.failed {
            badge = "探测失败"
            tone = .error
        } else if !devices.isEmpty {
            var seenPlats: [String] = []
            for d in devices {
                let label = formatPlatform(d.platform)
                if !seenPlats.contains(label) { seenPlats.append(label) }
            }
            badge = "\(devices.count) 台在线 · \(seenPlats.joined(separator: "/"))"
            tone = .success
        } else {
            badge = "无在线设备"
            tone = .warning
        }

        return NativeToolRowSummary(
            brief: brief,
            category: .deviceInspect,
            active: p.active,
            failed: p.failed,
            headline: summaryText,
            subline: "",
            outcomeBadge: badge,
            outcomeTone: tone,
            diffAdded: 0,
            diffRemoved: 0,
            targetPath: nil
        )
    }

    private static func buildDeviceInspectDetail(_ p: ExtractedPayload, summary: NativeToolRowSummary) -> NativeToolExecutionDetail {
        let devices = parseDevices(p.rawOutput)
        return NativeToolExecutionDetail(
            summary: summary,
            exitCode: nil,
            primaryCommand: nil,
            commandSegments: [],
            workingDirectory: nil,
            targetPath: nil,
            lineRangeLabel: nil,
            outputBody: devices.isEmpty ? p.rawOutput : "",
            outputLineCount: countNonEmptyLines(p.rawOutput),
            emptyOutputHint: "当前没有检测到在线的 Windows / macOS 构建设备。",
            metadata: [],
            checklistSteps: [],
            devices: devices,
            artifacts: [],
            diffLines: [],
            rawParameters: p.parameters,
            hasRawParameters: p.hasRawParameters
        )
    }

    // MARK: - Category Builders: Read

    private struct ParsedReadOutput {
        var lineRange: String?
        var binaryType: String?
        var body: String
        var totalLines: Int?
        var shownCount: Int?
    }

    private static func parseReadOutput(_ rawOutput: String, startParam: Int?, endParam: Int?) -> ParsedReadOutput {
        var lineRange: String? = nil
        var binaryType: String? = nil
        var body = rawOutput
        var totalLines: Int? = nil
        var shownCount: Int? = nil

        if !rawOutput.isEmpty {
            let firstNewline = rawOutput.firstIndex(of: "\n")
            let firstLine = (firstNewline.map { String(rawOutput[..<$0]) } ?? rawOutput).trimmingCharacters(in: .whitespacesAndNewlines)
            let ns = firstLine as NSString
            if let m = showingLinesRegex.firstMatch(in: firstLine, range: NSRange(location: 0, length: ns.length)) {
                let sRange = m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 4)
                let eRange = m.range(at: 2).location != NSNotFound ? m.range(at: 2) : m.range(at: 5)
                let tRange = m.range(at: 3).location != NSNotFound ? m.range(at: 3) : m.range(at: 6)
                if sRange.location != NSNotFound, eRange.location != NSNotFound, tRange.location != NSNotFound,
                   let s = Int(ns.substring(with: sRange)),
                   let e = Int(ns.substring(with: eRange)),
                   let t = Int(ns.substring(with: tRange)) {
                    totalLines = t
                    shownCount = max(0, e - s + 1)
                    lineRange = (s == 1 && e == t) ? "全文共 \(t) 行" : "第 \(s)–\(e) 行 / 共 \(t) 行"
                }
                if let nl = firstNewline {
                    body = String(rawOutput[rawOutput.index(after: nl)...])
                } else {
                    body = ""
                }
            } else if let bm = binaryFileRegex.firstMatch(in: firstLine, range: NSRange(location: 0, length: ns.length)),
                      bm.numberOfRanges >= 2 {
                binaryType = ns.substring(with: bm.range(at: 1))
                body = ""
            }
        }

        if lineRange == nil, let start = startParam, start > 0 {
            if let end = endParam, end > 0 {
                lineRange = "第 \(start)–\(end) 行"
            } else {
                lineRange = "从第 \(start) 行起"
            }
        }

        return ParsedReadOutput(lineRange: lineRange, binaryType: binaryType, body: body, totalLines: totalLines, shownCount: shownCount)
    }

    private static func buildReadSummary(_ p: ExtractedPayload, brief: NativeToolBrief) -> NativeToolRowSummary {
        let path = stringCI(p.parameters, keys: ["Path", "TargetFile", "AbsolutePath", "path", "file_path"]) ?? ""
        let start = positiveIntCI(p.parameters, keys: ["StartLine"])
        let end = positiveIntCI(p.parameters, keys: ["EndLine"])
        let parsed = parseReadOutput(p.rawOutput, startParam: start, endParam: end)
        let lineCount = parsed.shownCount ?? countNonEmptyLines(parsed.body)

        let badge: String
        let tone: NativeToolOutcomeTone
        if p.active {
            badge = "读取中"
            tone = .running
        } else if p.failed {
            badge = "读取失败"
            tone = .error
        } else if let bt = parsed.binaryType, !bt.isEmpty {
            badge = bt.lowercased().hasPrefix("image/") ? "图片已读取" : bt
            tone = .neutral
        } else if let shown = parsed.shownCount, shown > 0 {
            if let total = parsed.totalLines, total > 0, shown != total {
                badge = "\(shown)/\(total) 行"
            } else {
                badge = "\(shown) 行"
            }
            tone = .neutral
        } else if lineCount > 0 {
            badge = "\(lineCount) 行"
            tone = .neutral
        } else {
            badge = "已读取"
            tone = .neutral
        }

        let shortPath = compactPath(path)
        let subline: String
        if let start {
            subline = end.map { "#L\(start)-\($0)" } ?? "#L\(start)+"
        } else {
            subline = ""
        }

        return NativeToolRowSummary(
            brief: brief,
            category: .read,
            active: p.active,
            failed: p.failed,
            headline: shortPath.isEmpty ? brief.detail : shortPath,
            subline: subline,
            outcomeBadge: badge,
            outcomeTone: tone,
            diffAdded: 0,
            diffRemoved: 0,
            targetPath: path.isEmpty ? nil : path
        )
    }

    private static func buildReadDetail(_ p: ExtractedPayload, summary: NativeToolRowSummary) -> NativeToolExecutionDetail {
        let path = stringCI(p.parameters, keys: ["Path", "TargetFile", "AbsolutePath", "path", "file_path"]) ?? ""
        let start = positiveIntCI(p.parameters, keys: ["StartLine"])
        let end = positiveIntCI(p.parameters, keys: ["EndLine"])
        let parsed = parseReadOutput(p.rawOutput, startParam: start, endParam: end)
        let lineCount = parsed.shownCount ?? countNonEmptyLines(parsed.body)

        var meta: [NativeToolMetaItem] = []
        if !path.isEmpty {
            meta.append(NativeToolMetaItem(id: "file", label: "文件", value: path, monospace: true, openPath: path))
        }
        if let range = parsed.lineRange {
            meta.append(NativeToolMetaItem(id: "range", label: "范围", value: range))
        }
        if let bt = parsed.binaryType {
            meta.append(NativeToolMetaItem(id: "type", label: "类型", value: bt))
        }

        let emptyHint = parsed.binaryType.map { "已加载媒体/二进制文件（\($0)）。" } ?? "文件内容为空或无文本预览。"

        return NativeToolExecutionDetail(
            summary: summary,
            exitCode: nil,
            primaryCommand: nil,
            commandSegments: [],
            workingDirectory: nil,
            targetPath: path.isEmpty ? nil : path,
            lineRangeLabel: parsed.lineRange,
            outputBody: parsed.body,
            outputLineCount: lineCount,
            emptyOutputHint: emptyHint,
            metadata: meta,
            checklistSteps: [],
            devices: [],
            artifacts: [],
            diffLines: [],
            rawParameters: p.parameters,
            hasRawParameters: p.hasRawParameters
        )
    }

    // MARK: - Category Builders: Edit

    private static func buildEditSummary(_ p: ExtractedPayload, brief: NativeToolBrief, added: Int, removed: Int) -> NativeToolRowSummary {
        let path = stringCI(p.parameters, keys: ["Path", "TargetFile", "AbsolutePath", "path", "file_path"]) ?? ""
        let shortPath = compactPath(path)

        let badge: String
        let tone: NativeToolOutcomeTone
        if p.active {
            badge = "写入中"
            tone = .running
        } else if p.failed {
            badge = "修改失败"
            tone = .error
        } else if added > 0 || removed > 0 {
            badge = "" // Diff badge (+N -M) renders directly on the row
            tone = .success
        } else {
            badge = "已保存"
            tone = .success
        }

        return NativeToolRowSummary(
            brief: brief,
            category: .edit,
            active: p.active,
            failed: p.failed,
            headline: shortPath.isEmpty ? brief.detail : shortPath,
            subline: "",
            outcomeBadge: badge,
            outcomeTone: tone,
            diffAdded: added,
            diffRemoved: removed,
            targetPath: path.isEmpty ? nil : path
        )
    }

    private static func buildEditDetail(_ p: ExtractedPayload, summary: NativeToolRowSummary, diffLines: [NativeDiffLine]) -> NativeToolExecutionDetail {
        let path = stringCI(p.parameters, keys: ["Path", "TargetFile", "AbsolutePath", "path", "file_path"]) ?? ""
        var meta: [NativeToolMetaItem] = []
        if !path.isEmpty {
            meta.append(NativeToolMetaItem(id: "file", label: "文件", value: path, monospace: true, openPath: path))
        }
        return NativeToolExecutionDetail(
            summary: summary,
            exitCode: nil,
            primaryCommand: nil,
            commandSegments: [],
            workingDirectory: nil,
            targetPath: path.isEmpty ? nil : path,
            lineRangeLabel: nil,
            outputBody: p.rawOutput,
            outputLineCount: countNonEmptyLines(p.rawOutput),
            emptyOutputHint: "文件变更已应用。",
            metadata: meta,
            checklistSteps: [],
            devices: [],
            artifacts: [],
            diffLines: diffLines,
            rawParameters: p.parameters,
            hasRawParameters: p.hasRawParameters
        )
    }

    // MARK: - Category Builders: Search

    private static func buildSearchSummary(_ p: ExtractedPayload, brief: NativeToolBrief) -> NativeToolRowSummary {
        let query = stringCI(p.parameters, keys: ["Query", "query", "Pattern", "pattern"]) ?? ""
        let path = stringCI(p.parameters, keys: ["SearchPath", "DirectoryPath", "Path", "path"]) ?? ""
        let lineCount = countNonEmptyLines(p.rawOutput)

        let headline = !query.isEmpty ? query : compactPath(path)
        let subline = (!query.isEmpty && !path.isEmpty) ? compactPath(path) : ""

        let badge: String
        let tone: NativeToolOutcomeTone
        if p.active {
            badge = "检索中"
            tone = .running
        } else if p.failed {
            badge = "检索失败"
            tone = .error
        } else if lineCount > 0 {
            badge = "\(lineCount) 条结果"
            tone = .neutral
        } else {
            badge = "无匹配"
            tone = .neutral
        }

        return NativeToolRowSummary(
            brief: brief,
            category: .search,
            active: p.active,
            failed: p.failed,
            headline: headline.isEmpty ? brief.detail : headline,
            subline: subline,
            outcomeBadge: badge,
            outcomeTone: tone,
            diffAdded: 0,
            diffRemoved: 0,
            targetPath: nil
        )
    }

    private static func buildSearchDetail(_ p: ExtractedPayload, summary: NativeToolRowSummary) -> NativeToolExecutionDetail {
        let query = stringCI(p.parameters, keys: ["Query", "query", "Pattern", "pattern"]) ?? ""
        let path = stringCI(p.parameters, keys: ["SearchPath", "DirectoryPath", "Path", "path"]) ?? ""
        var meta: [NativeToolMetaItem] = []
        if !query.isEmpty { meta.append(NativeToolMetaItem(id: "q", label: "关键词", value: query, monospace: true)) }
        if !path.isEmpty { meta.append(NativeToolMetaItem(id: "p", label: "范围", value: path, monospace: true)) }
        return NativeToolExecutionDetail(
            summary: summary,
            exitCode: nil,
            primaryCommand: nil,
            commandSegments: [],
            workingDirectory: nil,
            targetPath: nil,
            lineRangeLabel: nil,
            outputBody: p.rawOutput,
            outputLineCount: countNonEmptyLines(p.rawOutput),
            emptyOutputHint: "未找到匹配内容。",
            metadata: meta,
            checklistSteps: [],
            devices: [],
            artifacts: [],
            diffLines: [],
            rawParameters: p.parameters,
            hasRawParameters: p.hasRawParameters
        )
    }

    // MARK: - Category Builders: Web

    private static func buildWebSummary(_ p: ExtractedPayload, brief: NativeToolBrief) -> NativeToolRowSummary {
        let query = stringCI(p.parameters, keys: ["query", "Query"]) ?? ""
        let url = stringCI(p.parameters, keys: ["url", "Url"]) ?? ""
        let domain = stringCI(p.parameters, keys: ["domain"]) ?? ""
        let headline = !query.isEmpty ? query : url
        let (badge, tone): (String, NativeToolOutcomeTone) = p.active ? ("获取中", .running) : p.failed ? ("获取失败", .error) : ("已获取", .success)
        return NativeToolRowSummary(
            brief: brief,
            category: .web,
            active: p.active,
            failed: p.failed,
            headline: headline.isEmpty ? brief.detail : headline,
            subline: domain,
            outcomeBadge: badge,
            outcomeTone: tone,
            diffAdded: 0,
            diffRemoved: 0,
            targetPath: url.isEmpty ? nil : url
        )
    }

    private static func buildWebDetail(_ p: ExtractedPayload, summary: NativeToolRowSummary) -> NativeToolExecutionDetail {
        let query = stringCI(p.parameters, keys: ["query", "Query"]) ?? ""
        let url = stringCI(p.parameters, keys: ["url", "Url"]) ?? ""
        let domain = stringCI(p.parameters, keys: ["domain"]) ?? ""
        var meta: [NativeToolMetaItem] = []
        if !query.isEmpty { meta.append(NativeToolMetaItem(id: "q", label: "检索词", value: query)) }
        if !domain.isEmpty { meta.append(NativeToolMetaItem(id: "d", label: "优先域名", value: domain, monospace: true)) }
        if !url.isEmpty { meta.append(NativeToolMetaItem(id: "u", label: "链接", value: url, monospace: true, openPath: url)) }
        return NativeToolExecutionDetail(
            summary: summary,
            exitCode: nil,
            primaryCommand: nil,
            commandSegments: [],
            workingDirectory: nil,
            targetPath: url.isEmpty ? nil : url,
            lineRangeLabel: nil,
            outputBody: p.rawOutput,
            outputLineCount: countNonEmptyLines(p.rawOutput),
            emptyOutputHint: "已完成联网检索。",
            metadata: meta,
            checklistSteps: [],
            devices: [],
            artifacts: [],
            diffLines: [],
            rawParameters: p.parameters,
            hasRawParameters: p.hasRawParameters
        )
    }

    // MARK: - Category Builders: Checklist (update_steps)

    private static func parseChecklistSteps(_ parameters: WireValue) -> [NativeToolStepItem] {
        guard let stepsVal = valueCI(parameters, keys: ["steps"]), case .array(let arr) = stepsVal else {
            return []
        }
        var out: [NativeToolStepItem] = []
        for (idx, item) in arr.enumerated() {
            guard case .object = item else { continue }
            let title = stringCI(item, keys: ["title", "Title"]) ?? ""
            let status = stringCI(item, keys: ["status", "Status"]) ?? "pending"
            if !title.isEmpty {
                out.append(NativeToolStepItem(id: "\(idx)-\(title)", title: title, status: status))
            }
        }
        return out
    }

    private static func buildChecklistSummary(_ p: ExtractedPayload, brief: NativeToolBrief) -> NativeToolRowSummary {
        let steps = parseChecklistSteps(p.parameters)
        let doneCount = steps.filter { $0.status.lowercased() == "done" }.count
        let activeStep = steps.first { $0.status.lowercased() == "in_progress" }
        let hasFailed = steps.contains { $0.status.lowercased() == "failed" }

        let headline: String
        if let activeStep {
            headline = activeStep.title
        } else if !steps.isEmpty && doneCount == steps.count {
            headline = "全部步骤已完成"
        } else {
            headline = "共 \(steps.count) 个计划步骤"
        }

        let badge = !steps.isEmpty ? "\(doneCount)/\(steps.count) 完成" : "已更新"
        let tone: NativeToolOutcomeTone = hasFailed ? .error : (!steps.isEmpty && doneCount == steps.count ? .success : .running)

        return NativeToolRowSummary(
            brief: brief,
            category: .checklist,
            active: p.active,
            failed: p.failed || hasFailed,
            headline: headline,
            subline: "",
            outcomeBadge: badge,
            outcomeTone: tone,
            diffAdded: 0,
            diffRemoved: 0,
            targetPath: nil
        )
    }

    private static func buildChecklistDetail(_ p: ExtractedPayload, summary: NativeToolRowSummary) -> NativeToolExecutionDetail {
        let steps = parseChecklistSteps(p.parameters)
        return NativeToolExecutionDetail(
            summary: summary,
            exitCode: nil,
            primaryCommand: nil,
            commandSegments: [],
            workingDirectory: nil,
            targetPath: nil,
            lineRangeLabel: nil,
            outputBody: "",
            outputLineCount: steps.count,
            emptyOutputHint: "任务清单已更新。",
            metadata: [],
            checklistSteps: steps,
            devices: [],
            artifacts: [],
            diffLines: [],
            rawParameters: p.parameters,
            hasRawParameters: p.hasRawParameters
        )
    }

    // MARK: - Category Builders: Generic / Subagent / Task

    private static func buildGenericSummary(_ p: ExtractedPayload, brief: NativeToolBrief, category: NativeToolCategory) -> NativeToolRowSummary {
        let lineCount = countNonEmptyLines(p.rawOutput)
        let (badge, tone): (String, NativeToolOutcomeTone) = p.active
            ? ("执行中", .running)
            : p.failed
                ? ("失败", .error)
                : (lineCount > 1 ? "完成 · \(lineCount) 行" : "已完成", .success)
        return NativeToolRowSummary(
            brief: brief,
            category: category,
            active: p.active,
            failed: p.failed,
            headline: brief.detail.isEmpty ? brief.action : brief.detail,
            subline: "",
            outcomeBadge: badge,
            outcomeTone: tone,
            diffAdded: 0,
            diffRemoved: 0,
            targetPath: nil
        )
    }

    private static func buildGenericDetail(_ p: ExtractedPayload, summary: NativeToolRowSummary) -> NativeToolExecutionDetail {
        var meta: [NativeToolMetaItem] = []
        if case .object(let dict) = p.parameters {
            for key in dict.keys.sorted() {
                let lowerKey = key.lowercased()
                if hiddenGenericKeys.contains(lowerKey) { continue }
                guard let val = dict[key] else { continue }
                let valStr = formatWireValueInline(val)
                if valStr.isEmpty { continue }
                let label = knownParamLabels[lowerKey] ?? key
                let isMono = lowerKey.contains("path") || lowerKey.contains("id") || lowerKey.contains("cmd") || lowerKey.contains("url")
                meta.append(NativeToolMetaItem(id: key, label: label, value: valStr, monospace: isMono))
            }
        }
        let prettyOutput = tryFormatJSONOutput(p.rawOutput)
        return NativeToolExecutionDetail(
            summary: summary,
            exitCode: nil,
            primaryCommand: nil,
            commandSegments: [],
            workingDirectory: nil,
            targetPath: nil,
            lineRangeLabel: nil,
            outputBody: prettyOutput,
            outputLineCount: countNonEmptyLines(prettyOutput),
            emptyOutputHint: "已完成调用，无额外输出。",
            metadata: meta,
            checklistSteps: [],
            devices: [],
            artifacts: [],
            diffLines: [],
            rawParameters: p.parameters,
            hasRawParameters: p.hasRawParameters
        )
    }

    // MARK: - Low-Level Utilities

    private static func compactPath(_ raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return "" }
        if normalized == "/" { return "/" }
        let parts = normalized.split(separator: "/").map(String.init)
        guard let last = parts.last else { return normalized }
        if parts.count >= 2 {
            let parent = parts[parts.count - 2]
            if ![".agy-uploads", "workspace", "ubuntu", "home", "Users"].contains(parent) {
                return "\(parent)/\(last)"
            }
        }
        return last
    }

    private static func countNonEmptyLines(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var count = 0
        text.enumerateLines { line, _ in
            if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                count += 1
            }
        }
        return count
    }

    private static func trimTrailingWhitespaceAndNewlines(_ s: String) -> String {
        var result = s
        while let last = result.last, last.isWhitespace || last.isNewline {
            result.removeLast()
        }
        return result
    }

    private static func tryFormatJSONOutput(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")),
              trimmed.utf8.count <= 128_000,
              let parsed = try? WireValue.parse(trimmed) else {
            return raw
        }
        let pretty = parsed.pretty
        return pretty.isEmpty ? raw : pretty
    }

    private static func formatWireValueInline(_ val: WireValue) -> String {
        switch val {
        case .string(let s):
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        case .bool(let b):
            return b ? "是" : "否"
        case .number(let n):
            if n.rounded() == n && abs(n) < Double(Int.max) {
                return String(Int(n))
            }
            return String(n)
        case .array(let arr):
            let preview = arr.prefix(4).map(formatWireValueInline).filter { !$0.isEmpty }.joined(separator: "、")
            return preview.isEmpty ? "[\(arr.count) 项]" : "[\(arr.count) 项] \(preview)"
        case .object:
            return val.pretty
        case .null:
            return ""
        }
    }

    private static func replaceRegex(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static func truncate(_ text: String, _ limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "…"
    }

    private static func valueCI(_ object: WireValue, keys: [String]) -> WireValue? {
        guard case .object(let dict) = object else { return nil }
        for key in keys {
            if let exact = dict[key], exact != .null { return exact }
        }
        for (k, v) in dict where v != .null {
            let lk = k.lowercased()
            for key in keys where lk == key.lowercased() {
                return v
            }
        }
        return nil
    }

    private static func stringCI(_ object: WireValue, keys: [String]) -> String? {
        guard let val = valueCI(object, keys: keys) else { return nil }
        if case .string(let s) = val {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    private static func intCI(_ object: WireValue, keys: [String]) -> Int? {
        guard let val = valueCI(object, keys: keys), case .number(let n) = val else { return nil }
        return Int(exactly: n) ?? Int(n)
    }

    private static func positiveIntCI(_ object: WireValue, keys: [String]) -> Int? {
        guard let n = intCI(object, keys: keys), n > 0 else { return nil }
        return n
    }

    private static func doubleCI(_ object: WireValue, keys: [String]) -> Double? {
        guard let val = valueCI(object, keys: keys), case .number(let n) = val else { return nil }
        return n
    }

    private static func boolCI(_ object: WireValue, keys: [String]) -> Bool? {
        guard let val = valueCI(object, keys: keys), case .bool(let b) = val else { return nil }
        return b
    }
}
