import SwiftUI

// MARK: - OverwriteConflict  (AppState에 저장, continuation 보유)

final class OverwriteConflict: @unchecked Sendable {
    let srcURL: URL
    let dstURL: URL
    /// 작업 대상이 여러 개일 때만 "모두 ..." 버튼을 보여준다
    let isMultiple: Bool
    private let cont: CheckedContinuation<OverwriteAction, Never>

    init(srcURL: URL, dstURL: URL, isMultiple: Bool,
         continuation: CheckedContinuation<OverwriteAction, Never>) {
        self.srcURL = srcURL
        self.dstURL = dstURL
        self.isMultiple = isMultiple
        self.cont = continuation
    }

    func resolve(_ action: OverwriteAction) {
        cont.resume(returning: action)
    }
}

// MARK: - OverwriteConflictDialog

struct OverwriteConflictDialog: View {
    let conflict: OverwriteConflict
    var onResolve: (OverwriteAction) -> Void

    /// 체크하면 남은 충돌에도 같은 선택을 적용한다 (여러 항목 작업일 때만 표시)
    @State private var applyAll = false
    /// 키보드로 선택된 버튼 (0 = 건너뛰기, 1 = 이름 변경, 2 = 덮어쓰기)
    @State private var selected = 0
    @FocusState private var focused: Bool

    private static let choices: [(label: String, single: OverwriteAction, all: OverwriteAction, destructive: Bool)] = [
        ("건너뛰기",  .skip,      .skipAll,      false),
        ("이름 변경", .rename,    .renameAll,    false),
        ("덮어쓰기",  .overwrite, .overwriteAll, true),
    ]

    private var srcAttrs: FileAttrs { FileAttrs(url: conflict.srcURL) }
    private var dstAttrs: FileAttrs { FileAttrs(url: conflict.dstURL) }

    var body: some View {
        ZStack {
            // 뒤쪽 UI 클릭 차단 — 다이얼로그 밖으로 포커스가 빠지지 않도록
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { focused = true }

            panel
                // 포커스용 투명 뷰로 키보드 이벤트 수신
                .background(
                    Color.clear
                        .focusable()
                        .focused($focused)
                        .focusEffectDisabled()
                        .onKeyPress(.leftArrow)  { move(-1); return .handled }
                        .onKeyPress(.rightArrow) { move(1);  return .handled }
                        .onKeyPress(.tab)        { move(1);  return .handled }
                        .onKeyPress(.return)     { choose(selected); return .handled }
                        .onKeyPress(.space) {
                            if conflict.isMultiple { applyAll.toggle() }
                            return .handled
                        }
                        .onKeyPress(.escape)     { choose(0); return .handled }   // Esc = 건너뛰기
                )
        }
        .onAppear {
            selected = 0       // 기본값: 건너뛰기 (안전)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { focused = true }
        }
        // 다른 곳으로 포커스가 넘어가면 다시 가져온다
        .onChange(of: focused) { _, isFocused in
            if !isFocused {
                DispatchQueue.main.async { focused = true }
            }
        }
    }

    private func move(_ delta: Int) {
        let n = Self.choices.count
        selected = (selected + delta + n) % n
    }

    private func choose(_ index: Int) {
        let c = Self.choices[index]
        onResolve(conflict.isMultiple && applyAll ? c.all : c.single)
    }

    private var panel: some View {
        VStack(spacing: 0) {
            // 헤더
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                    .font(.system(size: 16))
                Text("파일 충돌")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(NX.fileText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color(hex: "#404040"))
            .overlay(alignment: .bottom) { Rectangle().frame(height: 1).foregroundStyle(Color(hex: "#555555")) }

            // 파일명 요약
            Text("\"\(conflict.dstURL.lastPathComponent)\" 이(가) 대상 폴더에 이미 존재합니다")
                .font(.system(size: 11))
                .foregroundStyle(NX.infoText)
                .lineLimit(2)
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .frame(maxWidth: .infinity, alignment: .leading)

            // 비교 테이블
            comparisonTable
                .padding(.horizontal, 16)
                .padding(.top, 8)

            Divider()
                .padding(.top, 12)
                .overlay(NX.separator)

            // 버튼 행
            buttonRow
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
        .frame(width: 500)
        .background(Color(hex: "#323232"))
        .overlay { Rectangle().strokeBorder(Color(hex: "#555555"), lineWidth: 1) }
        .shadow(color: .black.opacity(0.8), radius: 20, x: 0, y: 8)
    }

    // MARK: - Comparison Table

    private var comparisonTable: some View {
        VStack(spacing: 0) {
            // 헤더 행
            HStack(spacing: 0) {
                colLabel("항목").frame(width: 70, alignment: .leading)
                colLabel("원본").frame(maxWidth: .infinity, alignment: .leading)
                colLabel("대상").frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(NX.headerBg)

            Divider().overlay(NX.separator)

            // 파일 이름 행
            tableRow(
                label: "이름",
                srcVal: conflict.srcURL.lastPathComponent,
                dstVal: conflict.dstURL.lastPathComponent,
                highlight: false
            )

            Divider().overlay(NX.separator)

            // 크기 행
            let srcSize = srcAttrs.size
            let dstSize = dstAttrs.size
            let sizeHighlight = (srcSize ?? 0) < (dstSize ?? 0)
            let sizeNote: String? = {
                guard let s = srcSize, let d = dstSize else { return nil }
                if d > s { return "더 큼" }
                if d < s { return "더 작음" }
                return nil
            }()
            tableRow(
                label: "크기",
                srcVal: fmtSize(srcSize),
                dstVal: fmtSize(dstSize),
                highlight: sizeHighlight,
                dstNote: sizeNote
            )

            Divider().overlay(NX.separator)

            // 수정일 행
            let srcDate = srcAttrs.modified
            let dstDate = dstAttrs.modified
            tableRow(
                label: "수정일",
                srcVal: fmtDate(srcDate),
                dstVal: fmtDate(dstDate),
                highlight: dstDate != nil && srcDate != nil && dstDate! > srcDate!,
                dstNote: dstDate != nil && srcDate != nil
                    ? (dstDate! > srcDate! ? "더 최신" : (dstDate! < srcDate! ? "더 오래됨" : nil))
                    : nil
            )
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(NX.separator, lineWidth: 1) }
    }

    @ViewBuilder
    private func tableRow(label: String, srcVal: String, dstVal: String,
                          highlight: Bool, dstNote: String? = nil) -> some View {
        HStack(spacing: 0) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(NX.headerText)
                .frame(width: 70, alignment: .leading)

            Text(srcVal)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(NX.fileText)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 4) {
                Text(dstVal)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(highlight ? Color.orange : NX.fileText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let note = dstNote {
                    Text("(\(note))")
                        .font(.system(size: 10))
                        .foregroundStyle(Color.orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(NX.rowEven)
    }

    @ViewBuilder
    private func colLabel(_ s: String) -> some View {
        Text(s)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(NX.headerText)
    }

    // MARK: - Button Row

    private var buttonRow: some View {
        HStack(spacing: 8) {
            if conflict.isMultiple {
                Toggle(isOn: $applyAll) {
                    Text("모든 항목에 적용")
                        .font(.system(size: 11))
                        .foregroundStyle(NX.fileText)
                }
                .toggleStyle(.checkbox)
                .focusable(false)
            }
            Spacer()
            ForEach(Self.choices.indices, id: \.self) { i in
                actionBtn(Self.choices[i].label,
                          isSelected: selected == i,
                          isDestructive: Self.choices[i].destructive) { choose(i) }
            }
        }
    }

    @ViewBuilder
    private func actionBtn(_ label: String, isSelected: Bool, isDestructive: Bool,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                .frame(width: 76, height: 24)
                .foregroundStyle(isSelected
                    ? (isDestructive ? .white : NX.fileText)
                    : NX.infoText)
                .background(isSelected
                    ? (isDestructive ? Color.red.opacity(0.85) : NX.cursor)
                    : NX.headerBg)
                .overlay { Rectangle().strokeBorder(NX.separator, lineWidth: 1) }
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    // MARK: - Helpers

    private func fmtSize(_ size: Int64?) -> String {
        guard let size else { return "–" }
        if size == 0 { return "0 B" }
        if size < 1024 { return "\(size) B" }
        if size < 1_048_576 { return String(format: "%.1f KB", Double(size) / 1024) }
        if size < 1_073_741_824 { return String(format: "%.1f MB", Double(size) / 1_048_576) }
        return String(format: "%.2f GB", Double(size) / 1_073_741_824)
    }

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; return f
    }()

    private func fmtDate(_ date: Date?) -> String {
        guard let date else { return "–" }
        return Self.dateFmt.string(from: date)
    }
}

// MARK: - FileAttrs  (파일 속성 읽기)

private struct FileAttrs {
    let size: Int64?
    let modified: Date?

    init(url: URL) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let vals = try? url.resourceValues(forKeys: keys)
        size     = vals?.fileSize.map { Int64($0) }
        modified = vals?.contentModificationDate
    }
}
