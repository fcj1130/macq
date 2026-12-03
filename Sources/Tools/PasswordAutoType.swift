import AppKit
import ApplicationServices
import Carbon.HIToolbox
import OSLog

/// 自动输入的上下文：谁在最前面、窗口标题是什么、浏览器当前标签页是什么 URL。
struct AutoTypeTarget {
    var appName: String
    var bundleID: String?
    var windowTitle: String
    var browserURL: URL?
    var pid: pid_t
}

/// 读取前台 app 的上下文。
///
/// - 窗口标题：辅助功能（AX）取 kAXFocusedWindow 的 kAXTitle，不需要额外权限
/// - 浏览器 URL：AppleScript 问一次，首次会弹「自动化」授权；失败就只用标题匹配
enum AutoTypeTargetReader {
    private static let log = Logger(subsystem: "com.mymy.macq", category: "autotype-target")

    /// AppleScript 能取到「当前标签页 URL」的浏览器（Firefox 不支持，只走向标题匹配）
    static let browsers: [String: String] = [
        "com.apple.Safari": "Safari",
        "com.apple.SafariTechnologyPreview": "Safari Technology Preview",
        "com.google.Chrome": "Google Chrome",
        "com.google.Chrome.canary": "Google Chrome Canary",
        "com.microsoft.edgemac": "Microsoft Edge",
        "com.brave.Browser": "Brave Browser",
        "com.vivaldi.Vivaldi": "Vivaldi",
        "company.thebrowser.Browser": "Arc",
    ]

    static func current() -> AutoTypeTarget? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        // 最前台是我们自己：说明浮层还没收起，别把自己当目标
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let bundleID = app.bundleIdentifier
        return AutoTypeTarget(
            appName: app.localizedName ?? "",
            bundleID: bundleID,
            windowTitle: windowTitle(of: app.processIdentifier),
            browserURL: bundleID.flatMap(browserURL(bundleID:)),
            pid: app.processIdentifier
        )
    }

    /// 焦点窗口的标题（AX 未授权时返回空串，后续只靠 URL / 标签匹配）
    static func windowTitle(of pid: pid_t) -> String {
        guard SystemPermissions.trusted else { return "" }
        let app = AXUIElementCreateApplication(pid)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window else { return "" }
        var title: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &title) == .success,
              let text = title as? String else { return "" }
        return text
    }

    /// 当前标签页 URL（非浏览器 / 未授权 / 脚本失败 → nil）
    static func browserURL(bundleID: String) -> URL? {
        guard let appName = browsers[bundleID] else { return nil }
        let script = """
        with timeout of 2 seconds
            tell application "\(appName)"
                if (count of windows) = 0 then return ""
                return URL of active tab of front window
            end tell
        end timeout
        """
        var error: NSDictionary?
        guard let result = NSAppleScript(source: script)?.executeAndReturnError(&error) else {
            // 用户拒绝自动化授权时 AppleScript 会一直失败：只记 debug，不打扰
            if let error { log.debug("读取浏览器 URL 失败：\(error.description, privacy: .public)") }
            return nil
        }
        let text = result.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty, let url = URL(string: text) else { return nil }
        return url
    }
}

/// 记录与当前窗口的匹配打分。
///
/// 只做「够用且可解释」的启发式：URL 域名 > 窗口标题 > 标签。
/// 目的是让常见情况（浏览器里一个站点一条记录）自动命中，拿不准时把决定权交给选择框。
enum PasswordMatcher {
    /// 归一化域名：小写、去 www.、去结尾点
    static func host(of raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let host = URL(string: withScheme)?.host?.lowercased() else { return nil }
        var result = host
        if result.hasPrefix("www.") { result.removeFirst(4) }
        if result.hasSuffix(".") { result.removeLast() }
        return result.isEmpty ? nil : result
    }

    /// 条目与目标的匹配分；0 表示不相关（不进候选）
    static func score(_ entry: PasswordEntry, target: AutoTypeTarget) -> Int {
        var score = 0
        let title = target.windowTitle.lowercased()
        let entryHost = host(of: entry.url)
        let targetHost = target.browserURL?.host?.lowercased()

        if let entryHost, let targetHost {
            let normalizedTarget = targetHost.hasPrefix("www.") ? String(targetHost.dropFirst(4)) : targetHost
            if entryHost == normalizedTarget {
                score += 100
            } else if normalizedTarget.hasSuffix("." + entryHost) {
                score += 80          // 子域名：mail.github.com ↔ github.com
            } else if entryHost.hasSuffix("." + normalizedTarget) {
                score += 70          // 反过来：记录里填的是子域名
            } else if entry.url.lowercased().contains(normalizedTarget) {
                score += 25
            }

            // 路径越接近越优先（只加一点，够区分同域名下的多个账号）
            if let entryURL = URL(string: entry.url.contains("://") ? entry.url : "https://\(entry.url)"),
               let targetPath = target.browserURL?.path,
               !entryURL.path.isEmpty, entryURL.path != "/", targetPath.hasPrefix(entryURL.path) {
                score += 15
            }
        }

        let entryTitle = entry.title.lowercased()
        if !entryTitle.isEmpty, !title.isEmpty {
            if title.contains(entryTitle) {
                score += 60
            } else {
                // 标题词重叠：窗口标题通常长得多（「Inbox - mail@example.com - Gmail」）
                let words = entryTitle.split(whereSeparator: { " -_/|()[]{}·.,".contains($0) }).filter { $0.count > 2 }
                if !words.isEmpty {
                    let hits = words.filter { title.contains($0) }.count
                    let ratio = Double(hits) / Double(words.count)
                    if ratio >= 0.6 { score += 40 } else if ratio > 0 { score += 20 }
                }
            }
        }

        // 域名主体出现在窗口标题里（「GitHub - Pull requests」）：记录没填 URL 时的兜底
        if score == 0, let entryHost {
            let stem = entryHost.split(separator: ".").first.map(String.init) ?? entryHost
            if stem.count > 2, title.contains(stem) { score += 35 }
        }

        for tag in entry.tags {
            let lower = tag.lowercased()
            guard !lower.isEmpty else { continue }
            if title.contains(lower) || (targetHost?.contains(lower) ?? false) {
                score += 25
                break
            }
        }
        return score
    }

    /// 按分数降序排列的候选（只保留命中项）
    static func candidates(_ entries: [PasswordEntry], target: AutoTypeTarget) -> [PasswordEntry] {
        entries
            .map { ($0, score($0, target: target)) }
            .filter { $0.1 > 0 }
            .sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                return lhs.0.title.localizedStandardCompare(rhs.0.title) == .orderedAscending
            }
            .map(\.0)
    }
}

/// 自动输入序列的一个动作
enum AutoTypeEvent: Equatable {
    case text(String)
    case key(CGKeyCode)
    case clearField
    case delay(Int)     // 毫秒
}

/// 序列解析与执行。
///
/// 默认序列带前置清空和几个小延迟：先等焦点稳定、清掉输入框里的旧内容，
/// 再逐段输入。直接连打字符在网页表单里常丢第一个字符或触发自动补全。
/// 占位符：{USERNAME} {PASSWORD} {TITLE} {URL} {NOTES} {TAGS} {GROUP}
/// 按键：{TAB} {ENTER} {SPACE} {BACKSPACE} {ESC} {CLEAR} {DELAY 200}
/// 其它内容按原样输入（字面的花括号用 {{ }} 转义）。
enum AutoTypeSequence {
    static let standard = "{DELAY 100}{CLEAR}{USERNAME}{DELAY 100}{TAB}{DELAY 100}{PASSWORD}{ENTER}"

    /// 设置页里的可复制示例
    static let presets: [(name: String, sequence: String)] = [
        ("浏览器登录（默认）", standard),
        ("不带延迟", "{USERNAME}{TAB}{PASSWORD}{ENTER}"),
        ("只要密码", "{PASSWORD}"),
        ("账号密码分两行", "{USERNAME}{ENTER}{PASSWORD}{ENTER}"),
    ]

    static func events(_ raw: String, entry: PasswordEntry, groupName: String) -> [AutoTypeEvent] {
        var result: [AutoTypeEvent] = []
        var buffer = ""
        func flushText() {
            guard !buffer.isEmpty else { return }
            result.append(.text(buffer))
            buffer = ""
        }

        var index = raw.startIndex
        while index < raw.endIndex {
            let char = raw[index]
            if char == "{" {
                let next = raw.index(after: index)
                guard next < raw.endIndex else {
                    buffer.append(char)
                    index = next
                    continue
                }
                if raw[next] == "{" {
                    buffer.append("{")
                    index = raw.index(after: next)
                    continue
                }
                guard let close = raw[next...].firstIndex(of: "}") else {
                    buffer.append(char)
                    index = next
                    continue
                }
                let name = String(raw[next..<close])
                index = raw.index(after: close)
                if let event = resolve(name, entry: entry, groupName: groupName) {
                    flushText()
                    result.append(event)
                } else {
                    // 未知占位符原样输出，方便用户看出写错了
                    buffer += "{" + name + "}"
                }
                continue
            }
            if char == "}" {
                let next = raw.index(after: index)
                if next < raw.endIndex, raw[next] == "}" {
                    buffer.append("}")
                    index = raw.index(after: next)
                    continue
                }
            }
            buffer.append(char)
            index = raw.index(after: index)
        }
        flushText()
        return result
    }

    private static func resolve(_ raw: String, entry: PasswordEntry, groupName: String) -> AutoTypeEvent? {
        let name = raw.trimmingCharacters(in: .whitespaces).uppercased()

        if name == "DELAY" || name.hasPrefix("DELAY ") || name.hasPrefix("DELAY:") {
            let value = Int(raw.split(whereSeparator: { " :".contains($0) }).last ?? "") ?? 100
            return .delay(max(0, min(value, 5000)))
        }
        if name == "CLEAR" || name == "SELECTALL" { return .clearField }
        if name == "USERNAME" || name == "USER" || name == "NAME" { return .text(entry.username) }
        if name == "PASSWORD" || name == "PASS" { return .text(entry.secret) }
        if name == "TITLE" { return .text(entry.title) }
        if name == "URL" { return .text(entry.url) }
        if name == "NOTES" { return .text(entry.notes) }
        if name == "TAGS" { return .text(entry.tags.joined(separator: ", ")) }
        if name == "GROUP" { return .text(groupName) }
        if name == "TAB" { return .key(CGKeyCode(kVK_Tab)) }
        if name == "ENTER" || name == "RETURN" { return .key(CGKeyCode(kVK_Return)) }
        if name == "SPACE" { return .key(CGKeyCode(kVK_Space)) }
        if name == "BACKSPACE" { return .key(CGKeyCode(kVK_Delete)) }
        if name == "ESC" || name == "ESCAPE" { return .key(CGKeyCode(kVK_Escape)) }
        return nil
    }
}

/// 真正把事件打出去。
///
/// 文本走 CGEvent 的 unicode 通道（不受输入法影响），特殊键走虚拟键码；
/// 每一步之间留一点间隔，避免有些页面（React 受控输入框）丢字。
@MainActor
enum AutoTypeRunner {
    private static let log = Logger(subsystem: "com.mymy.macq", category: "autotype")
    /// 相邻两次按键之间的间隔（毫秒）
    static let stepDelay = 14

    static func run(events: [AutoTypeEvent], targetPID: pid_t) {
        guard SystemPermissions.trusted else {
            log.error("缺少辅助功能权限，自动输入无法进行")
            return
        }
        post(events, index: 0)
    }

    private static func post(_ events: [AutoTypeEvent], index: Int) {
        guard index < events.count else {
            log.info("自动输入完成，共 \(events.count) 个事件")
            return
        }
        var wait = stepDelay
        switch events[index] {
        case .delay(let ms):
            wait = max(0, ms)
        case .key(let code):
            sendKey(code)
        case .clearField:
            sendSelectAll()
            sendKey(CGKeyCode(kVK_Delete))
        case .text(let text):
            sendText(text)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(wait)) {
            MainActor.assumeIsolated { post(events, index: index + 1) }
        }
    }

    private static func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0
        // 分段：单个事件里塞太多 UTF-16 单元会被部分输入框截断
        let units = Array(text.utf16)
        var offset = 0
        while offset < units.count {
            var chunk = Array(units[offset..<min(offset + 12, units.count)])
            offset += chunk.count
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { continue }
            down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
            down.post(tap: .cghidEventTap)
            up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
            up.post(tap: .cghidEventTap)
        }
    }

    private static func sendKey(_ code: CGKeyCode) {
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    /// ⌘A：清空输入框前先全选
    private static func sendSelectAll() {
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_A), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_A), keyDown: false) else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}
