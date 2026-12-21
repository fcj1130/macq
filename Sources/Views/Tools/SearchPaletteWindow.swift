import AppKit
import OSLog
import SwiftUI

private let logger = Logger(subsystem: "com.mymy.macq", category: "magicsearch")

/// 弱引用盒子：视图的闭包在窗口 init 期间就要建好，那时 self 还不能用。
private final class WeakBox<Value: AnyObject> {
    weak var value: Value?
}

/// 搜索浮窗：与主窗口互相独立的 NSPanel。
///
/// 用 .nonactivatingPanel 拿键盘焦点但**不激活 MacQ**，唤出/收起都不会把主窗口拽到前台，
/// 也不会打断你正在用的 app。键盘处理放在本地事件监听里（不用 SwiftUI 的 onKeyPress），
/// 但输入本身交给 TextField——中文输入法必须要真正的文本编辑器，自己拼字符会丢掉候选词。
@MainActor
final class SearchPaletteWindow: NSObject, NSWindowDelegate {
    private let window: NSPanel
    private let search: MagicSearch
    private let store: SearchStore
    let state: SearchPaletteState

    private nonisolated(unsafe) var keyMonitor: Any?
    private var generation = 0
    private var queryWorkItem: DispatchWorkItem?
    private var toastWorkItem: DispatchWorkItem?
    private var unhideWorkItem: DispatchWorkItem?
    /// 第一次唤出才居中，之后沿用用户拖到的位置
    private var hasPositioned = false
    var onFocusLost: (() -> Void)?

    init(search: MagicSearch) {
        self.search = search
        self.store = search.store

        let state = SearchPaletteState()
        self.state = state

        let box = WeakBox<SearchPaletteWindow>()
        let hosting = NSHostingController(rootView: SearchPaletteView(
            state: state,
            search: search,
            onQueryChange: { text in MainActor.assumeIsolated { box.value?.queryChanged(text) } },
            onFilterChange: { filter in MainActor.assumeIsolated { box.value?.filterChanged(filter) } },
            onActivate: { hit in MainActor.assumeIsolated { box.value?.activate(hit, reveal: false) } },
            onReveal: { hit in MainActor.assumeIsolated { box.value?.activate(hit, reveal: true) } },
            onCopyPath: { hit in MainActor.assumeIsolated { box.value?.copyPath(hit) } }
        ).environment(\.locale, Locale(identifier: AppLanguage.stored.localeIdentifier)))
        hosting.sizingOptions = []

        let panel = NSPanel(contentViewController: hosting)
        panel.title = AppLanguage.localized("魔法搜索")
        panel.styleMask = [.titled, .closable, .resizable, .nonactivatingPanel, .fullSizeContentView]
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        panel.setContentSize(NSSize(width: 760, height: 520))
        panel.minSize = NSSize(width: 640, height: 380)
        self.window = panel

        super.init()
        box.value = self
        panel.delegate = self

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event -> NSEvent? in
            let consumed: Bool = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return consumed ? nil : event
        }
    }

    deinit {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
    }

    // MARK: 显示 / 隐藏

    var isVisible: Bool { window.isVisible }
    var windowNumber: Int { window.windowNumber }

    func show() {
        unhideWorkItem?.cancel()
        unhideWorkItem = nil
        if NSApp.isHidden {
            NSApp.unhideWithoutActivation()
        }
        state.presentation += 1
        state.toast = nil

        centerOnScreen()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        logger.info("唤起魔法搜索窗口")

        // 保留上次的查询、筛选、结果和选中项，再次唤起能接着看；
        // 同时后台静默重搜一遍，免得显示的是几小时前的旧结果。
        if !state.query.isEmpty || state.filter != nil {
            queryChanged(state.query, keepSelection: true)
        }
    }

    /// 收起浮窗。
    /// 主动收起（Esc / 再次按热键 / 点关闭）在 `.accessory` 模式下若无其它可见用户窗口，
    /// 调用 `NSApp.hide(nil)` 把 Key Window 交回上一个 app，并延时静默复位 `isHidden`。
    func hide(restoreFocus: Bool = true) {
        guard window.isVisible else { return }
        queryWorkItem?.cancel()
        window.makeFirstResponder(nil)
        window.resignKey()
        window.orderOut(nil)

        if restoreFocus,
           PasswordPickerWindow.shouldHideAppOnDismiss(
               policy: NSApp.activationPolicy(),
               hasOtherVisibleWindows: hasOtherVisibleUserWindows()
           ) {
            NSApp.hide(nil)
            scheduleUnhideReset()
        }
    }

    private func hasOtherVisibleUserWindows() -> Bool {
        NSApp.windows.contains { other in
            other !== window
                && other.isVisible
                && other.level != .statusBar
                && !String(describing: type(of: other)).contains("StatusBar")
        }
    }

    private func scheduleUnhideReset() {
        unhideWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.window.isVisible, NSApp.isHidden else { return }
                NSApp.unhideWithoutActivation()
            }
        }
        unhideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
    }

    private func centerOnScreen() {
        guard !hasPositioned else { return }
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        hasPositioned = true
        let size = window.frame.size
        window.setFrameOrigin(NSPoint(
            x: (visible.midX - size.width / 2).rounded(),
            y: (visible.midY - size.height / 2 + visible.height * 0.16).rounded()
        ))
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        hide(restoreFocus: true)
        onFocusLost?()
        return false
    }

    func windowDidResignKey(_ notification: Notification) {
        // 延后一拍：菜单跟踪、拖拽会短暂失焦；被动失焦时不强行还焦点给旧 app
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window.isVisible, !self.window.isKeyWindow,
                  self.window.attachedSheet == nil
            else { return }
            self.hide(restoreFocus: false)
            self.onFocusLost?()
        }
    }

    // MARK: 搜索

    /// 索引加载或重建就绪后，若浮窗正开着且有查询/筛选，立即用新索引刷新当前结果。
    func refreshCurrentQuery() {
        guard isVisible else { return }
        let trimmed = state.query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty || state.filter != nil else { return }
        queryChanged(state.query, keepSelection: true, immediate: true)
    }

    func filterChanged(_ filter: SearchFileType?) {
        state.filter = filter
        queryChanged(state.query, keepSelection: false, immediate: true)
    }

    func queryChanged(_ text: String, keepSelection: Bool = false, immediate: Bool = false) {
        generation += 1
        let current = generation
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let activeFilter = state.filter

        guard !trimmed.isEmpty || activeFilter != nil else {
            queryWorkItem?.cancel()
            state.results = []
            state.selected = 0
            state.elapsed = 0
            return
        }

        // 打字 50ms 防抖；点击类型芯片时 0ms 立即响应
        queryWorkItem?.cancel()
        let store = self.store
        let item = DispatchWorkItem { [weak self] in
            let started = DispatchTime.now().uptimeNanoseconds
            let hits = store.search(trimmed, filter: activeFilter, limit: 200)
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            DispatchQueue.main.async {
                guard let self else { return }
                // 打字比搜索快时，旧结果不覆盖新结果
                guard self.generation == current else { return }
                self.state.results = hits
                self.state.elapsed = elapsed
                if keepSelection {
                    // 静默刷新时别把用户选的那条顶掉
                    self.state.selected = min(self.state.selected, max(0, hits.count - 1))
                } else {
                    self.state.selected = 0
                }
            }
        }
        queryWorkItem = item
        if immediate {
            DispatchQueue.global(qos: .userInitiated).async(execute: item)
        } else {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.05, execute: item)
        }
    }

    // MARK: 动作

    func activate(_ hit: SearchHit, reveal: Bool) {
        // 结果可能是上次唤出留下的，期间文件被删/移走就只给提示，别静默失败
        guard FileManager.default.fileExists(atPath: hit.path) else {
            flashToast(AppLanguage.localized("文件已不存在"))
            return
        }
        logger.info("打开搜索结果：\(hit.path, privacy: .public) 访达=\(reveal, privacy: .public)")
        hide(restoreFocus: false)
        if reveal {
            NSWorkspace.shared.selectFile(hit.path, inFileViewerRootedAtPath: "")
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: hit.path))
        }
    }

    func copyPath(_ hit: SearchHit) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(hit.path, forType: .string)
        // 复制没有任何视觉反馈，用户会怀疑没生效
        flashToast(AppLanguage.localized("已复制路径"))
    }

    private func flashToast(_ text: String) {
        state.toast = text
        toastWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.state.toast = nil }
        toastWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: item)
    }

    private var currentHit: SearchHit? {
        guard state.results.indices.contains(state.selected) else { return state.results.first }
        return state.results[state.selected]
    }

    // MARK: 键盘

    /// 返回 true 表示这个按键已被消费（不再往下传）
    @discardableResult
    func handle(_ event: NSEvent) -> Bool {
        guard event.window === window, window.isVisible else { return false }
        // 输入法正在拼字（屏幕上还有候选词）时所有按键必须交给输入法：
        // 否则按 ⏎ 会直接打开文件、按 ↑↓ 会移动结果，候选词根本选不出来
        if let editor = window.firstResponder as? NSTextView, editor.hasMarkedText() { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        switch event.keyCode {
        case 125: return move(1)                        // ↓
        case 126: return move(-1)                       // ↑
        case 36, 76:                                    // ⏎ / 小键盘 ⏎
            guard let hit = currentHit else { return true }
            activate(hit, reveal: flags.contains(.command))
            return true
        case 53:                                        // esc
            hide()
            onFocusLost?()
            return true
        default:
            break
        }

        // ⌘⇧C 复制路径（⌘C 留给输入框自己复制查询文字）
        if flags.contains(.command), flags.contains(.shift),
           event.charactersIgnoringModifiers?.lowercased() == "c" {
            if let hit = currentHit { copyPath(hit) }
            return true
        }
        return false
    }

    private func move(_ delta: Int) -> Bool {
        guard !state.results.isEmpty else { return true }
        state.selected = min(max(0, state.selected + delta), state.results.count - 1)
        state.scrollTick += 1
        return true
    }
}
