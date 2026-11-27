import SwiftUI
import AppKit

// MARK: - Settings Window Controller

@MainActor
private final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()
    private var window: NSWindow?

    func open(appState: AppState) {
        if let w = window, w.isVisible { w.makeKeyAndOrderFront(nil); return }
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 450),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        w.title = "환경설정"
        w.contentView = NSHostingView(rootView: SettingsView().environment(appState))
        w.delegate = self
        w.center()
        w.makeKeyAndOrderFront(nil)
        window = w
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        Task { @MainActor in self.window = nil }
    }
}

// MARK: - App

@main
struct AxlFileApp: App {
    @State private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(appState)
        }
        .defaultSize(width: 1100, height: 660)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("환경설정...") { SettingsWindowController.shared.open(appState: appState) }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(replacing: .appInfo) {
                Button("AxlFile 정보...") {
                    let credits = NSMutableAttributedString(
                        string: "axlrator.co.kr",
                        attributes: [
                            .link: URL(string: "https://axlrator.co.kr")!,
                            .font: NSFont.systemFont(ofSize: 13)
                        ]
                    )
                    NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
                }
            }
            CommandGroup(replacing: .newItem) {}
            // 편집 메뉴의 기본 잘라내기/복사/붙여넣기 항목이 ⌘X/C/V 를 먼저 가로채고,
            // 파일 목록에는 처리할 responder 가 없어 비활성 상태로 "띡" 소리만 났다.
            // 텍스트 입력 중이면 기존 동작으로 넘기고, 그 외엔 파일 클립보드 작업을 한다.
            CommandGroup(replacing: .pasteboard) {
                Button("잘라내기") {
                    editAction(#selector(NSText.cut(_:))) { appState.copySelectionToClipboard(op: .move) }
                }
                .keyboardShortcut("x", modifiers: .command)
                Button("복사하기") {
                    editAction(#selector(NSText.copy(_:))) { appState.copySelectionToClipboard(op: .copy) }
                }
                .keyboardShortcut("c", modifiers: .command)
                Button("붙여넣기") {
                    editAction(#selector(NSText.paste(_:))) {
                        if appState.activePane.activeTab?.isSFTP == false {
                            Task { await appState.pasteFromClipboard() }
                        }
                    }
                }
                .keyboardShortcut("v", modifiers: .command)
                Divider()
                Button("모두 선택") {
                    editAction(#selector(NSText.selectAll(_:))) { appState.selectAllInActiveTab() }
                }
                .keyboardShortcut("a", modifiers: .command)
            }
            CommandMenu("파일") {
                Button("새 파일") { appState.newFileName = ""; appState.showNewFile = true }
                    .keyboardShortcut("n", modifiers: .command)
                Button("새 폴더") { appState.showNewFolder = true }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                Divider()
                Button("파일 복사 (반대 패널)") { appState.copySelectionToOpposite() }
                Button("파일 이동 (반대 패널)") { appState.moveSelectionToOpposite() }
                Button("삭제") { appState.deleteSelection() }
                Divider()
                Button("SFTP 연결...") { appState.showFTP = true }
            }
            CommandMenu("보기") {
                Button("숨김 파일 표시/숨기기") {
                    appState.activePane.showHidden.toggle()
                    Task { await appState.reload(pane: appState.activePane) }
                }
                .keyboardShortcut(".", modifiers: .command)
                Button("새로고침") {
                    Task {
                        await appState.reload(pane: appState.leftPane)
                        await appState.reload(pane: appState.rightPane)
                    }
                }
                .keyboardShortcut("r", modifiers: .command)
            }
        }

    }

    /// 키 윈도우에서 텍스트 편집 중(필드 에디터가 first responder)이면 표준 편집 액션을 보내고,
    /// 아니면 파일 작업을 수행한다.
    @MainActor
    private func editAction(_ selector: Selector, fileAction: () -> Void) {
        if NSApp.keyWindow?.firstResponder is NSText {
            NSApp.sendAction(selector, to: nil, from: nil)
        } else if !appState.isDialogOpen {
            fileAction()
        }
    }
}
