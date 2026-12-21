import AppKit
import Carbon.HIToolbox
import OSLog
import SwiftUI

/// 选择框状态。窗口持有它，SwiftUI 视图只做渲染与双向绑定 ——
/// 这样「每次唤起都重置」能同步完成，不会先闪一下上次的内容。
@MainActor
@Observable
final class VaultPickerState {
    var phase: PasswordPickerWindow.Phase = .choose
    var query = ""
    var selected = 0
    var master = ""
    var error: String?
    var busy = false
    /// 每次唤起自增：视图据此把搜索框焦点收回来
    var presentation = 0

    func reset(phase: PasswordPickerWindow.Phase) {
        self.phase = phase
        query = ""
        selected = 0
        master = ""
        error = nil
        busy = false
        presentation += 1
    }

    /// 当前可见记录：未输入搜索词时优先展示自动匹配候选；输入搜索词时在全库检索（候选优先排前）。
    func visibleEntries(_ tool: MagicPassword) -> [PasswordEntry] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if keyword.isEmpty {
            return tool.pendingCandidates.isEmpty ? tool.store.entries(in: nil) : tool.pendingCandidates
        }
        let candidateRank = Dictionary(
            uniqueKeysWithValues: tool.pendingCandidates.enumerated().map { ($0.element.id, $0.offset) }
        )
        let matched = tool.store.entries(in: nil).filter { $0.searchText.contains(keyword) }
        guard !candidateRank.isEmpty else { return matched }
        return matched.sorted { lhs, rhs in
            let lr = candidateRank[lhs.id] ?? Int.max
            let rr = candidateRank[rhs.id] ?? Int.max
            return lr < rr
        }
    }
}

/// 自动输入选择框：**与主窗口互相独立的浮动面板**。
///
/// 用 NSPanel + .nonactivatingPanel：能拿键盘焦点但不激活 macq，
/// 收起后焦点回到原 app，合成的按键才打得进去。
/// 键盘处理放在本地事件监听里：↑↓ 选择、⏎ 输入、esc 收起，其它按键交给搜索框。
@MainActor
final class PasswordPickerWindow: NSObject, NSWindowDelegate {
    enum Phase { case unlock, choose }

    private static let log = Logger(subsystem: "com.mymy.macq", category: "password-picker")

    private let window: NSPanel
    private let tool: MagicPassword
    let state = VaultPickerState()

    private nonisolated(unsafe) var keyMonitor: Any?
    private var hasPositioned = false
    /// 在 `.accessory` 模式下调用 `NSApp.hide(nil)` 交还焦点后，稍后静默复位 `isHidden`，
    /// 避免影响剪贴板 / 开发者工具箱 / 魔法搜索等其它浮层下次唤起。
    private static var unhideWorkItem: DispatchWorkItem?
    var onFocusLost: (() -> Void)?
    var onCancel: (() -> Void)?

    init(tool: MagicPassword) {
        self.tool = tool
        let hosting = NSHostingController(rootView: PasswordPickerView(tool: tool, state: state)
                    .environment(\.locale, Locale(identifier: AppLanguage.stored.localeIdentifier)))
        hosting.sizingOptions = []
        let panel = NSPanel(contentViewController: hosting)
        panel.title = AppLanguage.localized("魔法密码")
        panel.styleMask = [.titled, .closable, .resizable, .nonactivatingPanel]
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.setContentSize(NSSize(width: 460, height: 420))
        panel.minSize = NSSize(width: 380, height: 260)
        self.window = panel
        super.init()
        panel.delegate = self
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event -> NSEvent? in
            // NSEvent 非 Sendable：先把判定结果落地，再决定是否吞掉这个事件
            let consumed: Bool = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return consumed ? nil : event
        }
    }

    deinit {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
    }

    var isVisible: Bool { window.isVisible }
    var windowNumber: Int { window.windowNumber }

    func show(phase: Phase) {
        Self.cancelScheduledUnhide()
        if NSApp.isHidden {
            NSApp.unhideWithoutActivation()
        }
        state.reset(phase: phase)
        // 解锁框矮一些，候选列表高一些
        let size = phase == .unlock ? NSSize(width: 440, height: 300) : NSSize(width: 460, height: 440)
        let screen = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var frame: NSRect
        if !hasPositioned {
            let x = (screen.midX - size.width / 2).rounded()
            let y = (screen.minY + (screen.height - size.height) * 0.6).rounded()
            frame = NSRect(origin: NSPoint(x: x, y: y), size: size)
            hasPositioned = true
        } else {
            frame = window.frame
            let top = frame.maxY
            frame.size = size
            frame.origin.y = top - size.height
            frame.origin.x = min(max(frame.origin.x, screen.minX + 8), max(screen.minX + 8, screen.maxX - size.width - 8))
            frame.origin.y = min(max(frame.origin.y, screen.minY + 8), max(screen.minY + 8, screen.maxY - size.height - 8))
        }
        window.setFrame(frame, display: true)

        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        // 搜索框/密码框由视图里的 FocusState 通过 presentation 变化拿到焦点
    }

    /// 收起选择框。
    /// `restoreFocus`：主动收起（选好密码 / Esc / 再次按热键）为 true：
    /// 1. 临时禁止开发者工具箱等其它非激活面板在 `orderOut` 瞬间被动接盘 Key Window；
    /// 2. 在 `.accessory` 模式下若无其它可聚焦用户窗口，立刻调 `NSApp.hide(nil)` 强制 WindowServer 释放焦点；
    /// 3. 被动失焦（用户点去了别的 app）传 false，避免干扰用户刚切换的新窗口。
    func hide(restoreFocus: Bool = true) {
        state.master = ""
        guard window.isVisible else { return }
        let hasOtherWindows = hasOtherVisibleUserWindows()
        if restoreFocus {
            DevToolboxPanel.suppressAutoKey = true
        }
        window.makeFirstResponder(nil)
        window.resignKey()
        window.orderOut(nil)
        if restoreFocus {
            if let remainingKey = NSApp.keyWindow, remainingKey !== window, remainingKey is NSPanel {
                remainingKey.resignKey()
            }
            DispatchQueue.main.async {
                DevToolboxPanel.suppressAutoKey = false
            }
        }

        if restoreFocus,
           Self.shouldHideAppOnDismiss(
               policy: NSApp.activationPolicy(),
               hasOtherVisibleWindows: hasOtherWindows
           ) {
            Self.forceHideAppToReleaseFocus(autoRestoreAfter: 0.25)
        }
    }

    /// 仅在纯菜单栏模式（.accessory，主窗口已关闭）且屏幕无其它可聚焦的 MacQ 用户窗口时立刻隐藏应用交权。
    static func shouldHideAppOnDismiss(policy: NSApplication.ActivationPolicy,
                                       hasOtherVisibleWindows: Bool) -> Bool {
        policy == .accessory && !hasOtherVisibleWindows
    }

    /// 兜底强行交权：当 `.accessory` 模式下后台开着开发者工具箱等常驻面板导致 WindowServer 仍把焦点扣在本进程时，
    /// 调 `NSApp.hide(nil)` 强制把 Key Window 推回目标 app，并在完成后静默 `unhideWithoutActivation()` 恢复原位。
    static func forceHideAppToReleaseFocus(autoRestoreAfter delay: TimeInterval?) {
        cancelScheduledUnhide()
        NSApp.hide(nil)
        let fallbackDelay = delay ?? 10.0
        let item = DispatchWorkItem {
            MainActor.assumeIsolated {
                Self.restoreHiddenAppIfNeeded()
            }
        }
        unhideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + fallbackDelay, execute: item)
    }

    /// 自动输入完成 / 中止 / 超时后静默恢复被兜底隐藏的后台浮窗（不激活、不抢焦点）
    static func restoreHiddenAppIfNeeded() {
        cancelScheduledUnhide()
        guard NSApp.isHidden else { return }
        DevToolboxPanel.suppressAutoKey = true
        NSApp.unhideWithoutActivation()
        DispatchQueue.main.async {
            DevToolboxPanel.suppressAutoKey = false
        }
    }

    private static func cancelScheduledUnhide() {
        unhideWorkItem?.cancel()
        unhideWorkItem = nil
    }

    private func hasOtherVisibleUserWindows() -> Bool {
        NSApp.windows.contains { other in
            other !== window
                && other.isVisible
                && other.canBecomeKey
                && other.level != .statusBar
                && !String(describing: type(of: other)).contains("StatusBar")
        }
    }

    func windowWillClose(_ notification: Notification) {
        state.master = ""
        onCancel?()
    }

    func windowDidResignKey(_ notification: Notification) {
        // 延后一拍：菜单跟踪、拖拽、Touch ID 系统认证弹窗都会短暂失焦，那时不该收起浮层
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.window.isKeyWindow, !self.state.busy else { return }
            self.hide(restoreFocus: false)
            self.onFocusLost?()
        }
    }

    // MARK: - 键盘

    /// 返回 true 表示这个按键被吃掉（不再传给搜索框）
    private func handle(_ event: NSEvent) -> Bool {
        guard window.isVisible, window.isKeyWindow else { return false }
        // 中文输入法正在组词上屏时，放行回车/方向键/Esc 给输入法，避免回车上屏直接触发自动输入
        if let tv = window.firstResponder as? NSTextView, tv.hasMarkedText() {
            return false
        }
        let entries = state.visibleEntries(tool)

        switch event.keyCode {
        case UInt16(kVK_Escape):
            if let onCancel { onCancel() } else { hide() }
            return true
        case UInt16(kVK_Return), UInt16(kVK_ANSI_KeypadEnter):
            if state.phase == .unlock {
                submitMaster()
            } else if entries.indices.contains(state.selected) {
                tool.choose(entries[state.selected])
            }
            return true
        case UInt16(kVK_DownArrow):
            guard state.phase == .choose, !entries.isEmpty else { return false }
            state.selected = min(state.selected + 1, entries.count - 1)
            return true
        case UInt16(kVK_UpArrow):
            guard state.phase == .choose, !entries.isEmpty else { return false }
            state.selected = max(state.selected - 1, 0)
            return true
        default:
            return false
        }
    }

    /// 主密码解锁；成功后直接接着匹配
    func submitMaster() {
        guard !state.busy else { return }
        guard !state.master.isEmpty else {
            state.error = AppLanguage.localized("先输入主密码")
            return
        }
        state.busy = true
        let master = state.master
        do {
            try tool.unlock(master: master)
            state.master = ""
            state.error = nil
            state.busy = false
            tool.beginMatch()
        } catch {
            state.busy = false
            state.error = error.localizedDescription
            state.master = ""
        }
    }

    func unlockWithBiometrics() {
        guard !state.busy else { return }
        state.busy = true
        Task { [weak self, tool, state] in
            let ok = await tool.unlockWithBiometrics()
            state.busy = false
            guard let self, self.isVisible else { return }
            if ok {
                state.error = nil
                tool.beginMatch()
            } else {
                state.error = AppLanguage.localized("Touch ID 没通过，用主密码解锁")
                self.window.makeKeyAndOrderFront(nil)
            }
        }
    }
}
