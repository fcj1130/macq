import AppKit
import OSLog

/// 把识别结果送进当前焦点输入框：写剪贴板 → 模拟 ⌘V → 稍后还原剪贴板。
///
/// 不用逐字 CGEvent 输入：中文/emoji 走键盘事件要拆成 unicode 片段，
/// 遇到受保护的输入框（终端、密码框）容易丢字，粘贴更稳。
/// 标记「这段时间的键盘事件是我们自己合成的」。
///
/// 为什么需要：模拟 ⌘V 会走系统事件流，我们自己的热键监听器也会收到
/// 随之而来的 flagsChanged。若 holdKey 设成 ⌘，就会自激成「按下 → 开始录音」。
/// 对应 Talvio 的 InjectedInputGuard。
enum SynthesizedInput {
    private static let lock = NSLock()
    private static var until: Date?

    /// 注入前后各调用一次都不为过，窗口给足 350ms
    static func mark(_ duration: TimeInterval = 0.35) {
        lock.lock()
        until = Date().addingTimeInterval(duration)
        lock.unlock()
    }

    /// 供事件回调线程调用（带锁，不能走 MainActor）
    static var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let until else { return false }
        return Date() < until
    }
}

enum SpeechTextInjector {
    private static let log = Logger(subsystem: "com.mymy.macq", category: "SpeechTextInjector")

    /// 还原前等多久（给目标 app 时间去读剪贴板）
    private static let restoreDelay: TimeInterval = 1.2

    /// 粘贴文本；autoEnter 为真时补一个回车
    static func insert(_ text: String, autoEnter: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard SystemPermissions.trusted else {
            log.error("缺少辅助功能权限，无法粘贴")
            return
        }

        let pasteboard = NSPasteboard.general
        // 只备份纯文本。绝不能 copy() NSPasteboardItem：剪贴板里有图片/文件/
        // file promise 时，深拷贝会构造出损坏对象，后续一访问就崩（本机实证：
        // 改成整块快照后「松手即崩」，回退字符串版本即恢复）。
        let previousText = pasteboard.string(forType: .string)
        let types = pasteboard.types ?? []
        let hadRichContent = types.contains { $0 != .string }

        pasteboard.clearContents()
        pasteboard.setString(trimmed, forType: .string)
        let ours = pasteboard.changeCount

        postPaste()
        if autoEnter {
            postReturn()
        }

        // 目标 app 读过剪贴板后（约 1 秒）还原，避免污染用户的复制历史；
        // 期间用户自己又复制了东西（changeCount 变了）就不动。
        // 原本就是富内容（图片/文件）时不再还原：宁可保留识别文本，也不构造副本
        guard !hadRichContent, let previousText else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) {
            guard pasteboard.changeCount == ours else { return }
            pasteboard.clearContents()
            pasteboard.setString(previousText, forType: .string)
        }
    }

    private static func postPaste() {
        SynthesizedInput.mark()
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
        else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private static func postReturn() {
        SynthesizedInput.mark()
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false)
        else { return }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}
