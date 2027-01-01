import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@main struct NativePresentationTests {
    static func main() throws {
        var checks = 0
        func check(_ value: Bool, _ label: String) { precondition(value, label); checks += 1 }
        func message(_ id: String, _ role: String, _ text: String) -> ChatMessage {
            ChatMessage(id: id, value: .object(["role": .string(role), "content": .string(text)]))
        }
        let user = message("u", "user", "检查服务器")
        let plan = message("p", "assistant", "检查服务状态\n这里是详细过程")
        let call = ChatMessage(id: "call", value: try WireValue.parse(#"{"role":"assistant","content":[{"type":"toolCall","name":"bash","arguments":{"command":"very long command"}}]}"#))
        let result = message("r", "toolResult", "long output")
        let final = message("f", "assistant", "## 结论\n已修复。")
        let complete = [user, plan, call, result, final]
        let turns = NativeConversationPresentation.turns(complete, live: nil, running: false)
        check(NativeOutputMode.allCases.map(\.title) == ["原版", "思考与执行", "结论优先"], "All three modes remain available")
        check(turns.count == 1 && turns[0].user?.id == "u", "Group each user turn")
        check(turns[0].conclusion?.id == "f", "Trailing assistant answer is the conclusion")
        check(turns[0].process.map(\.id) == ["p", "call", "r"], "All process details remain available")
        check(NativeConversationPresentation.turns(complete, live: nil, running: true)[0].conclusion == nil, "Running answer remains folded until settled")
        let live = message("streaming", "assistant", "not final yet")
        check(NativeConversationPresentation.turns(Array(complete.dropLast()), live: live, running: true)[0].process.last?.id == "streaming", "Streaming deltas remain in process")
        check(NativeConversationPresentation.turns([user, plan, call, result], live: nil, running: false)[0].conclusion == nil, "Do not promote an earlier progress message after tool execution")
        let second = NativeConversationPresentation.turns(complete + [message("u2", "user", "next")], live: live, running: true)
        check(second.count == 2 && second[0].conclusion?.id == "f" && second[1].running, "Previous conclusions remain visible during next run")
        check(NativeConversationPresentation.step(call) == "命令 · very long command", "Step label annotates target command")
        check(NativeConversationPresentation.step(plan) == "检查服务状态", "Step excerpt uses source text, no invented summary")
        check(NativeConversationPresentation.turns([], live: nil, running: false).isEmpty, "Empty transcript")
        func path(_ raw: String) -> String? { NativeFileRules.downloadPath(NativeDownloadLinks.url(raw)!, host: "agy.yectech.uk", cwd: "/workspace") }
        check(path("sandbox:/workspace/报告%20一.pdf") == "/workspace/报告 一.pdf", "Sandbox path: \(String(describing: path("sandbox:/workspace/报告%20一.pdf")))")
        check(path("https://agy.yectech.uk/workspace/report.zip") == "/workspace/report.zip", "Same-origin absolute artifact link")
        check(path("/api/files/download?path=%2Fworkspace%2Fa.zip") == "/workspace/a.zip", "Query-path download links")
        check(NativeFileRules.downloadPath(URL(string: "a.pdf")!, host: "agy.yectech.uk", cwd: "/") == "/a.pdf", "Relative file at root workspace")
        check(path("https://other.example/workspace/a.pdf") == nil, "External hosts never use authenticated Pi request")
        check(path("sandbox:/workspace/100%25.pdf") == "/workspace/100%.pdf", "Do not double-decode literal percent")
        let links = NativeDownloadLinks.files(in: "[报告](sandbox:/workspace/report.pdf)\n[包](output.zip)\n[来源](https://example.org/article)", cwd: "/workspace")
        check(links.count == 2, "Discover local artifacts, leave ordinary web links alone")
        check(NativeDownloadLinks.files(in: "```shell\nhttps://example.org/test.zip\n```", cwd: "/workspace").isEmpty, "Commands do not generate file actions")
        check(NativeDownloadLinks.files(in: "[包](https://example.org/a(1).zip)", cwd: "/workspace").count == 1, "Balanced parentheses in a file link")
        check(NativeDownloadLinks.files(in: "https://example.org/report.pdf", cwd: "").count == 1, "Bare external download URL")
        check(!NativeDownloadLinks.isExternalFile(URL(string: "https://user:pass@example.org/a.zip")!), "Reject userinfo in external link")
        check(!NativeDownloadLinks.isExternalFile(URL(string: "javascript:alert(1)")!), "Reject executable link scheme")
        let imageRead = ChatMessage(id: "image", value: try WireValue.parse(#"{"role":"toolResult","content":[{"type":"image","source":{"url":"sandbox:/workspace/p.png"}}]}"#))
        check(imageRead.content[0]["url"].string == "sandbox:/workspace/p.png", "Image source URL normalized")
        check(NativeMediaReferences.isImage(URL(string: "sandbox:/workspace/p.svg")!), "SVG is an inline image")
        check(NativeMediaReferences.svg("```svg\n<svg width=\"10\" height=\"10\"></svg>\n```") != nil, "SVG source extracted from code")
        let nextSummary = message("p2", "assistant", "验证通过，接下来整理结果")
        let sections = NativeConversationPresentation.sections([plan, call, result, nextSummary, message("r2", "toolResult", "output")])
        check(sections.map(\.kind) == [.summary, .tools, .summary, .tools], "Interleave summaries with consecutive tool groups")
        check(sections.map { $0.messages.count } == [1, 2, 1, 1], "Tools stay grouped until the next summary")
        let stoppedSummary = ChatMessage(id: "s", value: .object(["role": .string("assistant"), "presentationKind": .string("summary"), "content": .string("检查中")]))
        check(NativeConversationPresentation.turns([user, stoppedSummary], live: nil, running: false)[0].conclusion == nil, "A stopped summary never becomes a final answer")
        let response = AGYMessage(id: "a", role: "assistant", text: "最终答复", tools: [
            AGYTool(id: "1", name: "read", state: "DONE", parameters: .object([:]), output: "read"),
            AGYTool(id: "3", name: "write", state: "DONE", parameters: .object([:]), output: "written")], steps: [
                AGYResponseStep(index: 0, text: "先检查"), AGYResponseStep(index: 2, text: "再修改"),
                AGYResponseStep(index: 4, text: "最终答复")], finalText: "最终答复")
        let mapped = response.presented
        check(mapped.map(\.id) == ["a-step-0", "a-tool-1", "a-step-2", "a-tool-3", "a"], "Preserve AGY event order and avoid duplicate final summary")
        let completed = NativeConversationPresentation.turns([user] + mapped, live: nil, running: false)[0]
        check(completed.conclusion?.text == "最终答复" && completed.process.count == 4, "Final answer is outside the whole folded process")
        let active = NativeConversationPresentation.turns([user] + mapped, live: nil, running: true)[0]
        check(active.conclusion == nil && active.process.count == 5, "While running, keep all progress in execution order")
        let noResult = AGYMessage(id: "incomplete", role: "assistant", text: "先检查", tools: [AGYTool(id: "1", name: "read", state: "DONE", parameters: .object([:]), output: "output")], steps: [AGYResponseStep(index: 0, text: "先检查")], finalText: "")
        check(noResult.presented.map(\.id) == ["incomplete-step-0", "incomplete-tool-1"], "Explicit empty final does not reuse progress as the answer")
        let repeated = AGYMessage(id: "repeat", role: "assistant", text: "相同文字", tools: [AGYTool(id: "1", name: "read", state: "DONE", parameters: .object([:]), output: "output")], steps: [AGYResponseStep(index: 0, text: "相同文字")], finalText: "相同文字")
        check(repeated.presented.count == 3, "Preserve identical earlier summary when a tool separates it from the final")
        let thinking = AGYMessage(id: "thought", role: "assistant", text: "done", tools: [AGYTool(id: "1", name: "read_file", state: "DONE", parameters: .object(["Path": .string("/workspace/Sources/AGYApp.swift"), "StartLine": .number(1), "EndLine": .number(40)]), output: "output")], steps: [AGYResponseStep(index: 0, text: "", thinking: "先核对依赖"), AGYResponseStep(index: 2, text: "done", thinking: "检查完毕")], finalText: "done")
        check(thinking.presented.map(\.id) == ["thought-thinking-0", "thought-tool-1", "thought-thinking-2", "thought"], "Preserve provider-supplied thinking between tools, including textless steps")
        let thinkingTurn = NativeConversationPresentation.turns([user] + thinking.presented, live: nil, running: false)[0]
        check(NativeConversationPresentation.sections(thinkingTurn.process).map(\.kind) == [.thinking, .tools, .thinking], "Thinking is separated from execution sections")
        let readBrief = NativeConversationPresentation.toolBrief(thinking.presented[1])
        check(readBrief.action == "读取" && readBrief.detail == "Sources/AGYApp.swift #L1-40", "Tool brief extracts concise file path and line range")
        let cmdBrief = NativeConversationPresentation.toolBrief(name: "run_command", parameters: .object(["CommandLine": .string("cd /workspace && git status -s"), "toolSummary": .string("Check git status")]))
        check(cmdBrief.action == "命令" && cmdBrief.detail.contains("Check git status") && cmdBrief.detail.contains("git status -s"), "Command brief summarizes task and command")
        check(NativeConversationPresentation.summaryExcerpt("第一段\n\n第二段") == "第一段…", "Summary excerpts use source text only")
        let guided = AGYMessage(id: "guided", role: "assistant", text: "完成", tools: [AGYTool(id: "1", name: "read", state: "DONE", parameters: .object([:]), output: "output")], steps: [AGYResponseStep(index: 0, text: "先检查")], finalText: "完成", guidance: [AGYGuidance(id: "guidance-1", index: 1, text: "注意兼容旧版本")])
        let guidedTurns = NativeConversationPresentation.turns([user]+guided.presented, live: nil, running: false)
        check(guidedTurns.count == 1 && guidedTurns[0].conclusion?.text == "完成", "Mid-turn guidance stays inside the same process and does not split the answer")
        check(NativeConversationPresentation.sections(guidedTurns[0].process).map(\.kind) == [.summary, .guidance, .tools], "Guidance is distinguishable from provider summaries")
        func inbox(_ status: String, _ delivery: String = "queue") -> AGYInboxItem {
            AGYInboxItem(id: "i-" + status, sessionID: "s", delivery: delivery, status: status, text: "follow up", createdAt: 1, error: "", attachmentCount: 0)
        }
        check(inbox("pending", "steer").visibleInComposer && inbox("pending", "queue").visibleInComposer, "Waiting items remain visible in composer")
        check(inbox("held").visibleInComposer && inbox("unknown").visibleInComposer, "Held/uncertain items remain visible for user action")
        check(!inbox("delivered", "steer").visibleInComposer && !inbox("dispatching").visibleInComposer && !inbox("running").visibleInComposer && !inbox("done").visibleInComposer, "Dispatched/delivered items are hidden from bottom composer")
        let svgWriteMsg = AGYMessage(id: "svg-msg", role: "assistant", text: "已生成架构图", tools: [
            AGYTool(id: "1", name: "write_file", state: "DONE", parameters: .object([
                "Path": .string("/workspace/架构 图.svg"),
                "Content": .string("<svg viewBox=\"0 0 100 100\"><circle cx=\"50\" cy=\"50\" r=\"40\"/></svg>")
            ]), output: "Created file.")
        ], finalText: "已生成架构图")
        let svgToolPresented = svgWriteMsg.presented[0]
        check(NativeMediaReferences.writtenSVG(svgToolPresented).count == 1, "Extract written SVG from AGY write_file details[Content]")
        check(NativeMediaReferences.paths(svgToolPresented).first?.path == "/workspace/架构 图.svg", "Extract POSIX image path with spaces/Unicode from details[Path]")
        check(NativeMediaReferences.htmlDocument(language: "html", code: "<!doctype html><html><body><div>Hello</div></body></html>") != nil, "Recognize self-contained HTML preview blocks")
        check(NativeMediaReferences.htmlDocument(language: "swift", code: "let x = \"<html>\"") == nil, "Never treat non-HTML code blocks as HTML documents")
        let mcpInspect = NativeConversationPresentation.toolBrief(name: "mcp_agy-connected-devices_connected_device_inspect", parameters: .object(["toolSummary": .string("Inspect devices")]))
        check(mcpInspect.action == "本机设备探测" && mcpInspect.detail == "Inspect devices", "Human-readable MCP connected device inspect label")
        let mcpCustom = NativeConversationPresentation.toolBrief(name: "mcp_github_list_pull_requests", parameters: .object(["Description": .string("List PRs")]))
        check(mcpCustom.action == "MCP · list pull requests" && mcpCustom.detail == "List PRs", "Generic MCP tool label formatting")
        let stepsBrief = NativeConversationPresentation.toolBrief(name: "update_steps", parameters: .object([:]))
        check(stepsBrief.action == "更新步骤", "update_steps human-readable label")
        let editMsg = AGYMessage(id: "diff-msg", role: "assistant", text: "已修改", tools: [
            AGYTool(id: "1", name: "edit_file", state: "DONE", parameters: .object([
                "path": .string("/home/ubuntu/test/AGY-iPhone/Sources/AGYApp.swift"),
                "target": .string("let a = 1\nlet b = 2\nlet c = 3"),
                "replacement": .string("let a = 1\nlet b = 20\nlet d = 4\nlet c = 3")
            ]), output: "Edited file"),
            AGYTool(id: "2", name: "edit_file", state: "DONE", parameters: .object([
                "Path": .string("/home/ubuntu/test/AGY-iPhone/Sources/NativeCore.swift")
            ]), output: "Made 1 replacement (+5/-2 lines).")
        ], finalText: "已修改")
        let diffStats = NativeConversationPresentation.fileDiffStats(from: editMsg.presented)
        check(diffStats.count == 2, "Aggregate file diff stats per edited file")
        check(diffStats[0].fileName == "AGYApp.swift" && diffStats[0].added == 2 && diffStats[0].removed == 1, "Trim common prefix/suffix and count changed lines case-insensitively")
        check(diffStats[1].fileName == "NativeCore.swift" && diffStats[1].added == 5 && diffStats[1].removed == 2, "Fallback diff counts from toolOutput")

        // Incremental turn cache equivalence, invalidation, session switching, and benchmark
        func turnsDeepEqual(_ lhs: [NativeConversationTurn], _ rhs: [NativeConversationTurn]) -> Bool {
            guard lhs.count == rhs.count && lhs == rhs else { return false }
            for (a, b) in zip(lhs, rhs) {
                if a.id != b.id || a.user != b.user || a.process != b.process || a.conclusion != b.conclusion ||
                   a.running != b.running || a.sections != b.sections || a.thinkingMessages != b.thinkingMessages ||
                   a.executionSections != b.executionSections || a.toolMessages != b.toolMessages ||
                   a.fileChanges != b.fileChanges || a.toolDiffCounts != b.toolDiffCounts ||
                   a.surfacedToolSVGs != b.surfacedToolSVGs || a.settledSummary != b.settledSummary ||
                   a.fingerprint != b.fingerprint {
                    return false
                }
            }
            return true
        }
        func makeSession(id: String, revision: Int, running: Bool, messages: [AGYMessage]) -> AGYSession {
            AGYSession(id: id, name: "Bench", cwd: "/workspace", model: "test", mode: "plan", modified: 1, running: running, conversationID: id, error: "", revision: revision, messages: messages)
        }
        func makeHistoricalTurn(index: Int) -> [AGYMessage] {
            let userMsg = AGYMessage(id: "u-\(index)", role: "user", text: "请更新模块 \(index)")
            let editTool = AGYTool(
                id: "1",
                name: "edit_file",
                state: "DONE",
                parameters: .object([
                    "Path": .string("/workspace/Sources/Module\(index).swift"),
                    "Target": .string("let version = \(index)\nlet stable = true\nlet oldLine = \(index)"),
                    "Replacement": .string("let version = \(index + 1)\nlet stable = true\nlet newLine = \(index * 2)")
                ]),
                output: "Edited file (+2/-2 lines)."
            )
            let svgTool = AGYTool(
                id: "2",
                name: "write_file",
                state: "DONE",
                parameters: .object([
                    "Path": .string("/workspace/docs/diagram-\(index).svg"),
                    "Content": .string("<svg viewBox=\"0 0 60 60\"><rect width=\"\(index + 10)\" height=\"20\"/></svg>")
                ]),
                output: "Created file."
            )
            let assistantMsg = AGYMessage(
                id: "a-\(index)",
                role: "assistant",
                text: "已完成模块 \(index) 更新",
                tools: [editTool, svgTool],
                steps: [
                    AGYResponseStep(index: 0, text: "分析模块 \(index)", thinking: "检查依赖 \(index)"),
                    AGYResponseStep(index: 3, text: "已完成模块 \(index) 更新")
                ],
                finalText: "已完成模块 \(index) 更新"
            )
            return [userMsg, assistantMsg]
        }

        // 1. Multi-turn streaming sequence with tool updates, guidance, and running true -> false transition
        var cache = NativeConversationPresentationCache()
        var seqMessages = makeHistoricalTurn(index: 0) + makeHistoricalTurn(index: 1)
        let activeUser = AGYMessage(id: "u-live", role: "user", text: "继续优化")
        let liveAssistantTick1 = AGYMessage(
            id: "a-live",
            role: "assistant",
            text: "正在处理",
            tools: [AGYTool(id: "1", name: "edit_file", state: "RUNNING", parameters: .object(["Path": .string("/workspace/Sources/Live.swift"), "Target": .string("old"), "Replacement": .string("new")]), output: "")],
            steps: [AGYResponseStep(index: 0, text: "正在处理", thinking: "思考中")],
            finalText: ""
        )
        seqMessages.append(contentsOf: [activeUser, liveAssistantTick1])
        let s1 = makeSession(id: "sess-1", revision: 1, running: true, messages: seqMessages)
        cache.update(session: s1)
        let full1 = NativeConversationPresentation.turns(seqMessages.flatMap(\.presented), live: nil, running: true)
        check(turnsDeepEqual(cache.turns, full1), "Initial streaming session matches full rebuild")
        check(cache.lastRebuildStats.rebuiltTurns == 3 && cache.lastRebuildStats.reusedTurns == 0, "Initial load builds all 3 turns")

        // Same revision/running is a no-op
        cache.update(session: s1)
        check(cache.lastRebuildStats.rebuiltTurns == 0 && cache.lastRebuildStats.reusedTurns == 3, "Identical session revision skips rebuild")

        // Tick 2: tool finishes + mid-turn guidance added
        let liveAssistantTick2 = AGYMessage(
            id: "a-live",
            role: "assistant",
            text: "正在验证修改",
            tools: [
                AGYTool(id: "1", name: "edit_file", state: "DONE", parameters: .object(["Path": .string("/workspace/Sources/Live.swift"), "Target": .string("old"), "Replacement": .string("new")]), output: "Edited (+1/-1 lines)."),
                AGYTool(id: "2", name: "write_file", state: "DONE", parameters: .object(["Path": .string("/workspace/live.svg"), "Content": .string("<svg><circle r=\"5\"/></svg>")]), output: "Written")
            ],
            steps: [AGYResponseStep(index: 0, text: "正在验证修改", thinking: "思考中")],
            finalText: "",
            guidance: [AGYGuidance(id: "g-1", index: 1, text: "保持兼容性")]
        )
        seqMessages[seqMessages.count - 1] = liveAssistantTick2
        let s2 = makeSession(id: "sess-1", revision: 2, running: true, messages: seqMessages)
        cache.update(session: s2)
        let full2 = NativeConversationPresentation.turns(seqMessages.flatMap(\.presented), live: nil, running: true)
        check(turnsDeepEqual(cache.turns, full2), "Streaming tool + guidance update matches full rebuild")
        check(cache.lastRebuildStats.reusedTurns == 2 && cache.lastRebuildStats.rebuiltTurns == 1, "Historical turns reused while only trailing turn rebuilds")

        // Tick 3: running transitions true -> false with finalText populated
        let liveAssistantFinal = AGYMessage(
            id: "a-live",
            role: "assistant",
            text: "优化完成",
            tools: liveAssistantTick2.tools,
            steps: liveAssistantTick2.steps,
            finalText: "优化完成",
            guidance: liveAssistantTick2.guidance
        )
        seqMessages[seqMessages.count - 1] = liveAssistantFinal
        let s3 = makeSession(id: "sess-1", revision: 3, running: false, messages: seqMessages)
        cache.update(session: s3)
        let full3 = NativeConversationPresentation.turns(seqMessages.flatMap(\.presented), live: nil, running: false)
        check(turnsDeepEqual(cache.turns, full3), "Running true -> false transition matches full rebuild")
        check(cache.turns.last?.conclusion?.text == "优化完成", "Trailing turn promotes conclusion on completion")
        check(cache.turns.last?.fileChanges.count == 2 && cache.turns.last?.surfacedToolSVGs.count == 1, "Trailing turn populates fileChanges and surfacedToolSVGs on completion")
        check(cache.lastRebuildStats.reusedTurns == 2 && cache.lastRebuildStats.rebuiltTurns == 1, "Completion rebuilds only trailing turn once")

        // Tick 4: running transitions true -> false even with identical messages
        let s4Running = makeSession(id: "sess-1", revision: 4, running: true, messages: seqMessages)
        cache.update(session: s4Running)
        check(cache.turns.last?.conclusion == nil && cache.turns.last?.fileChanges.isEmpty == true, "Running trailing turn folds conclusion and defers diffs")
        let s5Stopped = makeSession(id: "sess-1", revision: 5, running: false, messages: seqMessages)
        cache.update(session: s5Stopped)
        let full5 = NativeConversationPresentation.turns(seqMessages.flatMap(\.presented), live: nil, running: false)
        check(turnsDeepEqual(cache.turns, full5), "Running transition without message mutation invalidates and rebuilds trailing turn")
        check(cache.lastRebuildStats.reusedTurns == 2 && cache.lastRebuildStats.rebuiltTurns == 1, "Only trailing turn rebuilds on running flag flip")

        // Session switch and nil clear
        let otherSession = makeSession(id: "sess-2", revision: 1, running: false, messages: makeHistoricalTurn(index: 99))
        cache.update(session: otherSession)
        check(cache.turns.count == 1 && cache.turns[0].id == "u-99" && cache.cachedTurnCount == 1 && cache.cachedMessageCount == 2, "Switching session clears prior cached turns and messages")
        cache.update(session: nil)
        check(cache.turns.isEmpty && cache.presentedMessages.isEmpty && cache.cachedTurnCount == 0 && cache.cachedMessageCount == 0, "Setting selected session to nil clears all cached state")

        // 2. Benchmark over 120 historical turns across 50 streaming ticks
        let historicalTurnCount = 120
        let tickCount = 50
        var benchMessages: [AGYMessage] = []
        benchMessages.reserveCapacity(historicalTurnCount * 2 + 2)
        for i in 0..<historicalTurnCount {
            benchMessages.append(contentsOf: makeHistoricalTurn(index: i))
        }
        benchMessages.append(AGYMessage(id: "u-bench-live", role: "user", text: "流式基准测试"))
        benchMessages.append(AGYMessage(id: "a-bench-live", role: "assistant", text: "开始", steps: [AGYResponseStep(index: 0, text: "开始")], finalText: ""))

        var benchCache = NativeConversationPresentationCache()
        benchCache.update(session: makeSession(id: "bench", revision: 0, running: true, messages: benchMessages))

        var fullRebuildElapsed: Double = 0
        var incrementalElapsed: Double = 0
        var streamedText = "开始"
        for tick in 1...tickCount {
            streamedText += " token-\(tick)"
            benchMessages[benchMessages.count - 1] = AGYMessage(
                id: "a-bench-live",
                role: "assistant",
                text: streamedText,
                steps: [AGYResponseStep(index: 0, text: streamedText, thinking: "推理中 \(tick)")],
                finalText: ""
            )
            let snap = makeSession(id: "bench", revision: tick, running: true, messages: benchMessages)

            let t0 = Date().timeIntervalSinceReferenceDate
            let fullFlat = benchMessages.flatMap(\.presented)
            let fullTurns = NativeConversationPresentation.turns(fullFlat, live: nil, running: snap.running)
            fullRebuildElapsed += Date().timeIntervalSinceReferenceDate - t0

            let t1 = Date().timeIntervalSinceReferenceDate
            benchCache.update(session: snap)
            incrementalElapsed += Date().timeIntervalSinceReferenceDate - t1

            check(benchCache.lastRebuildStats.reusedTurns == historicalTurnCount && benchCache.lastRebuildStats.rebuiltTurns == 1, "Benchmark tick \(tick) reuses all \(historicalTurnCount) historical turns")
            if tick == 1 || tick == tickCount {
                check(turnsDeepEqual(benchCache.turns, fullTurns), "Benchmark tick \(tick) matches full rebuild output")
            }
        }
        let fullMs = fullRebuildElapsed * 1000.0
        let incMs = incrementalElapsed * 1000.0
        let speedup = fullRebuildElapsed / max(incrementalElapsed, 1e-9)
        print(String(format: "Benchmark (%d historical turns x %d ticks): full=%.2f ms (%.3f ms/tick), incremental=%.2f ms (%.3f ms/tick), speedup=%.1fx", historicalTurnCount, tickCount, fullMs, fullMs / Double(tickCount), incMs, incMs / Double(tickCount), speedup))
        check(incrementalElapsed < fullRebuildElapsed, "Incremental turn cache is faster than full rebuild over \(historicalTurnCount) historical turns")

        // 3. Lightweight tool diff counts equivalence and benchmark
        func checkDiffCountsMatch(_ msg: ChatMessage, expectedAdded: Int, expectedRemoved: Int, _ label: String) {
            let full = NativeConversationPresentation.computeToolDiff(msg)
            let light = NativeConversationPresentation.computeToolDiffCounts(msg)
            check(
                light.added == full.added && light.removed == full.removed &&
                light.added == expectedAdded && light.removed == expectedRemoved,
                "\(label): light=(\(light.added),\(light.removed)) full=(\(full.added),\(full.removed)) expected=(\(expectedAdded),\(expectedRemoved))"
            )
        }

        let diffCasesMsg = AGYMessage(id: "diff-cases", role: "assistant", text: "完成", tools: [
            AGYTool(id: "w-lf", name: "write_file", state: "DONE", parameters: .object([
                "Path": .string("/workspace/a.txt"),
                "Content": .string("line1\nline2\nline3")
            ]), output: "Written"),
            AGYTool(id: "w-crlf", name: "write_to_file", state: "DONE", parameters: .object([
                "Path": .string("/workspace/b.txt"),
                "CodeContent": .string("line1\r\nline2\r\n")
            ]), output: "Written"),
            AGYTool(id: "w-cr", name: "write", state: "DONE", parameters: .object([
                "Path": .string("/workspace/c.txt"),
                "content": .string("a\rb\rc\r\r\nd")
            ]), output: "Written"),
            AGYTool(id: "w-empty", name: "write_file", state: "DONE", parameters: .object([
                "Path": .string("/workspace/empty.txt"),
                "Content": .string("")
            ]), output: "Written"),
            AGYTool(id: "e-multi", name: "multi_replace_file_content", state: "DONE", parameters: .object([
                "TargetFile": .string("/workspace/multi.swift"),
                "ReplacementChunks": .array([
                    .object([
                        "TargetContent": .string("let a = 1\r\nlet b = 2\r\nlet c = 3"),
                        "ReplacementContent": .string("let a = 1\nlet b = 20\nlet d = 4\nlet c = 3")
                    ]),
                    .object([
                        "TargetContent": .string("x\ry\rz"),
                        "ReplacementContent": .string("x\rz")
                    ]),
                    .object([
                        "TargetContent": .string("same1\r\nsame2"),
                        "ReplacementContent": .string("same1\nsame2")
                    ])
                ])
            ]), output: "Edited"),
            AGYTool(id: "e-summary", name: "edit_file", state: "DONE", parameters: .object([
                "Path": .string("/workspace/summary.swift")
            ]), output: "Chunk 1 (+4/-1 lines). Chunk 2 (+3/-2 line)."),
            AGYTool(id: "e-unified", name: "replace_file_content", state: "DONE", parameters: .object([
                "Path": .string("/workspace/unified.swift")
            ]), output: "--- a/unified.swift\r\n+++ b/unified.swift\r\n@@ -1,3 +1,4 @@\r\n context\r\n-old1\r\n-old2\r\n+new1\r\n+new2\r\n+new3\r\n"),
            AGYTool(id: "e-nopath", name: "edit_file", state: "DONE", parameters: .object([
                "old_string": .string("a\nb\nc"),
                "new_string": .string("a\nb1\nb2\nc")
            ]), output: "Edited"),
            AGYTool(id: "r-read", name: "read_file", state: "DONE", parameters: .object([
                "Path": .string("/workspace/a.txt")
            ]), output: "+not a diff\n-not a diff")
        ], finalText: "完成")

        let diffPresented = diffCasesMsg.presented
        let byID = Dictionary(uniqueKeysWithValues: diffPresented.map { ($0.id, $0) })
        checkDiffCountsMatch(byID["diff-cases-tool-w-lf"]!, expectedAdded: 3, expectedRemoved: 0, "write_file LF lines")
        checkDiffCountsMatch(byID["diff-cases-tool-w-crlf"]!, expectedAdded: 3, expectedRemoved: 0, "write_to_file CRLF with trailing newline")
        checkDiffCountsMatch(byID["diff-cases-tool-w-cr"]!, expectedAdded: 5, expectedRemoved: 0, "write CR and mixed CR/CRLF")
        checkDiffCountsMatch(byID["diff-cases-tool-w-empty"]!, expectedAdded: 0, expectedRemoved: 0, "write_file empty content")
        checkDiffCountsMatch(byID["diff-cases-tool-e-multi"]!, expectedAdded: 2, expectedRemoved: 2, "multi_replace_file_content mixed line endings and unchanged chunk")
        checkDiffCountsMatch(byID["diff-cases-tool-e-summary"]!, expectedAdded: 7, expectedRemoved: 3, "diffSummaryRegex output fallback")
        checkDiffCountsMatch(byID["diff-cases-tool-e-unified"]!, expectedAdded: 3, expectedRemoved: 2, "unified diff output fallback ignoring +++/--- headers")
        checkDiffCountsMatch(byID["diff-cases-tool-e-nopath"]!, expectedAdded: 2, expectedRemoved: 1, "edit_file omitting file path")
        checkDiffCountsMatch(byID["diff-cases-tool-r-read"]!, expectedAdded: 0, expectedRemoved: 0, "non-edit/write tool returns zero counts")

        let toolCallEdit = ChatMessage(
            id: "tc-edit",
            value: try WireValue.parse(#"{"role":"assistant","content":[{"type":"toolCall","name":"edit","arguments":{"old_text":"alpha\r\nbeta\r\ngamma","new_text":"alpha\r\nbeta2\r\ngamma"}}]}"#)
        )
        checkDiffCountsMatch(toolCallEdit, expectedAdded: 1, expectedRemoved: 1, "toolCall content block edit")

        let settledDiffTurn = NativeConversationPresentation.turns([user] + diffPresented + [toolCallEdit], live: nil, running: false)[0]
        check(settledDiffTurn.toolDiffCounts["diff-cases-tool-w-lf"] == NativeDiffCounts(added: 3, removed: 0), "Settled turn precomputes write tool diff counts")
        check(settledDiffTurn.toolDiffCounts["diff-cases-tool-e-multi"] == NativeDiffCounts(added: 2, removed: 2), "Settled turn precomputes multi-chunk edit diff counts")
        check(settledDiffTurn.toolDiffCounts["diff-cases-tool-e-summary"] == NativeDiffCounts(added: 7, removed: 3), "Settled turn precomputes regex fallback diff counts")
        check(settledDiffTurn.toolDiffCounts["diff-cases-tool-e-unified"] == NativeDiffCounts(added: 3, removed: 2), "Settled turn precomputes unified diff fallback counts")
        check(settledDiffTurn.toolDiffCounts["diff-cases-tool-e-nopath"] == nil, "Edit omitting file path is absent from turn.toolDiffCounts and falls back cleanly")
        check(settledDiffTurn.toolDiffCounts["tc-edit"] == nil, "toolCall content block is absent from turn.toolDiffCounts and falls back cleanly")

        let runningDiffTurn = NativeConversationPresentation.turns([user] + diffPresented, live: nil, running: true)[0]
        check(runningDiffTurn.toolDiffCounts.isEmpty, "Running turn leaves toolDiffCounts empty")

        // Benchmark: computeToolDiffCounts vs full computeToolDiff on large edits and writes
        var largeOldLines: [String] = []
        var largeNewLines: [String] = []
        largeOldLines.reserveCapacity(2000)
        largeNewLines.reserveCapacity(2010)
        for i in 0..<2000 {
            let line = "    let value_\(i) = computeMetric(index: \(i), label: \"segment-\(i)\")"
            largeOldLines.append(line)
            if i == 1000 {
                for j in 0..<12 {
                    largeNewLines.append("    let inserted_\(j) = \(j * 2)")
                }
            } else if i == 1001 || i == 1002 {
                continue
            } else {
                largeNewLines.append(line)
            }
        }
        let largeEditPayload = AGYMessage(id: "bench-diff", role: "assistant", text: "done", tools: [
            AGYTool(id: "edit", name: "edit_file", state: "DONE", parameters: .object([
                "Path": .string("/workspace/Sources/LargeFile.swift"),
                "Target": .string(largeOldLines.joined(separator: "\r\n")),
                "Replacement": .string(largeNewLines.joined(separator: "\r\n"))
            ]), output: "Edited"),
            AGYTool(id: "write", name: "write_file", state: "DONE", parameters: .object([
                "Path": .string("/workspace/Sources/LargeWrite.swift"),
                "Content": .string(largeNewLines.joined(separator: "\r\n"))
            ]), output: "Written")
        ], finalText: "done").presented
        let largeEditMsg = largeEditPayload[0]
        let largeWriteMsg = largeEditPayload[1]
        checkDiffCountsMatch(largeEditMsg, expectedAdded: 12, expectedRemoved: 3, "Large edit counts match full diff")
        checkDiffCountsMatch(largeWriteMsg, expectedAdded: 2009, expectedRemoved: 0, "Large write counts match full diff")

        let diffBenchIterations = 40
        let tFullStart = Date().timeIntervalSinceReferenceDate
        var fullChecksum = 0
        for _ in 0..<diffBenchIterations {
            let d1 = NativeConversationPresentation.computeToolDiff(largeEditMsg)
            let d2 = NativeConversationPresentation.computeToolDiff(largeWriteMsg)
            fullChecksum += d1.added + d1.removed + d2.added + d2.removed
        }
        let fullDiffElapsed = Date().timeIntervalSinceReferenceDate - tFullStart

        let tLightStart = Date().timeIntervalSinceReferenceDate
        var lightChecksum = 0
        for _ in 0..<diffBenchIterations {
            let c1 = NativeConversationPresentation.computeToolDiffCounts(largeEditMsg)
            let c2 = NativeConversationPresentation.computeToolDiffCounts(largeWriteMsg)
            lightChecksum += c1.added + c1.removed + c2.added + c2.removed
        }
        let lightDiffElapsed = Date().timeIntervalSinceReferenceDate - tLightStart

        check(lightChecksum == fullChecksum, "Large diff benchmark checksums match")
        let fullDiffMs = fullDiffElapsed * 1000.0
        let lightDiffMs = lightDiffElapsed * 1000.0
        let diffSpeedup = fullDiffElapsed / max(lightDiffElapsed, 1e-9)
        print(String(format: "Diff benchmark (%d iterations x 2000-line edit+write): full=%.2f ms, counts=%.2f ms, speedup=%.1fx", diffBenchIterations, fullDiffMs, lightDiffMs, diffSpeedup))
        check(lightDiffElapsed < fullDiffElapsed, "Lightweight computeToolDiffCounts is faster than full computeToolDiff on large edits")

        let normalizedSpacedLink = NativeDownloadLinks.normalizedMarkdown("请查看 [项目文档] (https://example.com/文档 说明.pdf)")
        check(normalizedSpacedLink == "请查看 [项目文档](https://example.com/%E6%96%87%E6%A1%A3%20%E8%AF%B4%E6%98%8E.pdf)", "Normalize whitespace between ] and ( and percent-encode Unicode URL")
        let normalizedParenLink = NativeDownloadLinks.normalizedMarkdown("[Swift](https://en.wikipedia.org/wiki/Swift_(programming_language))")
        check(normalizedParenLink == "[Swift](<https://en.wikipedia.org/wiki/Swift_(programming_language)>)", "Wrap URLs containing parentheses in angle brackets for CommonMark")
        check(NativeDownloadLinks.resolveLinkDestination("www.apple.com")?.absoluteString == "https://www.apple.com", "Prepend https scheme for www destinations")
        check(NativeDownloadLinks.resolveLinkDestination("file:///home/ubuntu/AGYApp.swift#L10-L20")?.fragment == "L10-L20", "Preserve line-range fragments in file links")

        // AGY-PC aligned ToolPresentation & unified settled summary checks
        let sameIdxMsg = AGYMessage(
            id: "same-idx",
            role: "assistant",
            text: "完成",
            tools: [AGYTool(id: "0", name: "read_file", state: "DONE", parameters: .object(["Path": .string("/workspace/A.swift")]), output: "Showing lines 1-20 of 50\nlet x = 1")],
            steps: [AGYResponseStep(index: 0, text: "", thinking: "先检查文件 A.swift")],
            finalText: "完成"
        )
        check(sameIdxMsg.presented.map(\.id) == ["same-idx-thinking-0", "same-idx-tool-0", "same-idx"], "Thinking precedes tool when sharing the same step index")

        let chain = NativeToolExecutionAnalyzer.splitCommandChain(#"echo "a && b" && /usr/bin/git status -s; ls -la"#)
        check(chain == [#"echo "a && b""#, "/usr/bin/git status -s", "ls -la"], "Split chained shell commands while respecting quotes")
        let multiline = NativeToolExecutionAnalyzer.splitCommandChain("python3 - <<'EOF'\nprint('hi')\nEOF")
        check(multiline.count == 1, "Preserve multiline/heredoc script as single command block")

        let parsedCmd = NativeToolExecutionAnalyzer.parseCommandOutput("Command exited with code 0.\n\nCommand output:\nM Sources/AGYApp.swift\n")
        check(parsedCmd.exitCode == 0 && parsedCmd.outputBody == "M Sources/AGYApp.swift" && !parsedCmd.isBackground, "Parse command exit code and body cleanly")

        let cmdToolMsg = AGYMessage(
            id: "cmd-test",
            role: "assistant",
            text: "ok",
            tools: [AGYTool(
                id: "1",
                name: "run_command",
                state: "DONE",
                parameters: .object([
                    "CommandLine": .string("cd /home/ubuntu/test/AGY-iPhone && /usr/bin/git status -s && git log -1"),
                    "toolSummary": .string("检查仓库状态")
                ]),
                output: "Command exited with code 0.\nCommand output:\nM Sources/AGYApp.swift\nM Sources/NativeCore.swift"
            )],
            finalText: "ok"
        )
        let cmdSummary = NativeToolExecutionAnalyzer.analyzeSummary(cmdToolMsg.presented[0])
        check(cmdSummary.category == .command && cmdSummary.headline == "检查仓库状态" && cmdSummary.subline.contains("git status -s") && cmdSummary.subline.contains("(+1)"), "Analyze command summary with leading cd stripped and chain count")
        check(cmdSummary.outcomeBadge == "退出码 0 · 2 行" && cmdSummary.outcomeTone == .success, "Compute command outcome badge and line count")
        let cmdDetail = NativeToolExecutionAnalyzer.analyzeDetail(cmdToolMsg.presented[0], precomputed: cmdSummary)
        check(cmdDetail.workingDirectory == "/home/ubuntu/test/AGY-iPhone" && cmdDetail.commandSegments.count == 2 && cmdDetail.outputLineCount == 2, "Analyze full command detail with cwd and segments")

        let readSummary = NativeToolExecutionAnalyzer.analyzeSummary(sameIdxMsg.presented[1])
        check(readSummary.category == .read && readSummary.outcomeBadge == "20/50 行", "Parse Showing lines header into read outcome badge")
        let readDetail = NativeToolExecutionAnalyzer.analyzeDetail(sameIdxMsg.presented[1], precomputed: readSummary)
        check(readDetail.lineRangeLabel == "第 1–20 行 / 共 50 行" && readDetail.outputBody == "let x = 1", "Strip Showing lines header from read output body")

        let checklistMsg = AGYMessage(
            id: "steps-test",
            role: "assistant",
            text: "ok",
            tools: [AGYTool(
                id: "1",
                name: "update_steps",
                state: "DONE",
                parameters: .object([
                    "steps": .array([
                        .object(["title": .string("同步分支"), "status": .string("done")]),
                        .object(["title": .string("重构工具卡片"), "status": .string("in_progress")])
                    ])
                ]),
                output: "OK"
            )],
            finalText: "ok"
        )
        let checklistSummary = NativeToolExecutionAnalyzer.analyzeSummary(checklistMsg.presented[0])
        check(checklistSummary.category == .checklist && checklistSummary.headline == "重构工具卡片" && checklistSummary.outcomeBadge == "1/2 完成", "Analyze update_steps checklist summary")
        let checklistDetail = NativeToolExecutionAnalyzer.analyzeDetail(checklistMsg.presented[0], precomputed: checklistSummary)
        check(checklistDetail.checklistSteps.count == 2 && checklistDetail.checklistSteps[0].status == "done", "Parse update_steps checklist items")

        let inspectMsg = AGYMessage(
            id: "inspect-test",
            role: "assistant",
            text: "ok",
            tools: [AGYTool(
                id: "1",
                name: "mcp_agy-connected-devices_connected_device_inspect",
                state: "DONE",
                parameters: .object(["toolSummary": .string("Inspect devices")]),
                output: #"{"devices":[{"deviceID":"d1","platform":"windows","architecture":"x86_64","tools":["dotnet","powershell"],"elevated":false,"scpAvailable":true,"lastSeenAgo":2.4}]}"#
            )],
            finalText: "ok"
        )
        let inspectSummary = NativeToolExecutionAnalyzer.analyzeSummary(inspectMsg.presented[0])
        check(inspectSummary.category == .deviceInspect && inspectSummary.outcomeBadge == "1 台在线 · Windows", "Parse connected device inspect summary")
        let inspectDetail = NativeToolExecutionAnalyzer.analyzeDetail(inspectMsg.presented[0], precomputed: inspectSummary)
        check(inspectDetail.devices.count == 1 && inspectDetail.devices[0].tools == ["dotnet", "powershell"] && inspectDetail.devices[0].scpAvailable, "Parse connected device inspect details")

        let settledTurn = NativeConversationPresentation.turns([user] + sameIdxMsg.presented, live: nil, running: false)[0]
        check(settledTurn.settledSummary != nil && settledTurn.settledSummary!.title.contains("读取 1 个文件") && settledTurn.settledSummary!.title.contains("1 段思考"), "Compute unified settled process summary on completed turn")

        let fastCounts = NativeConversationPresentation.computeToolDiffCounts(editMsg.presented[0])
        check(fastCounts.added == 2 && fastCounts.removed == 1, "Fast diff counter matches full diff computation")
        let precomputedEditSummary = NativeToolExecutionAnalyzer.analyzeSummary(editMsg.presented[0], precomputedDiffCounts: NativeDiffCounts(added: 9, removed: 4))
        check(precomputedEditSummary.diffAdded == 9 && precomputedEditSummary.diffRemoved == 4, "analyzeSummary reuses precomputedDiffCounts when provided")

        // External host safety validation and redirect policy checks
        let blockedExternalURLs = [
            "https://127.0.0.1/a.png",
            "https://10.0.0.1/a.png",
            "https://172.16.0.1/a.png",
            "https://192.168.1.1/a.png",
            "https://100.64.0.1/a.png",
            "https://169.254.169.254/a.png",
            "https://0.0.0.0/a.png",
            "https://[::1]/a.png",
            "https://[fe80::1]/a.png",
            "https://[fc00::1]/a.png",
            "https://[fd12::1]/a.png",
            "https://[::]/a.png",
            "https://[::ffff:127.0.0.1]/a.png",
            "https://[::ffff:192.168.1.1]/a.png",
            "https://localhost/a.png",
            "https://sub.localhost/a.png",
            "https://localhost./a.png",
            "https://printer.local/a.png",
            "https://service.internal/a.png",
            "https://intranet/a.png",
            "https://127.1/a.png",
            "https://0177.0.0.1/a.png",
            "https://agy.yectech.uk/a.png",
            "http://example.org/a.png",
            "https://user:pass@example.org/a.png"
        ]
        let redirectPolicy = AGYExternalRedirectPolicy(gatewayHost: "custom-gw.example.com")
        let dummyResponse = HTTPURLResponse(url: URL(string: "https://example.org/start.png")!, statusCode: 302, httpVersion: nil, headerFields: nil)!
        let dummySession = URLSession(configuration: .ephemeral)
        let dummyTask = dummySession.dataTask(with: URL(string: "https://example.org/start.png")!)
        defer { dummySession.invalidateAndCancel() }

        for raw in blockedExternalURLs {
            let candidate = URL(string: raw)!
            check(!NativeDownloadLinks.isExternalFile(candidate), "isExternalFile must reject \(raw)")
            check(AGYExternalRedirectPolicy.sanitizedRedirect(for: URLRequest(url: candidate)) == nil, "Redirect policy must reject \(raw)")
            var callbackResult: URLRequest? = URLRequest(url: candidate)
            redirectPolicy.urlSession(dummySession, task: dummyTask, willPerformHTTPRedirection: dummyResponse, newRequest: URLRequest(url: candidate)) { redirected in
                callbackResult = redirected
            }
            check(callbackResult == nil, "Delegate redirect callback must reject \(raw)")
        }

        // Custom gateway host is also blocked on initial fetch and redirect
        let customGatewayURL = URL(string: "https://custom-gw.example.com/secret.png")!
        check(!NativeDownloadLinks.isExternalFile(customGatewayURL, gatewayHost: "custom-gw.example.com"), "isExternalFile must reject custom gateway host")
        check(AGYExternalRedirectPolicy.sanitizedRedirect(for: URLRequest(url: customGatewayURL), gatewayHost: "custom-gw.example.com") == nil, "Redirect policy must reject redirect back to custom gateway host")

        // Public HTTPS external hosts are allowed and sensitive headers are stripped on redirect
        let allowedExternalURLs = [
            "https://example.org/photo.png",
            "https://93.184.216.34/photo.png",
            "https://[2606:4700:4700::1111]/photo.png"
        ]
        for raw in allowedExternalURLs {
            let candidate = URL(string: raw)!
            check(NativeDownloadLinks.isExternalFile(candidate), "isExternalFile must allow public HTTPS host \(raw)")
            var req = URLRequest(url: candidate)
            req.setValue("Bearer secret-token", forHTTPHeaderField: "Authorization")
            req.setValue("sid=123", forHTTPHeaderField: "Cookie")
            req.setValue("image/png", forHTTPHeaderField: "Accept")
            let sanitized = AGYExternalRedirectPolicy.sanitizedRedirect(for: req, gatewayHost: "custom-gw.example.com")
            check(sanitized != nil, "Redirect policy must allow public HTTPS host \(raw)")
            check(sanitized?.value(forHTTPHeaderField: "Authorization") == nil, "Redirect policy must strip Authorization header")
            check(sanitized?.value(forHTTPHeaderField: "Cookie") == nil, "Redirect policy must strip Cookie header")
            check(sanitized?.value(forHTTPHeaderField: "Accept") == "image/png", "Redirect policy must preserve non-sensitive headers")
        }

        check(NativeDownloadLinks.files(in: "![local](https://127.0.0.1/a.png)\n![lan](https://192.168.1.1/b.png)\n![mdns](https://printer.local/c.png)", cwd: "/workspace").isEmpty, "Markdown extraction must ignore private, loopback, and local external links")

        print("Passed \(checks) conversation presentation and download link checks")
    }
}
