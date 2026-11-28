import SwiftUI
import AppKit
import FoundationModels

// MARK: - AI 어시스턴트 (Apple Intelligence 온디바이스 모델)
//
// 온디바이스 모델은 작아서 도구 호출(tool calling) 루프에 맡기면 인사말에도 파일을 옮기거나,
// 실제로는 아무것도 안 하고 "완료했습니다" 라고 답하는 일이 잦았다.
// 그래서 모델에게는 요청을 "명령 하나"(FileCommand)로 바꾸는 일만 시키고,
// 경로 해석·실행·결과 메시지는 모두 코드가 맡는다.
//   - 모델에게 파일 이름·폴더 경로 같은 상황 정보를 주지 않는다 (요청과 무관하게 끌어다 씀).
//     선택 항목은 "SELECTED" 자리표시자로 받고 코드가 실제 선택으로 바꾼다.
//   - 복사/이동처럼 헷갈리면 위험한 구분은 요청 문장의 키워드로 한 번 더 확인한다.
//   - 파일을 바꾸거나 실행하는 작업은 모두 사용자 확인을 거친다.
// 로컬 파일시스템 전용 (SFTP 탭에서는 동작하지 않음).

struct AIMessage: Identifiable {
    enum Role { case user, assistant, action, error }
    let id = UUID()
    let role: Role
    let text: String
}

/// 실행 전 사용자에게 받는 확인 요청
struct AIConfirmRequest: Identifiable {
    let id = UUID()
    let title: String
    let detail: String
    let destructive: Bool
    fileprivate let cont: CheckedContinuation<Bool, Never>
}

// MARK: - 모델 출력 형식

@available(macOS 26.0, *)
@Generable
enum AIFileAction {
    case chat, list, goToFolder, createFolder, rename, copy, move, delete, open, compress, shell
}

@available(macOS 26.0, *)
@Generable
struct AIFileCommand {
    @Guide(description: """
        What to do. chat: greeting, thanks, small talk or a question (no file operation). \
        list: show/count/find files. goToFolder: navigate to a folder. createFolder: make a new folder. \
        rename: change one item's name. copy: duplicate items (복사). move: relocate items (이동, 옮겨). \
        delete: remove items (삭제, 지워). open: open or run a file (열어, 실행). \
        compress: make a zip archive (압축). \
        shell: anything else that needs a terminal command (검색, 변환 등).
        """)
    var action: AIFileAction

    @Guide(description: """
        Target file or folder names exactly as written in the request. \
        Use glob patterns for kinds of files, e.g. *.png for png 파일. \
        Use ["SELECTED"] when the user means the selected item (선택한, 이거, 이 파일, 이 폴더). \
        Empty if the request names no files.
        """)
    var names: [String]

    @Guide(description: """
        Only for copy, move and goToFolder; otherwise empty. The folder the user named in the request: \
        "other pane" for 반대 패널/반대편/옆 패널, ~ for 홈, Downloads for 다운로드, Desktop for 데스크탑/바탕화면, \
        Documents for 문서, Applications for 응용 프로그램, or the folder name/path the user typed.
        """)
    var destination: String

    @Guide(description: "rename: the new name. createFolder: the folder name. Empty otherwise.")
    var newName: String

    @Guide(description: "shell: the zsh command. Empty otherwise.")
    var command: String
}

// MARK: - AIAssistant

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

    private static let commandInstructions = """
        You convert a user's Korean request into one command for AxlFile, a macOS file manager.
        Pick exactly one action. Never invent file names.
        Greetings like 하이, 안녕, 고마워 are always chat.
        """

    private static let chatInstructions = """
        You are the friendly assistant in AxlFile, a macOS file manager. Answer briefly in Korean.
        You can list, open, create, rename, copy, move, delete and compress files, \
        go to folders and run shell commands.
        Never say you already did a file operation.
        """

    func reset() {
        stop()
        messages = []
        isBusy = false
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
        guard let tab = appState?.activePane.activeTab else { return }
        if tab.isSFTP {
            messages.append(AIMessage(role: .error, text: "AI 작업은 로컬 폴더에서만 사용할 수 있습니다."))
            return
        }

        messages.append(AIMessage(role: .user, text: prompt))
        isBusy = true

        task = Task { [weak self] in
            guard let self else { return }
            do {
                // 1) 요청 → 명령 하나 (greedy: 같은 요청엔 항상 같은 해석)
                let session = LanguageModelSession(instructions: Self.commandInstructions)
                var cmd = try await session.respond(to: prompt, generating: AIFileCommand.self,
                                                    options: GenerationOptions(samplingMode: .greedy)).content
                cmd.action = Self.checkedAction(cmd.action, for: prompt)
                try Task.checkCancellation()

                // 2) 코드가 실행
                if cmd.action == .chat {
                    let chat = LanguageModelSession(instructions: Self.chatInstructions)
                    let reply = try await chat.respond(to: prompt).content
                    self.messages.append(AIMessage(role: .assistant, text: reply))
                } else {
                    try await self.execute(cmd)
                }
            } catch is CancellationError {
                self.messages.append(AIMessage(role: .error, text: "중단했습니다."))
            } catch let e as AIError {
                self.messages.append(AIMessage(role: .error, text: e.message))
            } catch {
                self.messages.append(AIMessage(role: .error, text: error.localizedDescription))
            }
            self.isBusy = false
        }
    }

    /// 복사/이동·삭제 같은 위험한 구분은 모델 판단만 믿지 않고 요청 문장의 키워드로 확인한다.
    /// (예: "report.txt를 문서 폴더로 복사해줘" 를 모델이 항상 move 로 해석했다)
    private static func checkedAction(_ action: AIFileAction, for prompt: String) -> AIFileAction {
        let p = prompt.lowercased()
        let saysCopy = ["복사", "카피", "copy", "복제"].contains { p.contains($0) }
        let saysMove = ["이동", "옮겨", "옮기", "move"].contains { p.contains($0) }
        switch action {
        case .copy, .move:
            if saysCopy && !saysMove { return .copy }
            if saysMove && !saysCopy { return .move }
            return action
        case .goToFolder:
            // "a.png를 images 로 이동" 처럼 파일 이동을 폴더 이동으로 오해하는 경우는 그대로 둔다
            // (goToFolder 는 파일을 바꾸지 않으므로 안전)
            return action
        default:
            return action
        }
    }

    // MARK: 실행

    private struct AIError: Error { let message: String }

    private var tab: TabInfo {
        get throws {
            guard let tab = appState?.activePane.activeTab, !tab.isSFTP else {
                throw AIError(message: "AI 작업은 로컬 폴더에서만 사용할 수 있습니다.")
            }
            return tab
        }
    }

    private func execute(_ cmd: AIFileCommand) async throws {
        let tab = try self.tab
        let dir = tab.url
        let fm = FileManager.default

        switch cmd.action {
        case .chat:
            break

        case .list:
            var patterns = cmd.names.map(Self.cleanName).filter { !$0.isEmpty && $0 != "SELECTED" }
            // "txt 파일 찾아줘" → names=["txt"] 로 오는 경우 확장자로 취급
            patterns = patterns.map { p in
                (p.contains("*") || p.contains(".") || fm.fileExists(atPath: dir.appendingPathComponent(p).path))
                    ? p : "*.\(p)"
            }
            let all = Self.visibleItems(in: dir)
            let matched = patterns.isEmpty ? all : all.filter { name in patterns.contains { Self.glob($0, name) } }
            if matched.isEmpty {
                messages.append(AIMessage(role: .assistant, text: "해당하는 파일이 없습니다."))
                return
            }
            // 찾은 파일은 패널에서 선택해 보여준다
            if !patterns.isEmpty {
                let set = Set(matched)
                tab.selectedIDs = Set(tab.files.filter { set.contains($0.name) }.map { $0.id })
            }
            let shown = matched.prefix(30).joined(separator: "\n")
            let more = matched.count > 30 ? "\n… 외 \(matched.count - 30)개" : ""
            messages.append(AIMessage(role: .assistant,
                text: "\(matched.count)개 항목" + (patterns.isEmpty ? "" : " (패널에서 선택함)") + ":\n" + shown + more))

        case .goToFolder:
            let target = !cmd.destination.isEmpty ? cmd.destination : (cmd.names.first ?? "")
            let url = try folderURL(target)
            guard let appState else { return }
            appState.navigate(tab: tab, to: url)
            log("📂 \(Self.display(url)) 로 이동")

        case .createFolder:
            let name = Self.cleanName(!cmd.newName.isEmpty ? cmd.newName : (cmd.names.first ?? ""))
            guard !name.isEmpty, !name.contains("/") else { throw AIError(message: "만들 폴더 이름을 알려주세요.") }
            let url = dir.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path) { throw AIError(message: "'\(name)' 이(가) 이미 있습니다.") }
            guard await confirm(title: "새 폴더 만들기", detail: Self.display(url), destructive: false) else { return cancelled() }
            try fm.createDirectory(at: url, withIntermediateDirectories: false)
            log("📁 폴더 생성: \(name)")

        case .rename:
            let src = try sources(cmd.names, in: tab)
            guard src.count == 1 else { throw AIError(message: "이름을 바꿀 항목 하나를 지정해주세요.") }
            let newName = Self.cleanName(cmd.newName)
            guard !newName.isEmpty, !newName.contains("/") else { throw AIError(message: "새 이름을 알려주세요.") }
            let dst = src[0].deletingLastPathComponent().appendingPathComponent(newName)
            if fm.fileExists(atPath: dst.path) { throw AIError(message: "'\(newName)' 이(가) 이미 있습니다.") }
            guard await confirm(title: "이름 변경",
                                detail: "\(src[0].lastPathComponent)  →  \(newName)", destructive: false) else { return cancelled() }
            try fm.moveItem(at: src[0], to: dst)
            log("✏️ \(src[0].lastPathComponent) → \(newName)")

        case .copy, .move:
            let isMove = cmd.action == .move
            let verb = isMove ? "이동" : "복사"
            let src = try sources(cmd.names, in: tab)
            guard !cmd.destination.isEmpty else { throw AIError(message: "어디로 \(verb)할지 알려주세요.") }
            let dest = try folderURL(cmd.destination)
            guard await confirm(title: "\(src.count)개 항목 \(verb)",
                                detail: Self.listText(src) + "\n\n→ \(Self.display(dest))",
                                destructive: isMove) else { return cancelled() }
            var done = 0, skipped: [String] = []
            for s in src {
                let d = dest.appendingPathComponent(s.lastPathComponent)
                if fm.fileExists(atPath: d.path) { skipped.append(s.lastPathComponent); continue }
                do {
                    if isMove { try fm.moveItem(at: s, to: d) } else { try fm.copyItem(at: s, to: d) }
                    done += 1
                } catch { skipped.append(s.lastPathComponent) }
            }
            log("📦 \(done)개 \(verb) → \(Self.display(dest))")
            if !skipped.isEmpty {
                messages.append(AIMessage(role: .error,
                    text: "건너뜀 (이미 있거나 실패): " + skipped.prefix(10).joined(separator: ", ")))
            }

        case .delete:
            let src = try sources(cmd.names, in: tab)
            guard await confirm(title: "\(src.count)개 항목을 휴지통으로",
                                detail: Self.listText(src), destructive: true) else { return cancelled() }
            var done = 0
            for s in src { if (try? fm.trashItem(at: s, resultingItemURL: nil)) != nil { done += 1 } }
            log("🗑 \(done)개 휴지통으로 이동")

        case .open:
            let src = try sources(cmd.names, in: tab)
            guard await confirm(title: "열기 / 실행", detail: Self.listText(src), destructive: false) else { return cancelled() }
            for s in src { NSWorkspace.shared.open(s) }
            log("▶️ 열기: " + src.map { $0.lastPathComponent }.joined(separator: ", "))

        case .compress:
            let src = try sources(cmd.names, in: tab)
            let base = src.count == 1 ? src[0].deletingPathExtension().lastPathComponent : "압축"
            let zip = Self.uniqueURL(dir.appendingPathComponent(base + ".zip"))
            guard await confirm(title: "ZIP 압축",
                                detail: Self.listText(src) + "\n\n→ \(zip.lastPathComponent)", destructive: false) else { return cancelled() }
            try await createZip(from: src, to: zip)
            log("🗜 압축 완료: \(zip.lastPathComponent)")

        case .shell:
            let command = cmd.command.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !command.isEmpty else { throw AIError(message: "실행할 명령을 만들지 못했습니다. 더 구체적으로 말해주세요.") }
            guard await confirm(title: "셸 명령 실행",
                                detail: "$ \(command)\n\n위치: \(Self.display(dir))", destructive: true) else { return cancelled() }
            log("⌨️ $ \(command)")
            let out = await Self.runShell(command, in: dir)
            if !out.isEmpty { log(out) }
        }

        await reloadPanes()
    }

    private func cancelled() {
        messages.append(AIMessage(role: .error, text: "취소했습니다."))
    }

    private func reloadPanes() async {
        guard let appState else { return }
        await appState.reload(pane: appState.leftPane)
        await appState.reload(pane: appState.rightPane)
    }

    // MARK: 이름 · 경로 해석

    private static func cleanName(_ s: String) -> String {
        s.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\"'`[]"))
    }

    /// 모델이 준 이름들 → 현재 폴더의 실제 파일 URL. SELECTED 는 실제 선택(없으면 커서) 항목.
    private func sources(_ names: [String], in tab: TabInfo) throws -> [URL] {
        let dir = tab.url
        var result: [URL] = []
        let cleaned = names.map(Self.cleanName).filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { throw AIError(message: "어떤 파일인지 알려주세요.") }
        for n in cleaned {
            if n.uppercased() == "SELECTED" {
                let sel = tab.effectiveSelections.filter { !$0.isParentDir }.map { $0.url }
                guard !sel.isEmpty else { throw AIError(message: "선택된 파일이 없습니다.") }
                result += sel
            } else if n.contains("*") || n.contains("?") {
                let matched = Self.visibleItems(in: dir).filter { Self.glob(n, $0) }
                guard !matched.isEmpty else { throw AIError(message: "'\(n)' 에 해당하는 파일이 없습니다.") }
                result += matched.map { dir.appendingPathComponent($0) }
            } else {
                let url = n.hasPrefix("/") ? URL(fileURLWithPath: n)
                        : n.hasPrefix("~") ? URL(fileURLWithPath: (n as NSString).expandingTildeInPath)
                        : dir.appendingPathComponent(n)
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw AIError(message: "'\(n)' 을(를) 찾을 수 없습니다.")
                }
                result.append(url)
            }
        }
        // 중복 제거 (순서 유지)
        var seen = Set<String>()
        return result.filter { seen.insert($0.path).inserted }
    }

    /// 폴더 이름(한국어 별칭·"other pane" 포함) → 실제 폴더 URL
    private func folderURL(_ raw: String) throws -> URL {
        let s = Self.cleanName(raw)
        let key = s.lowercased()
        let home = FileManager.default.homeDirectoryForCurrentUser
        let fm = FileManager.default

        var url: URL?
        if ["반대", "other pane", "otherpane", "옆 패널", "옆패널", "다른 패널"].contains(where: { key.contains($0) }) {
            guard let appState else { throw AIError(message: "반대 패널을 찾을 수 없습니다.") }
            let other = appState.activePaneID == .left ? appState.rightPane : appState.leftPane
            guard let ot = other.activeTab, !ot.isSFTP else { throw AIError(message: "반대 패널이 로컬 폴더가 아닙니다.") }
            url = ot.url
        } else {
            let aliases: [String: URL] = [
                "~": home, "홈": home, "home": home, "홈 폴더": home,
                "다운로드": home.appendingPathComponent("Downloads"), "downloads": home.appendingPathComponent("Downloads"),
                "데스크탑": home.appendingPathComponent("Desktop"), "바탕화면": home.appendingPathComponent("Desktop"),
                "desktop": home.appendingPathComponent("Desktop"),
                "문서": home.appendingPathComponent("Documents"), "documents": home.appendingPathComponent("Documents"),
                "응용 프로그램": URL(fileURLWithPath: "/Applications"), "applications": URL(fileURLWithPath: "/Applications"),
            ]
            let stripped = key.replacingOccurrences(of: " 폴더", with: "")
            if let a = aliases[key] ?? aliases[stripped] {
                url = a
            } else if s.hasPrefix("/") {
                url = URL(fileURLWithPath: s)
            } else if s.hasPrefix("~") {
                url = URL(fileURLWithPath: (s as NSString).expandingTildeInPath)
            } else if let dir = try? self.tab.url {
                // 현재 폴더 → 홈 순서로 찾는다
                let local = dir.appendingPathComponent(s)
                url = fm.fileExists(atPath: local.path) ? local : home.appendingPathComponent(s)
            }
        }
        var isDir: ObjCBool = false
        guard let url, fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            throw AIError(message: "'\(s)' 폴더를 찾을 수 없습니다.")
        }
        return url.standardizedFileURL
    }

    private static func visibleItems(in dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { !$0.hasPrefix(".") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// 대소문자 무시 glob 매칭 (*.PNG 도 *.png 로)
    private static func glob(_ pattern: String, _ name: String) -> Bool {
        fnmatch(pattern.lowercased(), name.lowercased(), 0) == 0
    }

    private static func uniqueURL(_ url: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        for i in 2...999 {
            let u = url.deletingLastPathComponent().appendingPathComponent("\(base) \(i).\(ext)")
            if !fm.fileExists(atPath: u.path) { return u }
        }
        return url
    }

    private static func display(_ url: URL) -> String {
        (url.path as NSString).abbreviatingWithTildeInPath
    }

    private static func listText(_ urls: [URL]) -> String {
        urls.prefix(10).map { $0.lastPathComponent }.joined(separator: "\n")
            + (urls.count > 10 ? "\n… 외 \(urls.count - 10)개" : "")
    }

    private static func runShell(_ command: String, in dir: URL) async -> String {
        await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-lc", command]
            p.currentDirectoryURL = dir
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            do { try p.run() } catch { return error.localizedDescription }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            var out = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if out.count > 1500 { out = String(out.prefix(1500)) + "\n…(생략)" }
            if p.terminationStatus != 0 { out += "\n(종료 코드 \(p.terminationStatus))" }
            return out
        }.value
    }

    // MARK: 확인 · 로그

    private func log(_ text: String) {
        messages.append(AIMessage(role: .action, text: text))
    }

    private func confirm(title: String, detail: String, destructive: Bool) async -> Bool {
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
                // LazyVStack 은 아직 그려지지 않은 행으로 scrollTo 가 빗나가므로 VStack 사용 (메시지 수가 적음)
                VStack(alignment: .leading, spacing: 6) {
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
                    // 맨 아래 기준점
                    Color.clear.frame(height: 1).id(Self.bottomID)
                }
                .padding(8)
            }
            // 내용이 늘거나 창 크기가 바뀌어도(확인 카드가 나타나 목록이 줄어들 때 포함) 맨 아래를 유지
            .defaultScrollAnchor(.bottom)
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .background(NX.listBg)
            .overlay { Rectangle().strokeBorder(NX.separator, lineWidth: 1) }
            .onChange(of: ai.messages.count) { _, _ in scrollToBottom(proxy) }
            .onChange(of: ai.isBusy) { _, _ in scrollToBottom(proxy) }
            .onChange(of: ai.pendingConfirm?.id) { _, _ in scrollToBottom(proxy) }
            .onAppear { scrollToBottom(proxy, animated: false) }
        }
    }

    private static let bottomID = "ai-bottom"

    /// 레이아웃이 끝난 뒤 맨 아래로 스크롤 (바로 호출하면 새 행 높이가 반영되기 전이라 덜 내려감)
    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool = true) {
        DispatchQueue.main.async {
            if animated {
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
            } else {
                proxy.scrollTo(Self.bottomID, anchor: .bottom)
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
