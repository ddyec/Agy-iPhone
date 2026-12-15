#if DEBUG
import SwiftUI
import UIKit

struct AGYSnapshotLaunch {
    let rawScenario: String
    let scenario: String
    let colorScheme: ColorScheme
    let handshake: Bool

    static func parse(_ raw: String, forceDark: Bool = false, handshake: Bool = false) -> AGYSnapshotLaunch {
        let dark = raw.hasSuffix("_dark") || forceDark
        let base = raw
            .replacingOccurrences(of: "_dark", with: "")
            .replacingOccurrences(of: "_light", with: "")
        return AGYSnapshotLaunch(rawScenario: raw, scenario: base, colorScheme: dark ? .dark : .light, handshake: handshake)
    }

    static var active: AGYSnapshotLaunch? {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "-AGYSnapshotScenario"), idx + 1 < args.count else {
            return nil
        }
        return parse(
            args[idx + 1],
            forceDark: args.contains("dark"),
            handshake: args.contains("-AGYSnapshotHandshake")
        )
    }
}

@MainActor private final class AGYSnapshotController: ObservableObject {
    @Published var rawScenario: String
    @Published var scenario: String
    @Published var colorScheme: ColorScheme
    @Published var store: AGYStore
    @Published var generation = 0
    let handshake: Bool
    private var lastCommand: String

    init(launch: AGYSnapshotLaunch) {
        self.rawScenario = launch.rawScenario
        self.scenario = launch.scenario
        self.colorScheme = launch.colorScheme
        self.handshake = launch.handshake
        self.lastCommand = launch.rawScenario
        self.store = AGYSnapshotFixtures.makeStore(for: launch.scenario)
    }

    private var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    func apply(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != lastCommand else { return }
        lastCommand = trimmed
        let next = AGYSnapshotLaunch.parse(trimmed, handshake: handshake)
        rawScenario = next.rawScenario
        scenario = next.scenario
        colorScheme = next.colorScheme
        store = AGYSnapshotFixtures.makeStore(for: next.scenario)
        generation += 1
    }

    func handle(_ url: URL) {
        guard url.scheme == "agy", url.host == "snapshot",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let raw = comps.queryItems?.first(where: { $0.name == "scenario" })?.value else { return }
        apply(raw)
    }

    func pollHandshakeLoop() async {
        guard handshake else { return }
        let nextFile = documentsURL.appendingPathComponent("next_scenario.txt")
        while !Task.isCancelled {
            if let content = try? String(contentsOf: nextFile, encoding: .utf8) {
                apply(content)
            }
            try? await Task.sleep(for: .milliseconds(180))
        }
    }

    func markRendered(_ expectedGeneration: Int) async {
        guard handshake else { return }
        let settleMs = (scenario == "conversation_media" || scenario == "downloaded_preview") ? 2200 : 950
        try? await Task.sleep(for: .milliseconds(settleMs))
        guard generation == expectedGeneration else { return }
        let readyFile = documentsURL.appendingPathComponent("ready_scenario.txt")
        try? Data(rawScenario.utf8).write(to: readyFile, options: .atomic)
    }
}

struct AGYSnapshotHost: View {
    @StateObject private var controller: AGYSnapshotController
    @StateObject private var downloader = AGYDownloadCoordinator()

    init(launch: AGYSnapshotLaunch) {
        _controller = StateObject(wrappedValue: AGYSnapshotController(launch: launch))
    }

    var body: some View {
        ZStack {
            scenarioContent
                .id(controller.generation)
                .environmentObject(controller.store)
                .environment(\.openURL, downloader.openURLAction)
                .environment(\.nativeWorkspace, controller.store.cwd)
                .environment(\.nativeSessionID, controller.store.selected?.id ?? "")
        }
        .preferredColorScheme(controller.colorScheme)
        .onAppear {
            downloader.bind(controller.store)
        }
        .onChange(of: controller.generation) { _, _ in
            downloader.bind(controller.store)
        }
        .task {
            await controller.pollHandshakeLoop()
        }
        .task(id: controller.generation) {
            await controller.markRendered(controller.generation)
        }
        .onOpenURL { url in
            controller.handle(url)
        }
    }

    @ViewBuilder private var scenarioContent: some View {
        switch controller.scenario {
        case "connection":
            AGYConnection()
        case "home", "files", "history", "settings", "conversation_rich", "conversation_media", "conversation_running":
            AGYRoot(downloader: downloader)
        case "configuration":
            AGYConfiguration()
        case "workspace_picker":
            NavigationStack {
                AGYWorkspacePicker()
            }
        case "diff_sheet":
            NativeDiffSheet(stat: AGYSnapshotFixtures.sampleDiffStat)
        case "files_picker":
            AGYFiles(picking: true)
        case "local_downloads":
            NavigationStack {
                AGYLocalDownloads()
            }
        case "downloaded_preview":
            NativeDownloadedFile(url: AGYSnapshotFixtures.sampleDownloadedURL())
        case "limits":
            NavigationStack {
                AGYLimitsView()
            }
        case "fullscreen_image":
            NativeFullScreenImageViewer(image: AGYSnapshotFixtures.samplePreviewImage()) {}
        default:
            AGYRoot(downloader: downloader)
        }
    }
}

@MainActor private enum AGYSnapshotFixtures {
    static func makeStore(for scenario: String) -> AGYStore {
        let store = AGYStore()
        store.snapshotMode = true
        store.gatewayReady = true
        store.fileBrowserReady = true
        store.queueReady = true
        store.steeringReady = true
        store.accountProfile = "demo-account"
        store.roots = ["/home/ubuntu/test", "/home/ubuntu/workspace"]
        store.cwd = "/home/ubuntu/test/AGY-iPhone"
        store.connection = "已就绪"

        let families = [
            AGYModelFamily(
                id: "gemini-4-neon",
                name: "Gemini 4 Neon",
                variants: [
                    AGYModelVariant(id: "gemini-4-neon-low", effort: "low"),
                    AGYModelVariant(id: "gemini-4-neon-medium", effort: "medium"),
                    AGYModelVariant(id: "gemini-4-neon-high", effort: "high"),
                    AGYModelVariant(id: "gemini-4-neon-xhigh", effort: "xhigh")
                ],
                efforts: ["low", "medium", "high", "xhigh"],
                defaultEffort: "high"
            ),
            AGYModelFamily(
                id: "gemini-4-argon",
                name: "Gemini 4 Argon",
                variants: [
                    AGYModelVariant(id: "gemini-4-argon-low", effort: "low"),
                    AGYModelVariant(id: "gemini-4-argon-medium", effort: "medium"),
                    AGYModelVariant(id: "gemini-4-argon-high", effort: "high")
                ],
                efforts: ["low", "medium", "high"],
                defaultEffort: "medium"
            ),
            AGYModelFamily(
                id: "claude-opus-4-6",
                name: "Claude Opus 4.6",
                variants: [
                    AGYModelVariant(id: "claude-opus-4-6-medium", effort: "medium"),
                    AGYModelVariant(id: "claude-opus-4-6-high", effort: "high")
                ],
                efforts: ["medium", "high"],
                defaultEffort: "high"
            )
        ]
        store.families = families
        store.models = families.flatMap { f in
            f.variants.map { AGYModel(id: $0.id, name: "\(f.name) (\($0.effort))") }
        }
        store.model = "gemini-4-neon-xhigh"
        store.mode = "accept-edits"
        store.approvalMode = "review"
        store.setHomeConfigForSnapshot(AGYConfigurationMemory(
            model: "gemini-4-neon-xhigh",
            approvalMode: "review",
            mode: "accept-edits",
            workspace: "/home/ubuntu/test/AGY-iPhone"
        ))

        let now = Date().timeIntervalSince1970
        let richSession = makeRichCompletedSession(now: now)
        let runningSession = makeRunningSession(now: now)
        let olderSessions = [
            runningSession,
            richSession,
            AGYSession(
                id: "sess-perf",
                name: "优化长会话滚动帧率与发热量",
                cwd: "/home/ubuntu/test/AGY-iPhone",
                model: "gemini-4-argon-high",
                mode: "accept-edits",
                modified: now - 5_400,
                running: false,
                conversationID: "conv-perf",
                error: "",
                revision: 18,
                messages: [],
                baseModel: "gemini-4-argon",
                effort: "high",
                approvalMode: "turbo",
                approvals: [],
                inbox: []
            ),
            AGYSession(
                id: "sess-gateway",
                name: "排查网关 SSE 断连重连与 304 轮询",
                cwd: "/home/ubuntu/test/AGY-iPhone",
                model: "claude-opus-4-6-high",
                mode: "plan",
                modified: now - 92_000,
                running: false,
                conversationID: "conv-gateway",
                error: "",
                revision: 12,
                messages: [],
                baseModel: "claude-opus-4-6",
                effort: "high",
                approvalMode: "review",
                approvals: [],
                inbox: []
            ),
            AGYSession(
                id: "sess-svg",
                name: "生成系统架构 SVG 示意图与交付文档",
                cwd: "/home/ubuntu/test/AGY-Mac",
                model: "gemini-4-neon-high",
                mode: "accept-edits",
                modified: now - 260_000,
                running: false,
                conversationID: "conv-svg",
                error: "",
                revision: 9,
                messages: [],
                baseModel: "gemini-4-neon",
                effort: "high",
                approvalMode: "turbo",
                approvals: [],
                inbox: []
            )
        ]
        store.sessions = olderSessions

        store.snapshotMockListing = AGYFileListing(
            root: "/home/ubuntu/test/AGY-iPhone",
            path: "",
            entries: [
                AGYFileEntry(name: "Sources", path: "/home/ubuntu/test/AGY-iPhone/Sources", directory: true, size: 0, modified: now - 120),
                AGYFileEntry(name: "Server", path: "/home/ubuntu/test/AGY-iPhone/Server", directory: true, size: 0, modified: now - 3600),
                AGYFileEntry(name: "Widget", path: "/home/ubuntu/test/AGY-iPhone/Widget", directory: true, size: 0, modified: now - 7200),
                AGYFileEntry(name: "Tests", path: "/home/ubuntu/test/AGY-iPhone/Tests", directory: true, size: 0, modified: now - 14400),
                AGYFileEntry(name: "AGYApp.swift", path: "/home/ubuntu/test/AGY-iPhone/Sources/AGYApp.swift", directory: false, size: 64280, modified: now - 90),
                AGYFileEntry(name: "NativeTheme.swift", path: "/home/ubuntu/test/AGY-iPhone/Sources/NativeTheme.swift", directory: false, size: 4210, modified: now - 180),
                AGYFileEntry(name: "gateway.py", path: "/home/ubuntu/test/AGY-iPhone/Server/gateway.py", directory: false, size: 75744, modified: now - 86400),
                AGYFileEntry(name: "README.md", path: "/home/ubuntu/test/AGY-iPhone/README.md", directory: false, size: 5462, modified: now - 172800),
                AGYFileEntry(name: "architecture.svg", path: "/home/ubuntu/test/AGY-iPhone/architecture.svg", directory: false, size: 12840, modified: now - 1800),
                AGYFileEntry(name: "AGY-iPhone-resign.ipa", path: "/home/ubuntu/test/AGY-iPhone/dist/AGY-iPhone-resign.ipa", directory: false, size: 2_480_120, modified: now - 600)
            ]
        )

        store.snapshotMockDownloads = makeSampleDownloads()
        store.limits = AGYLimits(
            fetchedAt: now - 45,
            source: "cli",
            groups: [
                AGYLimitGroup(
                    name: "Gemini 4 Neon · 独立配额",
                    description: nil,
                    buckets: [
                        AGYLimitBucket(id: "g4n-5h", name: "5 小时额度", remaining_fraction: 0.84, reset_time: ISO8601DateFormatter().string(from: Date().addingTimeInterval(11_400)), window: "5h"),
                        AGYLimitBucket(id: "g4n-wk", name: "每周额度", remaining_fraction: 0.62, reset_time: ISO8601DateFormatter().string(from: Date().addingTimeInterval(260_000)), window: "weekly")
                    ]
                ),
                AGYLimitGroup(
                    name: "Gemini 4 Argon & Pro",
                    description: nil,
                    buckets: [
                        AGYLimitBucket(id: "g4a-5h", name: "5 小时额度", remaining_fraction: 0.24, reset_time: ISO8601DateFormatter().string(from: Date().addingTimeInterval(4_800)), window: "5h")
                    ]
                ),
                AGYLimitGroup(
                    name: "Claude & GPT 共享组",
                    description: nil,
                    buckets: [
                        AGYLimitBucket(id: "cg-5h", name: "5 小时额度", remaining_fraction: 0.08, reset_time: ISO8601DateFormatter().string(from: Date().addingTimeInterval(2_100)), window: "5h"),
                        AGYLimitBucket(id: "cg-wk", name: "每周额度", remaining_fraction: 0.45, reset_time: ISO8601DateFormatter().string(from: Date().addingTimeInterval(340_000)), window: "weekly")
                    ]
                )
            ]
        )

        switch scenario {
        case "connection":
            store.connected = false
            store.error = nil
        case "home":
            store.connected = true
            store.tab = 0
            store.selected = nil
            store.chatPath = []
            store.references = []
        case "conversation_rich":
            store.connected = true
            store.tab = 0
            store.selected = richSession
            store.chatPath = [richSession.id]
        case "conversation_media":
            let mediaSession = makeMediaSession(now: now)
            store.connected = true
            store.tab = 0
            store.selected = mediaSession
            store.chatPath = [mediaSession.id]
        case "conversation_running":
            store.connected = true
            store.tab = 0
            store.connection = "等待你审批"
            store.selected = runningSession
            store.chatPath = [runningSession.id]
            store.references = [
                AGYFileEntry(name: "Sources/AGYApp.swift", path: "/home/ubuntu/test/AGY-iPhone/Sources/AGYApp.swift", directory: false, size: 64280, modified: now)
            ]
            store.draft = "优先跑一遍 NativePresentationTests 再打包"
        case "files":
            store.connected = true
            store.tab = 3
        case "history":
            store.connected = true
            store.tab = 1
            store.selected = richSession
        case "settings":
            store.connected = true
            store.tab = 2
        case "configuration", "workspace_picker", "files_picker", "local_downloads", "downloaded_preview", "limits", "diff_sheet", "fullscreen_image":
            store.connected = true
            store.selected = nil
        default:
            store.connected = true
        }

        return store
    }

    private static func makeRichCompletedSession(now: Double) -> AGYSession {
        let finalMarkdown = """
        ## iOS 26 Liquid Glass 重构已完成

        已按照 Apple HIG 完成全界面适配，并修复了 [AGYApp.swift](file:///home/ubuntu/test/AGY-iPhone/Sources/AGYApp.swift#L90-L120) 与 [GitHub 仓库](https://github.com/ddyec/Agy-iPhone) 中登记的 Markdown 超链接绑定问题。

        | 模块 | 改造亮点 | 状态 |
        | --- | --- | --- |
        | 底部输入舱 | 悬浮 `.glassEffect` + 互动胶囊 | 已完成 |
        | 超链接渲染 | `[文字](URL)` 准确绑定并支持裸链接 | 已修复 |
        | 导航与底栏 | 原生 `Tab` API + 滚动收起 | 已完成 |

        ```swift
        GlassEffectContainer(spacing: 8) {
            AGYComposerInputRow(...)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        }
        ```
        """

        return AGYSession(
            id: "sess-ios26",
            name: "iOS 26 Liquid Glass 全界面升级",
            cwd: "/home/ubuntu/test/AGY-iPhone",
            model: "gemini-4-neon-xhigh",
            mode: "accept-edits",
            modified: now - 420,
            running: false,
            conversationID: "conv-ios26",
            error: "",
            revision: 24,
            messages: [
                AGYMessage(
                    id: "m1",
                    role: "user",
                    text: "请针对 iOS 26 全面重构 AGY-iPhone 的 UI 与交互，并修复 Markdown 超链接渲染问题。"
                ),
                AGYMessage(
                    id: "m2",
                    role: "assistant",
                    text: finalMarkdown,
                    tools: [
                        AGYTool(
                            id: "1",
                            name: "read_file",
                            state: "DONE",
                            parameters: .object([
                                "Path": .string("/home/ubuntu/test/AGY-iPhone/Sources/AGYApp.swift"),
                                "StartLine": .number(1),
                                "EndLine": .number(160)
                            ]),
                            output: "Read 160 lines."
                        ),
                        AGYTool(
                            id: "2",
                            name: "edit_file",
                            state: "DONE",
                            parameters: .object([
                                "Path": .string("/home/ubuntu/test/AGY-iPhone/Sources/NativeSelectableText.swift"),
                                "Target": .string("if let link = run.link {\n    result.addAttribute(.link, value: link, range: nsRange)\n}"),
                                "Replacement": .string("if let link = run.link {\n    applyLinkAttributes(url: link, range: nsRange, into: result)\n}\nbindFallbackMarkdownLinks(in: result)\nbindBareWebURLs(in: result)")
                            ]),
                            output: "Edited NativeSelectableText.swift (+4/-2 lines)."
                        ),
                        AGYTool(
                            id: "3",
                            name: "edit_file",
                            state: "DONE",
                            parameters: .object([
                                "Path": .string("/home/ubuntu/test/AGY-iPhone/Sources/AGYApp.swift"),
                                "Target": .string(".background(.bar)\n.overlay(alignment: .top) { Divider() }"),
                                "Replacement": .string(".glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))")
                            ]),
                            output: "Edited AGYApp.swift (+38/-9 lines)."
                        )
                    ],
                    steps: [
                        AGYResponseStep(
                            index: 0,
                            text: "先审校全部 15 个 SwiftUI 界面及 Markdown 渲染链路，确认需要适配 Liquid Glass 的控件层级。",
                            thinking: "Glass 应集中在导航层、TabBar、悬浮输入舱与控制胶囊，消息正文保持高对比语义面以维持 120Hz 流畅度。"
                        ),
                        AGYResponseStep(
                            index: 4,
                            text: finalMarkdown
                        )
                    ],
                    finalText: finalMarkdown
                )
            ],
            baseModel: "gemini-4-neon",
            effort: "xhigh",
            approvalMode: "review",
            approvals: [],
            inbox: []
        )
    }

    private static func makeMediaSession(now: Double) -> AGYSession {
        let svgDiagram = """
        <svg viewBox="0 0 360 160" xmlns="http://www.w3.org/2000/svg">
          <defs>
            <linearGradient id="g1" x1="0" y1="0" x2="1" y2="1">
              <stop offset="0%" stop-color="#0A66FF"/>
              <stop offset="100%" stop-color="#7C3AED"/>
            </linearGradient>
          </defs>
          <rect x="8" y="8" width="344" height="144" rx="20" fill="#F5F8FF" stroke="#D5E3FF" stroke-width="1.5"/>
          <rect x="24" y="48" width="92" height="62" rx="16" fill="url(#g1)"/>
          <text x="70" y="84" text-anchor="middle" fill="#FFFFFF" font-size="13" font-weight="700" font-family="-apple-system">iOS 26 UI</text>
          <path d="M122 79 L150 79" stroke="#0A66FF" stroke-width="2.5" stroke-linecap="round"/>
          <rect x="156" y="48" width="88" height="62" rx="16" fill="#FFFFFF" stroke="#0A66FF" stroke-width="1.5"/>
          <text x="200" y="84" text-anchor="middle" fill="#0F172A" font-size="12" font-weight="600" font-family="-apple-system">SSE 流同步</text>
          <path d="M250 79 L276 79" stroke="#7C3AED" stroke-width="2.5" stroke-linecap="round"/>
          <rect x="282" y="48" width="54" height="62" rx="16" fill="#16A34A"/>
          <text x="309" y="84" text-anchor="middle" fill="#FFFFFF" font-size="12" font-weight="700" font-family="-apple-system">AGY</text>
        </svg>
        """

        let body = """
        已生成架构示意图与产物包，可直接点击 SVG 矢量图全屏缩放或下载 [AGY-iPhone-2.0.0.ipa](sandbox:/workspace/dist/AGY-iPhone-2.0.0.ipa)：

        ```svg
        \(svgDiagram)
        ```
        """

        return AGYSession(
            id: "sess-media",
            name: "架构 SVG 矢量预览与产物交付",
            cwd: "/home/ubuntu/test/AGY-iPhone",
            model: "gemini-4-neon-xhigh",
            mode: "accept-edits",
            modified: now - 180,
            running: false,
            conversationID: "conv-media",
            error: "",
            revision: 11,
            messages: [
                AGYMessage(id: "mm1", role: "user", text: "帮我绘制系统架构 SVG 图并附上最新构建产物链接。"),
                AGYMessage(id: "mm2", role: "assistant", text: body, finalText: body)
            ],
            baseModel: "gemini-4-neon",
            effort: "xhigh",
            approvalMode: "turbo",
            approvals: [],
            inbox: []
        )
    }

    private static func makeRunningSession(now: Double) -> AGYSession {
        AGYSession(
            id: "sess-running",
            name: "执行 Xcode 26 模拟器构建与视觉回归",
            cwd: "/home/ubuntu/test/AGY-iPhone",
            model: "gemini-4-neon-xhigh",
            mode: "accept-edits",
            modified: now - 35,
            running: true,
            conversationID: "conv-running",
            error: "",
            revision: 31,
            messages: [
                AGYMessage(
                    id: "rm1",
                    role: "user",
                    text: "运行全部单元测试并验证 Release IPA 归档，完成后汇报结果。"
                ),
                AGYMessage(
                    id: "rm2",
                    role: "assistant",
                    text: "",
                    tools: [
                        AGYTool(
                            id: "1",
                            name: "run_command",
                            state: "DONE",
                            parameters: .object([
                                "CommandLine": .string("python3 -m unittest discover -s Server -v"),
                                "toolSummary": .string("运行服务端单元测试")
                            ]),
                            output: "Ran 28 tests in 3.2s — OK"
                        ),
                        AGYTool(
                            id: "2",
                            name: "run_command",
                            state: "RUNNING",
                            parameters: .object([
                                "CommandLine": .string("bash scripts/package.sh"),
                                "toolSummary": .string("归档 iOS 26 IPA 包")
                            ]),
                            output: ""
                        )
                    ],
                    steps: [
                        AGYResponseStep(
                            index: 0,
                            text: "后端 51 项单元测试全部通过，正在准备触发 iOS 26 原生归档构建。",
                            thinking: "在执行打包脚本前需要先确认审批权限，避免未经授权写入构建目录。"
                        )
                    ],
                    finalText: nil,
                    guidance: [
                        AGYGuidance(id: "g1", index: 1, text: "打包时记得顺便校验 AGYLiveActivity.appex 的签名完整性。")
                    ]
                )
            ],
            baseModel: "gemini-4-neon",
            effort: "xhigh",
            approvalMode: "review",
            approvals: [
                AGYApproval(
                    id: "apr-1",
                    sessionID: "sess-running",
                    tool: "run_command",
                    parameters: .object([
                        "CommandLine": .string("bash scripts/package.sh && python3 scripts/verify-ipa.py dist/AGY-iPhone-resign.ipa"),
                        "WaitMsBeforeAsync": .number(10000)
                    ]),
                    createdAt: now - 12,
                    expiresAt: now + 108
                )
            ],
            inbox: [
                AGYInboxItem(
                    id: "inb-1",
                    sessionID: "sess-running",
                    delivery: "queue",
                    status: "pending",
                    text: "归档完成后，把所有界面在深色模式下再复查一遍",
                    createdAt: now - 8,
                    error: "",
                    attachmentCount: 0
                )
            ]
        )
    }

    static var sampleDiffStat: NativeFileDiffStat {
        NativeFileDiffStat(
            path: "/home/ubuntu/test/AGY-iPhone/Sources/NativeSelectableText.swift",
            fileName: "NativeSelectableText.swift",
            directory: "AGY-iPhone/Sources",
            added: 9,
            removed: 3,
            lines: [
                NativeDiffLine(id: 0, kind: " ", text: "        result.addAttribute(.font, value: font, range: nsRange)"),
                NativeDiffLine(id: 1, kind: "-", text: "        if let link = run.link {"),
                NativeDiffLine(id: 2, kind: "-", text: "            result.addAttribute(.link, value: link, range: nsRange)"),
                NativeDiffLine(id: 3, kind: "-", text: "        }"),
                NativeDiffLine(id: 4, kind: "+", text: "        if let link = run.link {"),
                NativeDiffLine(id: 5, kind: "+", text: "            applyLinkAttributes(url: link, range: nsRange, into: result)"),
                NativeDiffLine(id: 6, kind: "+", text: "        }"),
                NativeDiffLine(id: 7, kind: " ", text: "    }"),
                NativeDiffLine(id: 8, kind: "+", text: "    // Resilient fallback binding for [label](URL) and bare links"),
                NativeDiffLine(id: 9, kind: "+", text: "    bindFallbackMarkdownLinks(in: result)"),
                NativeDiffLine(id: 10, kind: "+", text: "    bindBareWebURLs(in: result)"),
                NativeDiffLine(id: 11, kind: "+", text: "    return result"),
                NativeDiffLine(id: 12, kind: " ", text: "}")
            ]
        )
    }

    static func sampleDownloadedURL() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AGYSnapshotPreview", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("AGY-iOS26-Design-Report.md")
        let body = """
        # AGY for iPhone · iOS 26 升级报告

        ## 视觉与交互升级

        - **原生 Liquid Glass 体系**：导航栏、悬浮输入舱、互动控制胶囊与滚动自动收起底部 TabBar 全面原生化。
        - **Markdown 超链接绑定修复**：完整支持 `[文字](URL)`、带空格/括号/中文路径及裸链接识别，参考 [GitHub 仓库](https://github.com/ddyec/Agy-iPhone)。
        - **即时文本预览**：Markdown、代码与日志支持深色模式自适应原生选择预览，PDF/Office 保留系统 Quick Look。

        > 全部 15 类界面均已在真实 iOS 26 模拟器下完成浅色与深色双模式验证。
        """
        try? body.data(using: .utf8)?.write(to: file)
        return file
    }

    private static func makeSampleDownloads() -> [URL] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AGYSnapshotDownloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let samples: [(String, String)] = [
            ("AGY-iOS26-Release-Notes.md", "# AGY 2.0.0\nLiquid Glass iOS 26 Release Notes"),
            ("Architecture-Diagram.svg", "<svg viewBox=\"0 0 100 100\"><circle cx=\"50\" cy=\"50\" r=\"40\"/></svg>"),
            ("AGY-iPhone-2.0.0.ipa", String(repeating: "IPA", count: 1800)),
            ("Gateway-Metrics.json", "{\"p95_ms\": 182, \"fps\": 120}")
        ]
        return samples.compactMap { name, content in
            let url = dir.appendingPathComponent(name)
            try? content.data(using: .utf8)?.write(to: url)
            return url
        }
    }

    static func samplePreviewImage() -> UIImage {
        let size = CGSize(width: 900, height: 1200)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            let cg = ctx.cgContext
            let colors = [
                UIColor(red: 0.05, green: 0.14, blue: 0.34, alpha: 1).cgColor,
                UIColor(red: 0.17, green: 0.10, blue: 0.36, alpha: 1).cgColor,
                UIColor(red: 0.04, green: 0.24, blue: 0.36, alpha: 1).cgColor
            ] as CFArray
            let space = CGColorSpaceCreateDeviceRGB()
            if let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 0.55, 1]) {
                cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            }
            cg.setFillColor(UIColor(white: 1, alpha: 0.14).cgColor)
            let cardRect = CGRect(x: 90, y: 340, width: 720, height: 480)
            let path = UIBezierPath(roundedRect: cardRect, cornerRadius: 48)
            path.fill()

            let title = "Antigravity · iOS 26" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 56, weight: .bold),
                .foregroundColor: UIColor.white
            ]
            let tSize = title.size(withAttributes: attrs)
            title.draw(at: CGPoint(x: (size.width - tSize.width) / 2, y: 500), withAttributes: attrs)

            let sub = "Liquid Glass Visual Preview" as NSString
            let subAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 30, weight: .medium),
                .foregroundColor: UIColor(white: 1, alpha: 0.8)
            ]
            let sSize = sub.size(withAttributes: subAttrs)
            sub.draw(at: CGPoint(x: (size.width - sSize.width) / 2, y: 590), withAttributes: subAttrs)
        }
    }
}
#endif
