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
    /// 唤起前的焦点窗口（AXUIElement），收起浮层后用来把 Key Window 精确推回原窗口
    var focusedWindow: AXUIElement? = nil
}

/// 读取前台 app 的上下文。
///
/// - 窗口标题：辅助功能（AX）取 kAXFocusedWindow 的 kAXTitle，不需要额外权限
/// - 浏览器 URL：AppleScript 问一次，首次会弹「自动化」授权；失败就只用标题匹配
@MainActor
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

    /// Safari 系的 AppleScript 属性名是 current tab，Chromium/Arc 系是 active tab。
    private static let safariBundleIDs: Set<String> = [
        "com.apple.Safari",
        "com.apple.SafariTechnologyPreview",
    ]

    static func current() -> AutoTypeTarget? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        // 最前台是我们自己：说明浮层还没收起，别把自己当目标
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let pid = app.processIdentifier
        let bundleID = app.bundleIdentifier
        let axWindow = focusedWindow(of: pid)
        return AutoTypeTarget(
            appName: app.localizedName ?? "",
            bundleID: bundleID,
            windowTitle: axWindow.map(windowTitle(of:)) ?? "",
            browserURL: bundleID.flatMap(browserURL(bundleID:)),
            pid: pid,
            focusedWindow: axWindow
        )
    }

    /// 焦点窗口的 AX 句柄（AX 未授权时返回 nil）
    static func focusedWindow(of pid: pid_t) -> AXUIElement? {
        guard SystemPermissions.trusted else { return nil }
        let app = AXUIElementCreateApplication(pid)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window else { return nil }
        return (window as! AXUIElement)
    }

    private static func mainWindow(of pid: pid_t) -> AXUIElement? {
        guard SystemPermissions.trusted else { return nil }
        let app = AXUIElementCreateApplication(pid)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString, &window) == .success,
              let window else { return nil }
        return (window as! AXUIElement)
    }

    /// 焦点窗口的标题（AX 未授权时返回空串，后续只靠 URL / 标签匹配）
    static func windowTitle(of pid: pid_t) -> String {
        guard let window = focusedWindow(of: pid) else { return "" }
        return windowTitle(of: window)
    }

    private static func windowTitle(of window: AXUIElement) -> String {
        var title: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &title) == .success,
              let text = title as? String else { return "" }
        return text
    }

    /// 系统当前真正持有键盘焦点的应用 PID（通过系统级 AX 查询）。
    /// 当 `.nonactivatingPanel` 抢走 Key Window 时，`frontmostApplication` 仍指向原 app，
    /// 但这里能看出来键盘焦点还留在浮层所属进程上。
    static func focusedApplicationPID() -> pid_t? {
        guard SystemPermissions.trusted else { return nil }
        let systemWide = AXUIElementCreateSystemWide()
        var focusedApp: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &focusedApp) == .success,
              let focusedApp else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(focusedApp as! AXUIElement, &pid) == .success, pid > 0 else { return nil }
        return pid
    }

    /// 判定目标窗口是否已经真正拿回焦点：
    /// 前台进程必须是 targetPID；若系统级 AX 聚焦进程可读，也必须回到 targetPID（绝不能仍停在 ownPID）。
    static func isFocusRestored(targetPID: pid_t,
                                frontmostPID: pid_t?,
                                axFocusedPID: pid_t?,
                                ownPID: pid_t) -> Bool {
        guard frontmostPID == targetPID else { return false }
        if let axFocusedPID {
            guard axFocusedPID != ownPID, axFocusedPID == targetPID else { return false }
        }
        return true
    }

    /// 显式把激活权与 Key Window 交还给目标 app 及其原窗口。
    /// 即使非激活面板未改变 `NSApp.isActive`，也应显式 yieldActivation + activate + AX 推前。
    static func restoreFocus(to target: AutoTypeTarget) {
        guard let app = NSRunningApplication(processIdentifier: target.pid) else { return }
        if #available(macOS 14.0, *) {
            NSApp.yieldActivation(to: app)
            app.activate()
        } else {
            app.activate(options: .activateIgnoringOtherApps)
        }

        guard SystemPermissions.trusted else { return }
        let axApp = AXUIElementCreateApplication(target.pid)
        AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        if let axWindow = target.focusedWindow ?? focusedWindow(of: target.pid) ?? mainWindow(of: target.pid) {
            AXUIElementSetAttributeValue(axWindow, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString)
        }
    }

    /// 生成读取当前标签页 URL 的 AppleScript（便于测试校验 Safari 与 Chromium 语法差异）。
    static func browserURLScript(bundleID: String) -> String? {
        guard let appName = browsers[bundleID] else { return nil }
        let tabExpr = safariBundleIDs.contains(bundleID) ? "current tab" : "active tab"
        return """
        with timeout of 1 seconds
            tell application "\(appName)"
                if (count of windows) = 0 then return ""
                return URL of \(tabExpr) of front window
            end tell
        end timeout
        """
    }

    /// 当前标签页 URL（非浏览器 / 未授权 / 脚本失败 → nil）。
    /// 不按 bundleID 缓存：用户 1~2 秒内切标签页再按热键时，缓存会把上一站点的密码填进新站点。
    static func browserURL(bundleID: String) -> URL? {
        guard let script = browserURLScript(bundleID: bundleID) else { return nil }
        var error: NSDictionary?
        guard let result = NSAppleScript(source: script)?.executeAndReturnError(&error) else {
            // 用户拒绝自动化授权时 AppleScript 会一直失败：只记 debug，不打扰
            if let error { log.debug("读取浏览器 URL 失败：\(error.description, privacy: .public)") }
            return nil
        }
        let text = result.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty, let url = URL(string: text) else {
            return nil
        }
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

    /// 过于宽泛的常见词不单独作为域名/标题兜底命中条件，避免无关登录页误触发唯一命中。
    private static let genericTokens: Set<String> = [
        "login", "signin", "sign", "auth", "oauth", "sso", "account", "accounts",
        "mail", "email", "portal", "admin", "app", "web", "api", "www",
        "home", "index", "user", "pass", "password", "secure", "console",
        "dashboard", "panel", "com", "net", "org", "cn", "gov", "edu",
    ]

    /// 从归一化域名里抽出最有辨识度的主体段（如 login.company.com → company，避免拿 "login" 乱命中）。
    private static func domainStem(of host: String) -> String? {
        let parts = host.split(separator: ".").map(String.init)
        guard !parts.isEmpty else { return nil }
        let candidates = parts.count >= 2 ? Array(parts.dropLast()) : parts
        return candidates.reversed().first { $0.count > 2 && !genericTokens.contains($0) }
    }

    /// 条目与目标的匹配分；0 表示不相关（不进候选）
    static func score(_ entry: PasswordEntry, target: AutoTypeTarget) -> Int {
        var score = 0
        let title = target.windowTitle.lowercased()
        let trimmedURL = entry.url.trimmingCharacters(in: .whitespacesAndNewlines)
        let entryHost = host(of: trimmedURL)
        let targetHost = target.browserURL?.host?.lowercased()

        if let entryHost, let targetHost {
            let normalizedTarget = targetHost.hasPrefix("www.") ? String(targetHost.dropFirst(4)) : targetHost
            let domainMatched: Bool
            if entryHost == normalizedTarget {
                score += 100
                domainMatched = true
            } else if normalizedTarget.hasSuffix("." + entryHost) {
                score += 80          // 子域名：mail.github.com ↔ github.com
                domainMatched = true
            } else if entryHost.hasSuffix("." + normalizedTarget) {
                score += 70          // 反过来：记录里填的是子域名
                domainMatched = true
            } else {
                domainMatched = false
            }

            // 仅在域名已匹配时按路径边界微调加分（避免 /admin 误配 /admin-help）
            if domainMatched,
               let entryURL = URL(string: trimmedURL.contains("://") ? trimmedURL : "https://\(trimmedURL)"),
               let targetPath = target.browserURL?.path,
               !entryURL.path.isEmpty, entryURL.path != "/" {
                let ep = entryURL.path
                if targetPath == ep
                    || (ep.hasSuffix("/") && targetPath.hasPrefix(ep))
                    || targetPath.hasPrefix(ep + "/") {
                    score += 15
                }
            }
        }

        let entryTitle = entry.title.lowercased()
        if !entryTitle.isEmpty, !title.isEmpty {
            if title.contains(entryTitle) {
                score += 60
            } else {
                // 标题词重叠：过滤通用泛词，防止「My Login」在任意登录页乱命中
                let words = entryTitle
                    .split(whereSeparator: { " -_/|()[]{}·.,".contains($0) })
                    .map(String.init)
                    .filter { $0.count > 2 && !genericTokens.contains($0) }
                if !words.isEmpty {
                    let hits = words.filter { title.contains($0) }.count
                    let ratio = Double(hits) / Double(words.count)
                    if ratio >= 0.6 { score += 40 } else if ratio > 0 { score += 20 }
                }
            }
        }

        // 域名主体出现在窗口标题里（「GitHub - Pull requests」）：没读到浏览器 URL 时的兜底
        if score == 0, let entryHost, let stem = domainStem(of: entryHost), title.contains(stem) {
            score += 35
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
                // 匹配分优先（别把不相关的排到前面），同分时最近用过的靠前
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                let left = lhs.0.lastUsedAt ?? .distantPast
                let right = rhs.0.lastUsedAt ?? .distantPast
                if left != right { return left > right }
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

    /// 序列来源：决定实际用哪一条
    enum Source: String {
        case entry       // 记录自己写的
        case group       // 所在分组设置的
        case global      // 全局默认

        var label: String {
            switch self {
            case .entry: return AppLanguage.localized("记录")
            case .group: return AppLanguage.localized("分组")
            case .global: return AppLanguage.localized("默认")
            }
        }
    }

    /// 用到的序列解析结果
    struct Resolution {
        var sequence: String
        var source: Source
        /// 命中的序列库条目名字（内置默认序列也算）
        var profileName: String?
    }

    /// 优先级：条目选的序列 > 分组选的序列 > 内置默认序列。
    /// 内置序列被删掉或库是空的时，回落到 fallback（工具设置里的文本）。
    static func resolve(entry: PasswordEntry,
                        group: PasswordGroup?,
                        sequences: [AutoTypeProfile],
                        fallback: String) -> Resolution {
        func profile(_ id: UUID?) -> AutoTypeProfile? {
            guard let id else { return nil }
            return sequences.first { $0.id == id }
        }
        if let own = profile(entry.sequenceID) {
            return Resolution(sequence: own.sequence, source: .entry, profileName: own.name)
        }
        if let inherited = profile(group?.sequenceID) {
            return Resolution(sequence: inherited.sequence, source: .group, profileName: inherited.name)
        }
        if let builtin = sequences.first(where: { $0.isBuiltin }) {
            return Resolution(sequence: builtin.sequence, source: .global, profileName: builtin.name)
        }
        return Resolution(sequence: fallback, source: .global, profileName: nil)
    }

    /// 把事件列表翻译成人类可读的步骤，用来在界面上预览「这条序列到底会做什么」。
    /// 排查自动输入问题时先看这个：用户名是空、占位符拼错、TAB 次数不对都能直接看出来。
    static func describe(_ events: [AutoTypeEvent]) -> [String] {
        events.map { event in
            switch event {
            case .text(let text):
                return text.isEmpty ? AppLanguage.localized("（空值）") : text
            case .clearField:
                return AppLanguage.localized("清空输入框")
            case .delay(let ms):
                return String(format: AppLanguage.localized("等待 %@ ms"), "\(ms)")
            case .key(let code):
                return keyName(code)
            }
        }
    }

    private static func keyName(_ code: CGKeyCode) -> String {
        switch Int(code) {
        case kVK_Tab: return "TAB"
        case kVK_Return: return "ENTER"
        case kVK_Space: return "SPACE"
        case kVK_Delete: return "BACKSPACE"
        case kVK_Escape: return "ESC"
        case kVK_ANSI_A: return "⌘A"
        default: return "键码 \(code)"
        }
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
    /// 相邻两次按键之间的间隔（毫秒）。
    /// 14ms 对原生控件够用，但 Vue / Element-UI 这类受控表单在连打 {TAB} 时会丢跳转，
    /// 提到 30ms：肉眼仍是瞬间完成，跳转稳定性明显更好。
    static let stepDelay = 30
    /// 相邻两个字符之间的间隔（毫秒）。短一点无妨，只要不一次性塞多个字符。
    static let characterDelay = 15

    /// 当前这一次输入的序号。自增一次 = 让还在排队（含等待前台回位）的后续事件全部作废。
    private static var runSerial = 0
    /// 当前这次自动输入结束（完成 / 中止 / 超时 / 取消）后的收尾回调，至多执行一次。
    private static var activeOnFinish: (() -> Void)?

    /// 预占一个新序号（用于 waitThenType 阶段，这样锁定或新热键 cancel() 能中止尚未开打的等待）
    static func prepare(onFinish: (() -> Void)? = nil) -> Int {
        finishActiveRun()
        runSerial += 1
        activeOnFinish = onFinish
        return runSerial
    }

    static func isValid(_ serial: Int) -> Bool {
        serial == runSerial
    }

    /// 等待焦点超时放弃时调用，确保收尾回调仍被触发
    static func finish(serial: Int) {
        guard serial == runSerial else { return }
        finishActiveRun()
    }

    private static func finishActiveRun() {
        let callback = activeOnFinish
        activeOnFinish = nil
        callback?()
    }

    static func run(events: [AutoTypeEvent], targetPID: pid_t, serial: Int? = nil) {
        guard SystemPermissions.trusted else {
            log.error("缺少辅助功能权限，自动输入无法进行")
            if let serial { finish(serial: serial) }
            return
        }
        let activeSerial: Int
        if let serial {
            guard serial == runSerial else { return }
            activeSerial = serial
        } else {
            finishActiveRun()
            runSerial += 1
            activeSerial = runSerial
        }
        resetModifiers()
        post(expandText(events), index: 0, serial: activeSerial, targetPID: targetPID)
    }

    /// 中止正在进行的自动输入（锁定、关浮层时调用）。
    /// 事件是排队在主队列里的，不主动作废会继续往目标窗口里敲。
    static func cancel() {
        runSerial += 1
        finishActiveRun()
        log.info("自动输入已取消")
    }

    /// 让上层能记一条失败原因（目前只进系统日志）
    static func logFailure(_ message: String) {
        log.error("\(message, privacy: .public)")
    }

    /// 把一段文本拆成「一个字符一个事件」。
    /// 只在真正发送时拆，界面预览仍然看到完整的用户名/密码，不会被拆成一堆单字。
    private static func expandText(_ events: [AutoTypeEvent]) -> [AutoTypeEvent] {
        events.flatMap { event -> [AutoTypeEvent] in
            guard case .text(let text) = event else { return [event] }
            return text.map { char -> AutoTypeEvent in
                if char == "\n" || char == "\r" || char == "\r\n" {
                    return .key(CGKeyCode(kVK_Return))
                }
                return .text(String(char))
            }
        }
    }

    private static func post(_ events: [AutoTypeEvent], index: Int, serial: Int, targetPID: pid_t) {
        guard serial == runSerial else { return }
        guard index < events.count else {
            log.info("自动输入完成，共 \(events.count) 个事件")
            finishActiveRun()
            return
        }
        // 每一步发送前核对前台进程仍是目标 app：中途弹通知或切窗口立刻中止，防止把密码打进别的窗口。
        if let front = NSWorkspace.shared.frontmostApplication?.processIdentifier, front != targetPID {
            log.error("前台应用已从 pid \(targetPID, privacy: .public) 切到 \(front, privacy: .public)，中止自动输入")
            finishActiveRun()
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
            sendCharacter(text)
            // 字符间隔比按键短：肉眼都是瞬间，但不要占着主线程睡
            wait = characterDelay
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(wait)) {
            MainActor.assumeIsolated { post(events, index: index + 1, serial: serial, targetPID: targetPID) }
        }
    }

    /// 发送单个字符，走 CGEvent 的 unicode 通道。
    ///
    /// 为什么不用剪贴板 + ⌘V：那条路必须按 ⌘，而 ⌘ 会残留在系统修饰键状态里，
    /// 紧接着的 {TAB} 就被浏览器当成 ⌘+TAB（快捷键），光标卡在原来的输入框里不出来。
    /// 实测过：粘贴方案 IP 能进去、TAB 一个都不跳。逐字符注入完全不碰修饰键。
    ///
    /// 一次只发一个字符（而不是整段塞进一个事件）：Vue / Naive-UI 这类受控输入框
    /// 在一次性塞多个字符时只认最后一个，表现为「IP 输入不完整」。
    ///
    /// 这里不再自己 sleep 等间隔：以前每字符 Thread.sleep(15ms) 是同步阻塞主线程的，
    /// 20 位密码就卡住界面 300ms。间隔改由 post 的 asyncAfter 控制。
    private static func sendCharacter(_ char: String) {
        guard !char.isEmpty else { return }
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0
        // 用 Character 拆过的字符串，代理对（emoji）是完整的，不会拆成两个乱码
        var units = Array(char.utf16)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { return }
        down.flags = []
        up.flags = []
        down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
        down.post(tap: .cghidEventTap)
        up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
        up.post(tap: .cghidEventTap)
    }

    private static func sendKey(_ code: CGKeyCode) {
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return }
        // 显式清空修饰键：任何残留的 ⌘/⌥/⇧ 都会把 {TAB} 变成快捷键
        down.flags = []
        up.flags = []
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    /// 发送修饰键状态变化（flagsChanged）。
    ///
    /// 这是修「{TAB} 不跳出输入框」的关键：只在 keyDown/keyUp 上设 .flags，
    /// 系统层面的 ⌘ 状态并不会被置位或复位，于是发完 ⌘V 之后系统一直认为 ⌘ 还按着，
    /// 后面的 {TAB} 被浏览器当成 ⌘+TAB（快捷键）而不是焦点切换，光标就卡在原地。
    private static func sendFlagsChanged(_ keyCode: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true) else { return }
        event.type = .flagsChanged
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    /// 按下 ⌘ 的同时敲一个键，然后松开 ⌘——三步都要发，缺一步修饰键就残留在系统里
    private static func sendCommandKey(_ code: CGKeyCode) {
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0
        sendFlagsChanged(CGKeyCode(kVK_Command), flags: .maskCommand)
        Thread.sleep(forTimeInterval: 0.012)
        if let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
           let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) {
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
        Thread.sleep(forTimeInterval: 0.012)
        sendFlagsChanged(CGKeyCode(kVK_Command), flags: [])
    }

    /// 开跑前清掉可能残留的左右修饰键状态（上次注入被中断或松手较慢会留下按住的 ⌘/⌥/⇧/⌃）
    static func resetModifiers() {
        let codes = [
            kVK_Command, kVK_RightCommand,
            kVK_Shift, kVK_RightShift,
            kVK_Option, kVK_RightOption,
            kVK_Control, kVK_RightControl,
        ]
        for code in codes {
            sendFlagsChanged(CGKeyCode(code), flags: [])
        }
        Thread.sleep(forTimeInterval: 0.02)
    }

    /// ⌘A：清空输入框前先全选
    private static func sendSelectAll() {
        sendCommandKey(CGKeyCode(kVK_ANSI_A))
    }
}
