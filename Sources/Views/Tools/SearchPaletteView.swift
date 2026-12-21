import AppKit
import SwiftUI

/// 搜索浮窗的全部可变状态。放在窗口里而不是视图的 @State：
/// 每次唤起要**同步**清空上一次的查询与结果，@State 更新滞后一拍会闪一下旧内容。
@MainActor
@Observable
final class SearchPaletteState {
    var query = ""
    /// 类型筛选芯片：nil 表示「全部」
    var filter: SearchFileType? = nil
    var results: [SearchHit] = []
    var selected = 0
    var elapsed: Double = 0
    var presentation = 0
    /// 短暂的状态提示（比如"已复制路径"）
    var toast: String?
    /// 只有键盘上下移动才滚动列表；鼠标点选时别把点中的行甩到中间
    var scrollTick = 0
}

/// 右键命中探测：只在右键时接住 hitTest（用于把选中行移到鼠标下），
/// 其余情况一律返回 nil 穿透，左键、滚动、contextMenu 都不受影响。
private struct RightClickDetector: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.action = action
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        view.action = action
    }

    final class ProbeView: NSView {
        var action: (() -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard NSApp.currentEvent?.type == .rightMouseDown else { return nil }
            let action = self.action
            // 不能在 hitTest 里直接改 SwiftUI 状态，会撞上"视图更新期间修改状态"
            DispatchQueue.main.async { action?() }
            return nil
        }
    }
}

struct SearchPaletteView: View {
    @Bindable var state: SearchPaletteState
    let search: MagicSearch
    var onQueryChange: (String) -> Void
    var onFilterChange: (SearchFileType?) -> Void = { _ in }
    var onActivate: (SearchHit) -> Void
    var onReveal: (SearchHit) -> Void
    var onCopyPath: (SearchHit) -> Void

    @FocusState private var focused: Bool

    private static let homePath = FileManager.default.homeDirectoryForCurrentUser.path

    var body: some View {
        VStack(spacing: 0) {
            searchField
            filterBar
            Divider()
            results
            Divider()
            footer
        }
        .frame(minWidth: 640, minHeight: 380)
        .background(.regularMaterial)
        .onChange(of: state.presentation) { _, value in
            focused = true
            // 再次唤出时把上次的查询全选：既能看到上次搜的是什么，
            // 直接打字又能整段替换掉。同时校验窗口仍可见且聚焦，避免已收起时误发给别处。
            let current = value
            DispatchQueue.main.async {
                guard state.presentation == current,
                      search.isPaletteVisible,
                      focused,
                      NSApp.keyWindow?.firstResponder is NSTextView
                else { return }
                NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
            }
        }
        .onAppear { focused = true }
    }

    // MARK: 输入

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.secondary)

            TextField(AppLanguage.localized("搜索文件…"), text: $state.query)
                .textFieldStyle(.plain)
                .font(.system(size: 20, weight: .regular))
                .focused($focused)
                .onChange(of: state.query) { _, value in onQueryChange(value) }

            if !state.query.isEmpty {
                Button {
                    state.query = ""
                    focused = true
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }

            rebuildButton
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    // MARK: 类型筛选

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                filterChip(title: AppLanguage.localized("全部"), selected: state.filter == nil) {
                    onFilterChange(nil)
                }
                ForEach(SearchFileType.allCases) { type in
                    filterChip(title: type.title, selected: state.filter == type) {
                        onFilterChange(type)
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func filterChip(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
            focused = true
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.white : Color.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(
                    Capsule(style: .continuous)
                        .fill(selected ? Color.accentColor : Color.primary.opacity(0.06))
                )
        }
        .buttonStyle(.plain)
    }

    private var rebuildButton: some View {
        Button {
            search.rebuild()
            focused = true
        } label: {
            HStack(spacing: 4) {
                if search.phase.isBusy {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                }
                Text(AppLanguage.localized("重建索引"))
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(search.needsManualRebuild ? Color.orange : Color.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(search.needsManualRebuild
                          ? Color.orange.opacity(0.14)
                          : Color.primary.opacity(0.06))
            )
        }
        .buttonStyle(.plain)
        .disabled(!search.enabled || search.phase.isBusy)
        .help(search.needsManualRebuild
              ? AppLanguage.localized("检测到大量文件变动，点击手动重建索引")
              : AppLanguage.localized("手动重建整个文件索引"))
    }

    private var isIdleQuery: Bool {
        state.query.trimmingCharacters(in: .whitespaces).isEmpty && state.filter == nil
    }

    // MARK: 结果

    private var results: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    if isIdleQuery {
                        hint(appearsWhenIdle)
                    } else if state.results.isEmpty {
                        hint(search.phase.isBusy
                             ? AppLanguage.localized("正在建立索引，稍等片刻…")
                             : AppLanguage.localized("没有匹配的文件"))
                    } else {
                        ForEach(Array(state.results.enumerated()), id: \.element.id) { index, hit in
                            row(hit, selected: index == state.selected)
                                .id(hit.id)
                                .contentShape(Rectangle())
                                // 单击只选中，双击才打开（双击时单击也会先选中，无副作用）
                                .simultaneousGesture(TapGesture(count: 2).onEnded { onActivate(hit) })
                                .simultaneousGesture(TapGesture(count: 1).onEnded { select(hit) })
                                // 右键先把选中行挪到鼠标下，否则高亮还停在上一次点的行上
                                .overlay(RightClickDetector { select(hit) })
                                .contextMenu {
                                    // 菜单顶部写明作用于哪个文件，杜绝"到底删/开的是哪个"
                                    Button(hit.name) {}.disabled(true)
                                    Divider()
                                    Button(AppLanguage.localized("打开")) { onActivate(hit) }
                                    Button(AppLanguage.localized("在访达中显示")) { onReveal(hit) }
                                    Divider()
                                    Button(AppLanguage.localized("复制路径")) { onCopyPath(hit) }
                                }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            .onChange(of: state.scrollTick) { _, _ in
                guard state.results.indices.contains(state.selected) else { return }
                let targetID = state.results[state.selected].id
                withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(targetID, anchor: .center) }
            }
        }
    }

    private func select(_ hit: SearchHit) {
        if let pos = state.results.firstIndex(where: { $0.id == hit.id }) {
            state.selected = pos
        }
    }

    private var appearsWhenIdle: String {
        if search.phase.isBusy { return AppLanguage.localized("正在建立索引，稍等片刻…") }
        return AppLanguage.localized("输入文件名、路径片段，或 ext:pdf、type:code、in:Downloads")
    }

    private func hint(_ text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "sparkle.magnifyingglass")
                .font(.system(size: 28))
                .foregroundStyle(.tertiary)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }

    private func row(_ hit: SearchHit, selected: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon(for: hit))
                .font(.system(size: 15))
                .foregroundStyle(selected ? Color.accentColor : .secondary)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 1) {
                Text(hit.name)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Text(parentPath(hit))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 12)

            VStack(alignment: .trailing, spacing: 1) {
                if !hit.isDirectory, hit.size > 0 {
                    Text(SearchHit.sizeText(hit.size))
                }
                Text(hit.modifiedText)
            }
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
            .monospacedDigit()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.16) : .clear)
        )
    }

    private func parentPath(_ hit: SearchHit) -> String {
        let parent = (hit.path as NSString).deletingLastPathComponent
        let home = Self.homePath
        return parent.hasPrefix(home) ? "~" + parent.dropFirst(home.count) : parent
    }

    private func icon(for hit: SearchHit) -> String {
        let ext = hit.isDirectory ? "" : SearchIndex.extensionOf(hit.name)
        if let matched = SearchFileType.match(name: hit.name, extension: ext, isDirectory: hit.isDirectory) {
            return matched == .folder ? "folder.fill" : matched.systemImage
        }
        return "doc"
    }

    // MARK: 底栏

    private var footer: some View {
        HStack(spacing: 10) {
            if let toast = state.toast {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(toast)
            } else if search.phase.isBusy {
                ProgressView().controlSize(.small)
                Text(search.phaseText)
            } else if isIdleQuery {
                Text(search.indexSummary)
            } else {
                Text("\(state.results.count) " + AppLanguage.localized("个结果"))
                Text("·")
                Text(String(format: "%.1f ms", state.elapsed))
                    .monospacedDigit()
            }

            Spacer()

            Text(AppLanguage.localized("⏎ 或双击打开 · ⌘⏎ 访达 · ⌘⇧C 复制路径 · 右键更多 · ⎋ 关闭"))
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}
