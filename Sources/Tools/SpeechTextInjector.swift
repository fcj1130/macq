import AppKit
import OSLog

/// 把识别结果送进当前焦点输入框：写剪贴板 → 模拟 ⌘V → 稍后还原剪贴板。
///
/// 不用逐字 CGEvent 输入：中文/emoji 走键盘事件要拆成 unicode 片段，
/// 遇到受保护的输入框（终端、密码框）容易丢字，粘贴更稳。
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
        // 整块快照：只备份字符串的话，用户的图片/文件剪贴板会被我们清空
        let previousItems = pasteboard.pasteboardItems?.compactMap { $0.copy() as? NSPasteboardItem } ?? []

        pasteboard.clearContents()
        pasteboard.setString(trimmed, forType: .string)
        let ours = pasteboard.changeCount

        postPaste()
        if autoEnter {
            postReturn()
        }

        // 目标 app 读过剪贴板后（约 1 秒）还原，避免污染用户的复制历史；
        // 期间用户自己又复制了东西（changeCount 变了）就不动。
        DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) {
            guard pasteboard.changeCount == ours else { return }
            pasteboard.clearContents()
            if !previousItems.isEmpty {
                pasteboard.writeObjects(previousItems)
            }
        }
    }

    private static func postPaste() {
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
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false)
        else { return }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}
