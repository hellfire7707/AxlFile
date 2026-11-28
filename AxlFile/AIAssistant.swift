import SwiftUI
import AppKit
import FoundationModels

// MARK: - AI 어시스턴트 (Apple Intelligence 온디바이스 모델)
//
// 자연어 요청을 받아 LLM 이 도구(tool)를 호출해 파일 작업을 수행한다.
// 파일을 바꾸거나 무언가를 실행하는 도구는 반드시 사용자 확인을 거친다.
// 로컬 파일시스템 전용 (SFTP 탭에서는 동작하지 않음).

struct AIMessage: Identifiable {
    enum Role { case user, assistant, action, error }
    let id = UUID()
    let role: Role
    let text: String
}

/// 도구가 실행 전 사용자에게 받는 확인 요청
struct AIConfirmRequest: Identifiable {
    let id = UUID()
    let title: String
    let detail: String
    let destructive: Bool
    fileprivate let cont: CheckedContinuation<Bool, Never>
}

@available(macOS 26.0, *)
@MainActor
@Observable
final class AIAssistant {
    var messages: [AIMessage] = []
    var isBusy = false
    var pendingConfirm: AIConfirmRequest?
    /// 접기 — 헤더만 남긴다 (패널을 옮겨 다녀도 유지)
    var isCollapsed = false
    /// 사용자가 옮기거나 크기를 바꾼 창 위치·크기 (nil = 기본: 활성 패널 아래쪽 가운데, 높이 1/3).
    /// 한 번 옮기면 활성 패널이 바뀌어도 그 자리에 머문다.
    var panelRect: CGRect?

    @ObservationIgnored private weak var appState: AppState?
    @ObservationIgnored private var session: LanguageModelSession?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(appState: AppState) {
        self.appState = appState
    }

    /// 모델 사용 가능 여부 — nil 이면 사용 가능, 아니면 안내 문구
    var unavailableReason: String? {
        switch SystemLanguageModel.default.availability {
        case .available:
            return nil
        case .unavailable(.deviceNotEligible):
            return "이 Mac 은 Apple Intelligence 를 지원하지 않습니다."
        case .unavailable(.appleIntelligenceNotEnabled):
            return "시스템 설정 > Apple Intelligence 및 Siri 에서 Apple Intelligence 를 켜주세요."
        case .unavailable(.modelNotReady):
            return "모델을 준비(다운로드) 중입니다. 잠시 후 다시 시도해주세요."
        case .unavailable:
            return "Apple Intelligence 를 사용할 수 없습니다."
        }
    }

    // MARK: 세션

    private func makeSession() -> LanguageModelSession {
        let ctx = AIToolContext(appState: appState, assistant: self)
        let tools: [any Tool] = [
            ListFilesTool(ctx: ctx),
            NavigateTool(ctx: ctx),
            CreateFolderTool(ctx: ctx),
            RenameTool(ctx: ctx),
            CopyMoveTool(ctx: ctx),
            TrashTool(ctx: ctx),
            OpenFileTool(ctx: ctx),
            ShellTool(ctx: ctx),
        ]
        return LanguageModelSession(tools: tools, instructions: """
            You are the assistant built into AxlFile, a dual-pane macOS file manager.
            The user asks you, usually in Korean, to work with files.
            Always perform the request by calling the tools; never just describe what to do.
            Relative paths are resolved against the current folder of the active pane.
            If you don't know exact file names, call listFiles first.
            When the user says "selected files" or "이 파일", use the selected files given in the context.
            After the tools finish, reply briefly in Korean saying what was done.
            If a tool reports that the user cancelled, stop and say it was cancelled.
            """)
    }

    func reset() {
        task?.cancel()
        session = nil
        messages = []
        isBusy = false
        cancelPendingConfirm()
    }

    func stop() {
        task?.cancel()
        cancelPendingConfirm()
    }

    // MARK: 요청 처리

    func send(_ text: String) {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isBusy else { return }
        if let reason = unavailableReason {
            messages.append(AIMessage(role: .error, text: reason))
            return
        }
        guard let appState, let tab = appState.activePane.activeTab else { return }
        if tab.isSFTP {
            messages.append(AIMessage(role: .error, text: "AI 작업은 로컬 폴더에서만 사용할 수 있습니다."))
            return
        }

        messages.append(AIMessage(role: .user, text: prompt))
        isBusy = true

        let full = contextText(appState: appState, tab: tab) + "\n\n요청: " + prompt
        if session == nil { session = makeSession() }
        let session = self.session!

        task = Task { [weak self] in
            do {
                let response = try await session.respond(to: full)
                self?.messages.append(AIMessage(role: .assistant, text: response.content))
            } catch is CancellationError {
                self?.messages.append(AIMessage(role: .error, text: "중단했습니다."))
            } catch let error as LanguageModelSession.GenerationError {
                if case .exceededContextWindowSize = error {
                    // 대화가 길어지면 새 세션으로 시작
                    self?.session = nil
                    self?.messages.append(AIMessage(role: .error,
                        text: "대화가 너무 길어져 새 대화로 시작합니다. 다시 요청해주세요."))
                } else {
                    self?.messages.append(AIMessage(role: .error, text: error.localizedDescription))
                }
            } catch {
                self?.messages.append(AIMessage(role: .error, text: error.localizedDescription))
            }
            self?.isBusy = false
            if let appState = self?.appState {
                await appState.reload(pane: appState.leftPane)
                await appState.reload(pane: appState.rightPane)
            }
        }
    }

    private func contextText(appState: AppState, tab: TabInfo) -> String {
        let other = appState.activePaneID == .left ? appState.rightPane : appState.leftPane
        let selected = tab.effectiveSelections.filter { !$0.isParentDir }.map { $0.name }
        var s = "현재 폴더: \(tab.url.path)"
        if !selected.isEmpty {
            s += "\n선택된 파일: " + selected.prefix(30).joined(separator: ", ")
        }
        if let ot = other.activeTab, !ot.isSFTP {
            s += "\n반대 패널 폴더: \(ot.url.path)"
        }
        return s
    }

    // MARK: 도구 → UI 연결

    fileprivate func log(_ text: String) {
        messages.append(AIMessage(role: .action, text: text))
    }

    fileprivate func confirm(title: String, detail: String, destructive: Bool) async -> Bool {
        isCollapsed = false     // 확인이 필요하면 접혀 있어도 펼친다
        return await withCheckedContinuation { cont in
            pendingConfirm = AIConfirmRequest(title: title, detail: detail,
                                              destructive: destructive, cont: cont)
        }
    }

    func answerConfirm(_ ok: Bool) {
        guard let req = pendingConfirm else { return }
        pendingConfirm = nil
        req.cont.resume(returning: ok)
    }

    private func cancelPendingConfirm() {
        if pendingConfirm != nil { answerConfirm(false) }
    }
}

// MARK: - 도구 공용 컨텍스트

@available(macOS 26.0, *)
final class AIToolContext: @unchecked Sendable {
    weak var appState: AppState?
    weak var assistant: AIAssistant?

    init(appState: AppState?, assistant: AIAssistant) {
        self.appState = appState
        self.assistant = assistant
    }

    @MainActor var currentDir: URL? {
        guard let tab = appState?.activePane.activeTab, !tab.isSFTP else { return nil }
        return tab.url
    }

    /// 상대 경로는 활성 패널 현재 폴더 기준, ~ 는 홈으로 해석
    @MainActor func resolve(_ path: String) -> URL? {
        let p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else { return currentDir }
        if p.hasPrefix("/") { return URL(fileURLWithPath: p).standardizedFileURL }
        if p == "~" || p.hasPrefix("~/") {
            return URL(fileURLWithPath: (p as NSString).expandingTildeInPath).standardizedFileURL
        }
        return currentDir?.appendingPathComponent(p).standardizedFileURL
    }

    @MainActor func log(_ text: String) { assistant?.log(text) }

    @MainActor func confirm(_ title: String, _ detail: String, destructive: Bool = false) async -> Bool {
        guard let assistant else { return false }
        return await assistant.confirm(title: title, detail: detail, destructive: destructive)
    }

    @MainActor func reloadPanes() async {
        guard let appState else { return }
        await appState.reload(pane: appState.leftPane)
        await appState.reload(pane: appState.rightPane)
    }
}

nonisolated private let cancelledMessage = "The user cancelled this action. Do not retry."

nonisolated private func displayPath(_ url: URL) -> String {
    (url.path as NSString).abbreviatingWithTildeInPath
}

// MARK: - 도구: 파일 목록

@available(macOS 26.0, *)
struct ListFilesTool: Tool {
    let ctx: AIToolContext
    let name = "listFiles"
    let description = "List the files and folders in a folder. Use an empty path for the current folder."

    @Generable
    struct Arguments {
        @Guide(description: "Folder path, absolute or relative to the current folder. Empty for the current folder.")
        var path: String
    }

    func call(arguments: Arguments) async throws -> String {
        guard let dir = await ctx.resolve(arguments.path) else { return "No current folder." }
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else {
            return "Cannot read folder \(dir.path)."
        }
        let visible = names.filter { !$0.hasPrefix(".") }.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
        let limit = 80
        var lines: [String] = []
        for n in visible.prefix(limit) {
            var isDir: ObjCBool = false
            fm.fileExists(atPath: dir.appendingPathComponent(n).path, isDirectory: &isDir)
            lines.append(isDir.boolValue ? "[DIR] \(n)" : n)
        }
        if visible.count > limit { lines.append("... and \(visible.count - limit) more") }
        return "Folder \(dir.path) (\(visible.count) items):\n" + lines.joined(separator: "\n")
    }
}

// MARK: - 도구: 폴더 이동 (패널 탐색)

@available(macOS 26.0, *)
struct NavigateTool: Tool {
    let ctx: AIToolContext
    let name = "goToFolder"
    let description = "Show a folder in the active pane of the file manager."

    @Generable
    struct Arguments {
        @Guide(description: "Folder path, absolute or relative to the current folder.")
        var path: String
    }

    func call(arguments: Arguments) async throws -> String {
        guard let url = await ctx.resolve(arguments.path) else { return "Invalid path." }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return "Folder not found: \(url.path)"
        }
        await MainActor.run {
            guard let appState = ctx.appState, let tab = appState.activePane.activeTab else { return }
            appState.navigate(tab: tab, to: url)
            ctx.log("📂 \(displayPath(url)) 로 이동")
        }
        return "Now showing \(url.path)."
    }
}

// MARK: - 도구: 새 폴더

@available(macOS 26.0, *)
struct CreateFolderTool: Tool {
    let ctx: AIToolContext
    let name = "createFolder"
    let description = "Create a new folder."

    @Generable
    struct Arguments {
        @Guide(description: "Path of the folder to create, absolute or relative to the current folder.")
        var path: String
    }

    func call(arguments: Arguments) async throws -> String {
        guard let url = await ctx.resolve(arguments.path) else { return "Invalid path." }
        guard await ctx.confirm("새 폴더 만들기", displayPath(url)) else { return cancelledMessage }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            return "Failed: \(error.localizedDescription)"
        }
        await ctx.log("📁 폴더 생성: \(displayPath(url))")
        await ctx.reloadPanes()
        return "Created folder \(url.path)."
    }
}

// MARK: - 도구: 이름 변경

@available(macOS 26.0, *)
struct RenameTool: Tool {
    let ctx: AIToolContext
    let name = "renameFile"
    let description = "Rename a file or folder, keeping it in the same folder."

    @Generable
    struct Arguments {
        @Guide(description: "Path of the file or folder to rename.")
        var path: String
        @Guide(description: "New name only (not a path), including the extension.")
        var newName: String
    }

    func call(arguments: Arguments) async throws -> String {
        guard let src = await ctx.resolve(arguments.path) else { return "Invalid path." }
        let fm = FileManager.default
        guard fm.fileExists(atPath: src.path) else { return "Not found: \(src.path)" }
        let newName = (arguments.newName as NSString).lastPathComponent
        guard !newName.isEmpty else { return "New name is empty." }
        let dst = src.deletingLastPathComponent().appendingPathComponent(newName)
        if fm.fileExists(atPath: dst.path) { return "A file named \(newName) already exists." }

        guard await ctx.confirm("이름 변경", "\(src.lastPathComponent)  →  \(newName)") else {
            return cancelledMessage
        }
        do { try fm.moveItem(at: src, to: dst) } catch { return "Failed: \(error.localizedDescription)" }
        await ctx.log("✏️ \(src.lastPathComponent) → \(newName)")
        await ctx.reloadPanes()
        return "Renamed to \(newName)."
    }
}

// MARK: - 도구: 복사 / 이동

@available(macOS 26.0, *)
struct CopyMoveTool: Tool {
    let ctx: AIToolContext
    let name = "copyOrMoveFiles"
    let description = "Copy or move files and folders into a destination folder."

    @Generable
    struct Arguments {
        @Guide(description: "Paths of the files or folders to copy or move.")
        var paths: [String]
        @Guide(description: "Destination folder path.")
        var destination: String
        @Guide(description: "true to move, false to copy.")
        var move: Bool
    }

    func call(arguments: Arguments) async throws -> String {
        guard let dest = await ctx.resolve(arguments.destination) else { return "Invalid destination." }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dest.path, isDirectory: &isDir), isDir.boolValue else {
            return "Destination folder not found: \(dest.path)"
        }
        var sources: [URL] = []
        for p in arguments.paths {
            guard let u = await ctx.resolve(p), fm.fileExists(atPath: u.path) else {
                return "Not found: \(p)"
            }
            sources.append(u)
        }
        guard !sources.isEmpty else { return "No files given." }

        let verb = arguments.move ? "이동" : "복사"
        let list = sources.prefix(10).map { $0.lastPathComponent }.joined(separator: "\n")
            + (sources.count > 10 ? "\n… 외 \(sources.count - 10)개" : "")
        guard await ctx.confirm("\(sources.count)개 항목 \(verb)", "\(list)\n\n→ \(displayPath(dest))") else {
            return cancelledMessage
        }

        var done = 0, failed: [String] = []
        for src in sources {
            let dst = dest.appendingPathComponent(src.lastPathComponent)
            if fm.fileExists(atPath: dst.path) { failed.append("\(src.lastPathComponent) (already exists)"); continue }
            do {
                if arguments.move { try fm.moveItem(at: src, to: dst) } else { try fm.copyItem(at: src, to: dst) }
                done += 1
            } catch {
                failed.append("\(src.lastPathComponent) (\(error.localizedDescription))")
            }
        }
        await ctx.log("📦 \(done)개 \(verb) → \(displayPath(dest))" + (failed.isEmpty ? "" : " / 실패 \(failed.count)개"))
        await ctx.reloadPanes()
        return "\(arguments.move ? "Moved" : "Copied") \(done) item(s)."
            + (failed.isEmpty ? "" : " Failed: " + failed.joined(separator: ", "))
    }
}

// MARK: - 도구: 휴지통으로 이동 (삭제)

@available(macOS 26.0, *)
struct TrashTool: Tool {
    let ctx: AIToolContext
    let name = "moveToTrash"
    let description = "Delete files or folders by moving them to the Trash."

    @Generable
    struct Arguments {
        @Guide(description: "Paths of the files or folders to delete.")
        var paths: [String]
    }

    func call(arguments: Arguments) async throws -> String {
        let fm = FileManager.default
        var targets: [URL] = []
        for p in arguments.paths {
            guard let u = await ctx.resolve(p), fm.fileExists(atPath: u.path) else { return "Not found: \(p)" }
            targets.append(u)
        }
        guard !targets.isEmpty else { return "No files given." }

        let list = targets.prefix(10).map { $0.lastPathComponent }.joined(separator: "\n")
            + (targets.count > 10 ? "\n… 외 \(targets.count - 10)개" : "")
        guard await ctx.confirm("\(targets.count)개 항목을 휴지통으로", list, destructive: true) else {
            return cancelledMessage
        }

        var done = 0, failed: [String] = []
        for u in targets {
            do { try fm.trashItem(at: u, resultingItemURL: nil); done += 1 }
            catch { failed.append(u.lastPathComponent) }
        }
        await ctx.log("🗑 \(done)개 휴지통으로 이동" + (failed.isEmpty ? "" : " / 실패 \(failed.count)개"))
        await ctx.reloadPanes()
        return "Moved \(done) item(s) to the Trash." + (failed.isEmpty ? "" : " Failed: " + failed.joined(separator: ", "))
    }
}

// MARK: - 도구: 파일 열기 / 앱 실행

@available(macOS 26.0, *)
struct OpenFileTool: Tool {
    let ctx: AIToolContext
    let name = "openFile"
    let description = "Open a file with its default app, or launch an application (.app)."

    @Generable
    struct Arguments {
        @Guide(description: "Path of the file or application to open.")
        var path: String
    }

    func call(arguments: Arguments) async throws -> String {
        guard let url = await ctx.resolve(arguments.path),
              FileManager.default.fileExists(atPath: url.path) else {
            return "Not found: \(arguments.path)"
        }
        guard await ctx.confirm("열기 / 실행", displayPath(url)) else { return cancelledMessage }
        let ok = await MainActor.run { NSWorkspace.shared.open(url) }
        await ctx.log(ok ? "▶️ 열기: \(url.lastPathComponent)" : "⚠️ 열기 실패: \(url.lastPathComponent)")
        return ok ? "Opened \(url.lastPathComponent)." : "Failed to open \(url.lastPathComponent)."
    }
}

// MARK: - 도구: 셸 명령 실행

@available(macOS 26.0, *)
struct ShellTool: Tool {
    let ctx: AIToolContext
    let name = "runShellCommand"
    let description = """
        Run a zsh shell command in the current folder and return its output. \
        Use only when no other tool fits (for example compressing, searching or converting files).
        """

    @Generable
    struct Arguments {
        @Guide(description: "The zsh command to run.")
        var command: String
    }

    func call(arguments: Arguments) async throws -> String {
        guard let dir = await ctx.currentDir else { return "No current folder." }
        let cmd = arguments.command
        guard await ctx.confirm("셸 명령 실행", "$ \(cmd)\n\n위치: \(displayPath(dir))", destructive: true) else {
            return cancelledMessage
        }
        await ctx.log("⌨️ $ \(cmd)")

        let result: (status: Int32, output: String) = await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-lc", cmd]
            p.currentDirectoryURL = dir
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            do { try p.run() } catch { return (-1, error.localizedDescription) }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return (p.terminationStatus, String(decoding: data, as: UTF8.self))
        }.value

        await ctx.reloadPanes()
        var out = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if out.count > 1500 { out = String(out.prefix(1500)) + "\n…(truncated)" }
        if !out.isEmpty { await ctx.log(out) }
        return "Exit status \(result.status).\n\(out.isEmpty ? "(no output)" : out)"
    }
}

// MARK: - AI 어시스턴트 패널

@available(macOS 26.0, *)
struct AIAssistantView: View {
    @Environment(AppState.self) private var appState
    @State private var input = ""
    @FocusState private var inputFocused: Bool
    /// 이동 가능한 전체 영역 (양 패널 본문)
    let container: CGSize
    /// 활성 패널 영역 — 처음(또는 더블클릭으로 되돌렸을 때) 이 위에 띄운다
    let paneArea: CGRect

    // 드래그 중의 임시 이동량 / 크기 변경량
    @GestureState private var dragTranslation: CGSize = .zero
    @GestureState private var resizeTranslation: CGSize = .zero

    private static let minSize = CGSize(width: 280, height: 160)
    private static let margin: CGFloat = 16

    private var ai: AIAssistant { appState.aiAssistant }

    // 활성 패널의 파일 목록 위에 겹쳐서 표시한다 (창 가운데 팝업은 어느 패널 기준인지 헷갈림)
    var body: some View {
        VStack(spacing: 0) {
            header

            if !ai.isCollapsed {
            VStack(spacing: 8) {
                if let reason = ai.unavailableReason {
                    Text(reason)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                messageList
                    .frame(maxHeight: .infinity)

                if let req = ai.pendingConfirm {
                    confirmCard(req)
                }

                inputRow
            }
            .padding(8)
            }
        }
        // 그림자는 배경 사각형에만 — 내용 전체에 걸면 드래그 중 매 프레임 다시 계산돼 버벅인다
        .background(
            Rectangle()
                .fill(Color(hex: "#323232"))
                .shadow(color: .black.opacity(0.7), radius: 18, x: 0, y: 8)
        )
        .overlay { Rectangle().strokeBorder(Color.purple.opacity(0.6), lineWidth: 1) }
        // 오른쪽 아래 모서리 — 크기 조절 핸들
        .overlay(alignment: .bottomTrailing) {
            if !ai.isCollapsed { resizeHandle }
        }
        .contentShape(Rectangle())
        .frame(width: liveRect.width, height: ai.isCollapsed ? nil : liveRect.height)
        .offset(x: liveRect.minX, y: liveRect.minY)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { focusInput() }
        // 활성 패널이 바뀌면 패널을 옮겨 다시 그리므로 입력창 포커스도 다시 잡는다
        .onChange(of: appState.activePaneID) { _, _ in focusInput() }
    }

    // MARK: 위치 · 크기

    /// 기본 위치: 활성 패널 아래쪽 가운데, 높이 1/3
    private var defaultRect: CGRect {
        let w = max(Self.minSize.width, paneArea.width - Self.margin * 2)
        let h = max(Self.minSize.height, paneArea.height / 3)
        return CGRect(x: paneArea.minX + (paneArea.width - w) / 2,
                      y: paneArea.maxY - h - Self.margin,
                      width: w, height: h)
    }

    /// 표시 영역(양 패널) 안으로 위치·크기를 맞춘다 (창 크기가 바뀔 때)
    private func clamped(_ r: CGRect) -> CGRect {
        let w = min(max(Self.minSize.width, r.width), max(Self.minSize.width, container.width))
        let h = min(max(Self.minSize.height, r.height), max(Self.minSize.height, container.height))
        let x = min(max(0, r.minX), max(0, container.width - w))
        let y = min(max(0, r.minY), max(0, container.height - 32))   // 헤더는 항상 보이게
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// 확정된 위치·크기
    private var baseRect: CGRect { clamped(ai.panelRect ?? defaultRect) }

    /// 드래그·크기 조절 중인 값까지 반영한 현재 위치·크기
    private var liveRect: CGRect {
        var r = baseRect
        r.origin.x += dragTranslation.width
        r.origin.y += dragTranslation.height
        r.size.width  = max(Self.minSize.width,  r.width  + resizeTranslation.width)
        r.size.height = max(Self.minSize.height, r.height + resizeTranslation.height)
        return r
    }

    private var resizeHandle: some View {
        Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(NX.infoText)
            .frame(width: 16, height: 16)
            .background(Color(hex: "#404040"))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .updating($resizeTranslation) { v, state, transaction in
                        state = v.translation
                        transaction.animation = nil
                    }
                    .onEnded { v in
                        var r = baseRect
                        r.size.width  += v.translation.width
                        r.size.height += v.translation.height
                        ai.panelRect = clamped(r)
                    }
            )
            .onHover { h in if h { NSCursor.frameResize(position: .bottomRight, directions: .all).push() } else { NSCursor.pop() } }
            .help("크기 조절")
    }

    private func focusInput() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { inputFocused = true }
    }

    private var header: some View {
        HStack(spacing: 7) {
            Image(systemName: "sparkles")
                .font(.system(size: 12))
                .foregroundStyle(.purple)
            Text("AI 어시스턴트")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(NX.fileText)
            Text(appState.activePane.activeTab?.url.lastPathComponent ?? "")
                .font(.system(size: 11))
                .foregroundStyle(NX.infoText)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if ai.isCollapsed && ai.isBusy {
                ProgressView().controlSize(.mini)
            }
            headerBtn(ai.isCollapsed ? "chevron.up" : "chevron.down",
                      ai.isCollapsed ? "펼치기" : "접기") {
                ai.isCollapsed.toggle()
                if !ai.isCollapsed { focusInput() }
            }
            headerBtn("plus.bubble", "새 대화") { ai.reset() }
            headerBtn("xmark", "닫기 (Esc)") { close() }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(hex: "#404040"))
        .overlay(alignment: .bottom) {
            Rectangle().frame(height: 1).foregroundStyle(Color(hex: "#555555"))
        }
        // 헤더를 드래그해 창을 옮긴다 (더블클릭하면 원위치)
        .contentShape(Rectangle())
        .gesture(
            // 전역 좌표 기준 — 로컬 좌표면 헤더가 움직이는 만큼 이동량이 다시 바뀌어
            // 창이 떨리면서 늦게 따라온다
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($dragTranslation) { v, state, transaction in
                    state = v.translation
                    transaction.animation = nil
                }
                .onEnded { v in
                    var r = baseRect
                    r.origin.x += v.translation.width
                    r.origin.y += v.translation.height
                    ai.panelRect = clamped(r)
                }
        )
        .onTapGesture(count: 2) { ai.panelRect = nil }   // 원래 위치·크기로
        .onHover { h in if h { NSCursor.openHand.push() } else { NSCursor.pop() } }
    }

    private func headerBtn(_ icon: String, _ tip: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11))
                .foregroundStyle(NX.infoText)
                .frame(width: 22, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(tip)
    }

    // MARK: 대화 목록

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if ai.messages.isEmpty {
                        Text("""
                            파일 작업을 말로 요청하세요. 예)
                            • 선택한 파일을 반대 패널로 복사해줘
                            • 이 폴더의 png 파일을 images 폴더로 옮겨줘
                            • report.txt 이름을 report_final.txt 로 바꿔줘
                            • 다운로드 폴더로 가줘
                            파일을 바꾸거나 실행하기 전에는 항상 확인을 받습니다.
                            """)
                            .font(.system(size: 11))
                            .foregroundStyle(NX.infoText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(ai.messages) { m in
                        messageRow(m).id(m.id)
                    }
                    if ai.isBusy && ai.pendingConfirm == nil {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("생각하는 중…").font(.system(size: 11)).foregroundStyle(NX.infoText)
                        }
                        .id("busy")
                    }
                }
                .padding(8)
            }
            .background(NX.listBg)
            .overlay { Rectangle().strokeBorder(NX.separator, lineWidth: 1) }
            .onChange(of: ai.messages.count) { _, _ in
                withAnimation { proxy.scrollTo(ai.messages.last?.id, anchor: .bottom) }
            }
        }
    }

    @ViewBuilder
    private func messageRow(_ m: AIMessage) -> some View {
        switch m.role {
        case .user:
            HStack {
                Spacer(minLength: 60)
                Text(m.text)
                    .font(.system(size: 12))
                    .foregroundStyle(.white)
                    .textSelection(.enabled)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(NX.cursor)
            }
        case .assistant:
            Text(m.text)
                .font(.system(size: 12))
                .foregroundStyle(NX.fileText)
                .textSelection(.enabled)
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(NX.headerBg)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .action:
            Text(m.text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(NX.infoText)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .error:
            Text(m.text)
                .font(.system(size: 11))
                .foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: 확인 카드

    private func confirmCard(_ req: AIConfirmRequest) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: req.destructive ? "exclamationmark.triangle.fill" : "questionmark.circle.fill")
                    .foregroundStyle(req.destructive ? .yellow : Color.accentColor)
                Text("AI 가 실행하려고 합니다: \(req.title)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(NX.fileText)
            }
            ScrollView {
                Text(req.detail)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(NX.pathText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 60)
            HStack(spacing: 8) {
                Spacer()
                NXDialogButton("취소") { ai.answerConfirm(false) }
                    .keyboardShortcut(.cancelAction)
                NXDialogButton("실행", prominent: !req.destructive, destructive: req.destructive) {
                    ai.answerConfirm(true)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(8)
        .background(Color(hex: "#2A2A2A"))
        .overlay { Rectangle().strokeBorder(req.destructive ? Color.red.opacity(0.6) : NX.separator, lineWidth: 1) }
    }

    // MARK: 입력 행

    private var inputRow: some View {
        HStack(spacing: 6) {
            TextField("무엇을 할까요?", text: $input)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(NX.listBg)
                .overlay { Rectangle().strokeBorder(NX.separator, lineWidth: 1) }
                .focused($inputFocused)
                .disabled(ai.isBusy)
                .onSubmit { submit() }
                .onKeyPress(.escape) { close(); return .handled }

            if ai.isBusy {
                NXDialogButton("중단") { ai.stop() }
            } else {
                NXDialogButton("보내기", prominent: true,
                               disabled: input.trimmingCharacters(in: .whitespaces).isEmpty) { submit() }
            }
        }
    }

    private func submit() {
        let text = input
        input = ""
        ai.send(text)
    }

    private func close() {
        ai.stop()
        appState.showAI = false
    }
}
