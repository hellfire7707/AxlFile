import SwiftUI

struct DualPaneView: View {
    @Environment(AppState.self) private var appState
    @FocusState private var focusedPane: PaneID?
    @State private var splitRatio: CGFloat = 0.5

    private let dividerW: CGFloat = 22

    var body: some View {
        GeometryReader { geo in
            let leftW = max(160, (geo.size.width - dividerW) * splitRatio)
            VStack(spacing: 0) {
                // 탭바 (좌/우)
                HStack(spacing: 0) {
                    PaneHeaderView(pane: appState.leftPane, paneID: .left)
                        .frame(width: leftW)
                    NX.dividerBg
                        .frame(width: dividerW)
                    PaneHeaderView(pane: appState.rightPane, paneID: .right)
                        .frame(maxWidth: .infinity)
                }
                .fixedSize(horizontal: false, vertical: true)

                // 공용 툴바 — 탭 아래, 경로바 위
                MainToolbar()
                    .zIndex(1)      // 풍선 도움말이 아래 경로바에 가려지지 않도록

                // 패널 본문 (좌/우)
                HStack(spacing: 0) {
                    PaneView(pane: appState.leftPane, paneID: .left, focusedPane: $focusedPane)
                        .frame(width: leftW)

                    MiddleDivider(splitRatio: $splitRatio, totalWidth: geo.size.width, dividerW: dividerW)

                    PaneView(pane: appState.rightPane, paneID: .right, focusedPane: $focusedPane)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .onChange(of: focusedPane) { _, newVal in
            if let val = newVal { appState.activePaneID = val }
        }
        // 다이얼로그가 닫히면 활성 패널로 키보드 포커스를 되돌린다
        // (오버레이 다이얼로그는 시트와 달리 포커스가 자동 복구되지 않는다)
        .onChange(of: appState.isDialogOpen) { _, open in
            guard !open else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(50))
                focusedPane = appState.activePaneID
            }
        }
        .task {
            try? await Task.sleep(for: .milliseconds(80))
            focusedPane = .left
        }
    }
}

// MARK: - Middle Divider

struct MiddleDivider: View {
    @Environment(AppState.self) private var appState
    @Binding var splitRatio: CGFloat
    var totalWidth: CGFloat
    var dividerW: CGFloat

    @State private var baseRatio: CGFloat = 0.5
    @State private var isHovered = false

    var body: some View {
        VStack(spacing: 2) {
            Spacer()
            divBtn("arrow.right",           help: "→ 복사") { appState.copySelectionToOpposite() }
            divBtn("arrow.left.arrow.right", help: "↔ 이동") { appState.moveSelectionToOpposite() }
            Spacer()
        }
        .frame(width: dividerW)
        .background(isHovered ? NX.cursor.opacity(0.4) : NX.dividerBg)
        .overlay(alignment: .leading)  { Rectangle().frame(width: 1).foregroundStyle(NX.separator) }
        .overlay(alignment: .trailing) { Rectangle().frame(width: 1).foregroundStyle(NX.separator) }
        .onHover { h in
            isHovered = h
            if h { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
        }
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { v in
                    let usable = totalWidth - dividerW
                    splitRatio = min(0.80, max(0.20, baseRatio + v.translation.width / usable))
                }
                .onEnded { v in
                    let usable = totalWidth - dividerW
                    baseRatio  = min(0.80, max(0.20, baseRatio + v.translation.width / usable))
                    splitRatio = baseRatio
                }
        )
        .onAppear { baseRatio = splitRatio }
    }

    @ViewBuilder
    private func divBtn(_ icon: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: dividerW, height: 20)
        }
        .buttonStyle(.borderless)
        .help(help)
    }
}
