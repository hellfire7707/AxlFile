import SwiftUI
import Combine
import AppKit

// MARK: - PaneView
//
// 패널을 위/아래 두 부분으로 나눈다. DualPaneView 가 두 패널의 탭바(위) 사이에
// 공용 툴바(MainToolbar)를 끼워 넣기 위함이다.

/// 패널 상단 — 활성 표시선 + 탭바
struct PaneHeaderView: View {
    @Environment(AppState.self) private var appState
    var pane: PaneState
    var paneID: PaneID

    private var isActive: Bool { appState.activePaneID == paneID }

    var body: some View {
        VStack(spacing: 0) {
            // 활성 패널 표시선
            Rectangle()
                .frame(height: 2)
                .foregroundStyle(isActive ? Color.accentColor : Color.clear)

            TabBarView(pane: pane, paneID: paneID)
                .environment(appState)
        }
        .background(NX.bg)
    }
}

/// 패널 본문 — 경로바 / 폴더정보바 / 파일목록 / 파일정보바
struct PaneView: View {
    @Environment(AppState.self) private var appState
    var pane: PaneState
    var paneID: PaneID
    var focusedPane: FocusState<PaneID?>.Binding

    private var isActive: Bool { appState.activePaneID == paneID }

    var body: some View {
        VStack(spacing: 0) {
            if let tab = pane.activeTab {
                PathBarView(tab: tab)
                    .environment(appState)

                FolderInfoBar(tab: tab, pane: pane, paneID: paneID)
                    .environment(appState)

                FileListView(
                    tab: tab,
                    paneID: paneID,
                    isActive: isActive,
                    focusedPane: focusedPane
                )
                .environment(appState)
                PaneFileInfoBar(tab: tab)
            } else {
                Spacer()
            }
        }
        .background(NX.bg)
    }
}

// MARK: - Main Toolbar  (양 패널 공용 — 활성 패널 기준으로 동작)

struct MainToolbar: View {
    @Environment(AppState.self) private var appState
    @State private var showFavorites = false

    private var systemFavorites: [(name: String, icon: String, url: URL)] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            ("응용 프로그램", "app.badge",            URL(fileURLWithPath: "/Applications")),
            ("데스크탑",     "menubar.dock.rectangle", home.appendingPathComponent("Desktop")),
            ("문서",        "doc.fill",               home.appendingPathComponent("Documents")),
            ("다운로드",     "arrow.down.circle.fill", home.appendingPathComponent("Downloads")),
            ("홈",          "house.fill",             home),
        ]
    }

    var body: some View {
        let pane = appState.activePane
        let tab = pane.activeTab
        HStack(spacing: 2) {
            // 뒤로/앞으로 (활성 패널의 현재 탭 기록)
            iBtn("chevron.left", "뒤로",
                 disabled: tab?.historyBack.isEmpty ?? true) {
                if let tab { appState.navigateBack(tab: tab) }
            }
            iBtn("chevron.right", "앞으로",
                 disabled: tab?.historyForward.isEmpty ?? true) {
                if let tab { appState.navigateForward(tab: tab) }
            }
            iBtn("arrow.clockwise", "새로고침 (F5)", disabled: tab == nil) {
                if let tab { Task { await appState.loadTab(tab) } }
            }

            sep

            // 파일 작업
            iBtn("doc.on.doc",                   "반대 패널로 복사 (F3)") { appState.copySelectionToOpposite() }
            iBtn("arrow.right.doc.on.clipboard", "반대 패널로 이동 (F4)") { appState.moveSelectionToOpposite() }
            iBtn("folder.badge.plus",            "새 폴더 (F7)") { appState.newFolderName = ""; appState.showNewFolder = true }
            iBtn("trash",                        "삭제 (F8)")    { appState.deleteSelection() }

            sep

            // 유틸리티
            iBtn("network",                "SFTP 연결 (F9)")  { appState.showFTP = true }
            iBtn("star", "즐겨찾기로 이동", highlighted: showFavorites, disabled: tab == nil) {
                showFavorites.toggle()
            }
            .popover(isPresented: $showFavorites, arrowEdge: .bottom) {
                if let tab {
                    FavoritesPopover(tab: tab, systemFavorites: systemFavorites) { url in
                        showFavorites = false
                        appState.navigate(tab: tab, to: url)
                    }
                    .environment(appState)
                }
            }
            iBtn("bookmark",               "즐겨찾기 관리 (⌘D)") { appState.showBookmarks = true }
            iBtn("arrow.left.arrow.right", "파일 비교 (F11)") { appState.openDiff() }
            iBtn("terminal",               "커맨드 바 (F12)") { appState.showCommandBar.toggle() }
            if #available(macOS 26.0, *) {
                iBtn("sparkles", "AI 어시스턴트 (Apple Intelligence)", highlighted: appState.showAI) {
                    appState.showAI = true
                }
            }

            sep

            // 숨김 파일 토글 (활성 패널)
            iBtn(pane.showHidden ? "eye" : "eye.slash",
                 pane.showHidden ? "숨김 파일 숨기기" : "숨김 파일 표시",
                 highlighted: pane.showHidden) {
                pane.showHidden.toggle()
                Task { await appState.reload(pane: pane) }
            }
            // 아이콘 뷰 토글
            // 아이콘 뷰 토글 (활성 패널의 현재 탭만)
            iBtn("square.grid.2x2", "아이콘 뷰 전환", highlighted: tab?.showIconView ?? false,
                 disabled: tab == nil) {
                tab?.showIconView.toggle()
            }

            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(NX.headerBg)
        .overlay(alignment: .bottom) {
            Rectangle().frame(height: 1).foregroundStyle(NX.separator)
        }
    }

    private var sep: some View {
        Divider().frame(height: 20).padding(.horizontal, 4)
    }

    private func iBtn(_ icon: String, _ tip: String, highlighted: Bool = false,
                      disabled: Bool = false,
                      action: @escaping () -> Void) -> some View {
        ToolbarIconButton(icon: icon, tip: tip, highlighted: highlighted,
                          disabled: disabled, action: action)
    }
}

/// 툴바 아이콘 버튼 + 마우스를 올리면 아래에 뜨는 풍선 도움말.
/// 시스템 .help() 는 1초 넘게 기다려야 하고 비활성 버튼에선 뜨지 않아 직접 그린다.
private struct ToolbarIconButton: View {
    let icon: String
    let tip: String
    var highlighted = false
    var disabled = false
    let action: () -> Void

    @State private var showTip = false
    @State private var hoverTask: Task<Void, Never>?

    var body: some View {
        Button(action: {
            hideTip()
            action()
        }) {
            Image(systemName: icon)
                .font(.system(size: 18))
                .foregroundStyle(highlighted ? Color.accentColor : NX.infoText)
                .opacity(disabled ? 0.3 : 1)
                .frame(width: 34, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(disabled)
        // 비활성 상태에서도 hover 를 받도록 .disabled 바깥에서 감지
        .onHover { inside in
            hoverTask?.cancel()
            if inside {
                hoverTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(400))
                    if !Task.isCancelled { showTip = true }
                }
            } else {
                showTip = false
            }
        }
        .overlay(alignment: .top) {
            if showTip {
                Text(tip)
                    .font(.system(size: 11))
                    .foregroundStyle(NX.fileText)
                    .fixedSize()
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(Color(hex: "#404040"))
                    .overlay { Rectangle().strokeBorder(Color(hex: "#5A5A5A"), lineWidth: 1) }
                    .shadow(color: .black.opacity(0.5), radius: 4, x: 0, y: 2)
                    .offset(y: 34)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .zIndex(showTip ? 1 : 0)
        .animation(.easeOut(duration: 0.12), value: showTip)
    }

    private func hideTip() {
        hoverTask?.cancel()
        showTip = false
    }
}

// MARK: - Tab Bar

struct TabBarView: View {
    @Environment(AppState.self) private var appState
    var pane: PaneState
    var paneID: PaneID
    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 1) {
                    ForEach(Array(pane.tabs.enumerated()), id: \.element.id) { idx, tab in
                        TabCell(
                            tab: tab,
                            isActive: pane.activeIndex == idx,
                            onSelect: {
                                pane.activeIndex = idx
                                appState.activePaneID = paneID
                                Task { await appState.loadTab(tab) }
                            },
                            onClose: { pane.closeTab(at: idx) }
                        )
                    }
                    Button {
                        appState.activePaneID = paneID
                        appState.addNewTab(in: pane)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 10))
                            .frame(width: 22, height: 24)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.horizontal, 4)
            }

        }
        .frame(height: 26)
        .background(NX.tabBarBg)
        .overlay(alignment: .bottom) {
            Rectangle().frame(height: 1).foregroundStyle(NX.separator)
        }
    }
}

struct TabCell: View {
    var tab: TabInfo
    var isActive: Bool
    var onSelect: () -> Void
    var onClose: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 4) {
            Text(tab.title)
                .font(.system(size: 11))
                .foregroundStyle(isActive ? Color.white : NX.tabText)
                .lineLimit(1)
                .frame(maxWidth: 120, alignment: .leading)
            Group {
                if hovered {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(NX.tabText)
                    }
                    .buttonStyle(.borderless)
                } else {
                    Spacer().frame(width: 12)
                }
            }
            .frame(width: 14)
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(isActive ? NX.tabActive : NX.tabInactive)
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .overlay {
            if isActive {
                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(NX.separator, lineWidth: 0.5)
            }
        }
        .onHover { hovered = $0 }
        .onTapGesture { onSelect() }
    }
}

// MARK: - Path Bar

struct PathBarView: View {
    @Environment(AppState.self) private var appState
    var tab: TabInfo
    @State private var isEditing = false
    @State private var editText  = ""
    @FocusState private var editFocused: Bool

    var body: some View {
        HStack(spacing: 4) {
            Button {
                let parent = tab.url.deletingLastPathComponent()
                if parent != tab.url {
                    let name = tab.url.lastPathComponent
                    appState.navigate(tab: tab, to: parent, selectingName: name)
                }
            } label: {
                Image(systemName: "chevron.left").font(.system(size: 10, weight: .medium))
            }
            .buttonStyle(.borderless)
            .disabled(tab.url.pathComponents.count <= 1)

            if isEditing {
                TextField("경로", text: $editText)
                    .font(.system(size: 11, design: .monospaced))
                    .textFieldStyle(.plain)
                    .focused($editFocused)
                    .onSubmit { commitEdit(); isEditing = false }
                    .onKeyPress(.escape) { isEditing = false; return .handled }
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 0) {
                            ForEach(Array(breadcrumbs.enumerated()), id: \.offset) { i, url in
                                Button {
                                    appState.navigate(tab: tab, to: url)
                                } label: {
                                    Text(url.lastPathComponent.isEmpty ? "/" : url.lastPathComponent)
                                        .font(.system(size: 11))
                                        .foregroundStyle(i == breadcrumbs.count - 1 ? Color.white : NX.pathText)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 2)
                                        .background(
                                            i == breadcrumbs.count - 1
                                                ? NX.cursor.opacity(0.7)
                                                : Color.clear
                                        )
                                        .clipShape(RoundedRectangle(cornerRadius: 3))
                                }
                                .buttonStyle(.plain)
                                .id(i)
                                if i < breadcrumbs.count - 1 {
                                    Text("›").font(.system(size: 11)).foregroundStyle(NX.separator)
                                }
                            }
                        }
                    }
                    .onChange(of: tab.url) { _, _ in
                        proxy.scrollTo(breadcrumbs.count - 1, anchor: .trailing)
                    }
                    .onAppear {
                        proxy.scrollTo(breadcrumbs.count - 1, anchor: .trailing)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    editText  = tab.url.path
                    isEditing = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { editFocused = true }
                }
                .contextMenu {
                    Button {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(tab.url.path, forType: .string)
                    } label: {
                        Label("경로 복사", systemImage: "doc.on.doc")
                    }
                }

            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(NX.pathBg)
        .overlay(alignment: .bottom) { Divider() }
        .onChange(of: tab.url) { _, _ in
            if isEditing {
                editText  = tab.url.path
                isEditing = false
            }
        }
    }

    private func commitEdit() {
        let p = editText.trimmingCharacters(in: .whitespaces)
        if tab.isSFTP, let client = tab.sftpClient {
            let url = appState.sftpURL(client: client, path: p)
            appState.navigate(tab: tab, to: url)
        } else {
            let url = URL(fileURLWithPath: p)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                appState.navigate(tab: tab, to: url)
            }
        }
    }

    private var breadcrumbs: [URL] {
        var result: [URL] = []
        var built = URL(fileURLWithPath: "/")
        result.append(built)
        for component in tab.url.pathComponents.dropFirst() {
            built = built.appendingPathComponent(component)
            result.append(built)
        }
        return result
    }
}

// MARK: - Favorites Popover

struct FavoritesPopover: View {
    @Environment(AppState.self) private var appState
    let tab: TabInfo
    let systemFavorites: [(name: String, icon: String, url: URL)]
    let onSelect: (URL) -> Void

    var body: some View {
        VStack(spacing: 0) {
            // 시스템 즐겨찾기
            ForEach(Array(systemFavorites.enumerated()), id: \.offset) { _, fav in
                favRow(icon: fav.icon, iconColor: Color.accentColor, name: fav.name) {
                    onSelect(fav.url)
                }
            }

            // 사용자 북마크
            if !appState.bookmarks.isEmpty {
                Divider().overlay(NX.separator).padding(.vertical, 3)
                ForEach(appState.bookmarks) { bm in
                    favRow(icon: "bookmark.fill", iconColor: .yellow, name: bm.name) {
                        onSelect(bm.url)
                    }
                }
            }

            // 현재 폴더 추가
            Divider().overlay(NX.separator).padding(.vertical, 3)
            Button {
                let name = tab.url.lastPathComponent.isEmpty ? "/" : tab.url.lastPathComponent
                appState.addBookmark(url: tab.url, name: name)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "plus.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 16)
                    Text("현재 폴더 추가")
                        .font(.system(size: 11))
                        .foregroundStyle(NX.infoText)
                    Spacer()
                    Text(tab.url.lastPathComponent.isEmpty ? "/" : tab.url.lastPathComponent)
                        .font(.system(size: 10))
                        .foregroundStyle(NX.attrText)
                        .lineLimit(1)
                        .frame(maxWidth: 80, alignment: .trailing)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(width: 210)
        .background(NX.headerBg)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private func favRow(icon: String, iconColor: Color, name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12))
                    .foregroundStyle(iconColor)
                    .frame(width: 16)
                Text(name)
                    .font(.system(size: 12))
                    .foregroundStyle(NX.fileText)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Folder Info Bar

struct FolderInfoBar: View {
    @Environment(AppState.self) private var appState
    var tab: TabInfo
    var pane: PaneState
    var paneID: PaneID
    @State private var diskFree: Int64 = 0

    var body: some View {
        let info = tab.folderInfo(showHidden: pane.showHidden)
        HStack(spacing: 6) {
            // 폴더/파일 수
            Text("\(info.dirs)개 폴더")
                .font(.system(size: 11))
                .foregroundStyle(NX.infoText)
            Text("·").foregroundStyle(NX.separator).font(.system(size: 11))
            Text("\(info.files)개 파일")
                .font(.system(size: 11))
                .foregroundStyle(NX.infoText)
            if info.totalSize > 0 {
                Text("(\(fmtSize(info.totalSize)))")
                    .font(.system(size: 11))
                    .foregroundStyle(NX.attrText)
            }

            Spacer()

            // 여유 공간
            if diskFree > 0 {
                Text("여유 \(ByteSize.string(diskFree))")
                    .font(.system(size: 11))
                    .foregroundStyle(NX.infoText)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(NX.headerBg)
        .overlay(alignment: .bottom) {
            Rectangle().frame(height: 1).foregroundStyle(NX.separator)
        }
        .task(id: tab.url) { diskFree = DiskSpace.free(at: tab.url) }
        // 파일 작업·빌드 등으로 수시로 바뀌므로 주기적으로 다시 읽는다.
        // (폴더 이동 시에만 읽으면 좌우 패널이 서로 다른 시점의 값을 보여준다)
        .onReceive(Timer.publish(every: DiskSpace.refreshInterval, on: .main, in: .common).autoconnect()) { _ in
            diskFree = DiskSpace.free(at: tab.url)
        }
    }

    private func fmtSize(_ b: Int64) -> String {
        if b < 1024          { return "\(b) B" }
        if b < 1_048_576     { return String(format: "%.1f KB", Double(b)/1024) }
        if b < 1_073_741_824 { return String(format: "%.1f MB", Double(b)/1_048_576) }
        return String(format: "%.2f GB", Double(b)/1_073_741_824)
    }
}

// MARK: - Pane File Info Bar  ── 67,584 | 2026-04-13 23:52 | ___ | filename

struct PaneFileInfoBar: View {
    var tab: TabInfo

    var body: some View {
        HStack(spacing: 0) {
            if !tab.selectedIDs.isEmpty {
                // 다중 선택: N개 선택 | 합계 크기
                let sel     = tab.files.filter { tab.selectedIDs.contains($0.id) }
                let selSize = sel.reduce(Int64(0)) { $0 + $1.size }
                let szStr = { let f = NumberFormatter(); f.numberStyle = .decimal; return f.string(from: NSNumber(value: selSize)) ?? "\(selSize)" }()
                Text("\(sel.count)개 선택")
                    .foregroundStyle(NX.selected)
                    .font(.system(size: 11))
                pipe()
                Text("\(szStr) B")
                    .foregroundStyle(NX.sizeText)
                    .font(.system(size: 11))
            } else if let item = tab.cursorFile {
                // 단일 커서: size | date | attr | name
                if !item.isDirectory {
                    Text(item.sizeBytesFormatted)
                        .foregroundStyle(NX.infoText)
                        .font(.system(size: 11))
                    pipe()
                    Text(item.infoDateString)
                        .foregroundStyle(NX.infoText)
                        .font(.system(size: 11))
                    pipe()
                    Text(item.attrString)
                        .foregroundStyle(NX.folderText)
                        .font(.system(size: 11, design: .monospaced))
                    pipe()
                }
                Text(item.name)
                    .foregroundStyle(NX.fileText)
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                Text(" ").font(.system(size: 11))
            }
            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .frame(height: 22)
        .background(NX.infoBg)
        .overlay(alignment: .top) { Rectangle().frame(height: 1).foregroundStyle(NX.separator) }
    }

    @ViewBuilder private func pipe() -> some View {
        Text("  |  ").font(.system(size: 11)).foregroundStyle(NX.separator)
    }
}

struct VolumeInfo: Identifiable, Equatable {
    // 목록을 주기적으로 다시 읽어도 행 ID 가 유지되도록 경로를 ID 로 쓴다
    var id: String { url.path }
    let url: URL
    let name: String
    let totalBytes: Int64
    let freeBytes: Int64

    var freeString: String {
        guard freeBytes > 0 else { return "" }
        return "\(ByteSize.string(freeBytes)) 남음"
    }

    var usedRatio: Double {
        guard totalBytes > 0 else { return 0 }
        return Double(totalBytes - freeBytes) / Double(totalBytes)
    }
}

struct DriveRowView: View {
    var vol: VolumeInfo
    var isCursor: Bool = false
    var onTap: () -> Void
    var onDoubleTap: () -> Void = {}
    @State private var icon: NSImage?
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if let icon { Image(nsImage: icon).resizable().scaledToFit() }
                else { Image(systemName: "internaldrive").font(.system(size: 12)) }
            }
            .frame(width: 16, height: 16)

            Text(vol.name)
                .font(.system(size: 11))
                .foregroundStyle(isCursor ? NX.cursorText : Color(hex: "#4A9EFF"))
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer()

            if vol.totalBytes > 0 {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.white.opacity(0.1))
                        RoundedRectangle(cornerRadius: 2)
                            .fill(vol.usedRatio > 0.9 ? Color.red.opacity(0.7) : Color.orange.opacity(0.7))
                            .frame(width: geo.size.width * vol.usedRatio)
                    }
                }
                .frame(width: 60, height: 6)

                Text(vol.freeString)
                    .font(.system(size: 10))
                    .foregroundStyle(NX.infoText)
                    .lineLimit(1)
                    .frame(width: 92, alignment: .trailing)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 20)
        .background(isCursor ? NX.cursor : hovered ? NX.cursor.opacity(0.4) : Color.clear)
        .onHover { hovered = $0 }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onDoubleTap() }
        .onTapGesture { onTap() }
        .onAppear {
            icon = NSWorkspace.shared.icon(forFile: vol.url.path)
        }
    }
}

