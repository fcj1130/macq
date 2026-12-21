import AppKit
import Carbon.HIToolbox
import CryptoKit
import LocalAuthentication
import Observation
import OSLog

/// 魔法密码：本地加密的密码库 + 全局热键自动输入。
///
/// 安全模型：
/// - 磁盘上只有 AES-GCM 密文，密钥由主密码经 PBKDF2 派生，主密码不落盘
/// - 锁定后内存里清空所有记录
/// - Touch ID 只在钥匙串里缓存「派生后的密钥」，且限本机、关掉即删
@MainActor
@Observable
final class MagicPassword: ToggleableTool, PermissionReporting {
    static let shared = MagicPassword()

    /// 默认唤起组合键 ⌥⌘P（P for Password）
    static let defaultTrigger: HotKeyTrigger = .combo(
        KeyCombo(keyCode: UInt32(kVK_ANSI_P),
                 carbonModifiers: UInt32(optionKey | cmdKey),
                 display: "⌥⌘P")
    )

    /// 自动锁定可选项（分钟，0 = 不自动锁）
    static let lockPresets = [1, 3, 5, 15, 30, 0]

    var enabled: Bool {
        didSet {
            settings.set(enabled, "enabled")
            sync()
        }
    }

    var trigger: HotKeyTrigger {
        didSet {
            saveTrigger()
            registerHotKey()
        }
    }

    /// 没有单独指定序列的记录都用这一条
    var defaultSequence: String {
        didSet { settings.set(defaultSequence, "defaultSequence") }
    }

    /// 最后一次操作后多久自动锁定；0 = 不自动锁
    var autoLockMinutes: Int {
        didSet {
            settings.set(autoLockMinutes, "autoLockMinutes")
            startIdleTimer()
        }
    }

    var biometricEnabled: Bool {
        didSet {
            settings.set(biometricEnabled, "biometric")
            if biometricEnabled {
                if let key = store.activeKey { rememberKeyForBiometrics(key) }
            } else {
                VaultKeychain.remove()
            }
        }
    }

    private(set) var triggerFailure: String?
    private(set) var trusted = SystemPermissions.trusted
    private(set) var listenAccess = SystemPermissions.listenAccess

    let store: PasswordStore
    let recorder = HotKeyRecorder()

    private static let schema = 1
    private let settings: ToolSettings
    private let hotKey = GlobalHotKey()
    private let doubleTap = ModifierDoubleTapMonitor()
    private let logger = Logger(subsystem: "com.mymy.macq", category: "magic-password")
    private(set) var picker: PasswordPickerWindow?
    private var idleTimer: Timer?
    private var lastActivity = Date()
    /// 全局输入监听：打字、点击、滚动都算「在用」，否则会被当成闲置锁定
    private var activityMonitor: Any?
    private var terminateObserver: NSObjectProtocol?

    /// 热键触发时记下的目标 app 与候选（选择框收起后还要用）
    private(set) var pendingTarget: AutoTypeTarget?
    private(set) var pendingCandidates: [PasswordEntry] = []

    /// 老版本存下来的默认序列（无延迟、无清空）：启动时升级成新默认。
    /// 只认这两个已知的旧默认值，用户自己改过的不动。
    private static let legacySequences: Set<String> = [
        "{USERNAME}{TAB}{PASSWORD}{ENTER}",
        "{CLEAR}{USERNAME}{TAB}{PASSWORD}{ENTER}",
    ]

    init(store: PasswordStore? = nil) {
        let store = store ?? PasswordStore()
        self.store = store

        let settings = ToolSettings(tool: "magicPassword", schema: Self.schema)
        settings.migrate([:])
        enabled = settings.bool("enabled", false)
        trigger = Self.loadTrigger(settings.data("trigger")) ?? Self.defaultTrigger
        defaultSequence = settings.string("defaultSequence", AutoTypeSequence.standard)
        autoLockMinutes = settings.int("autoLockMinutes", 5)
        biometricEnabled = settings.bool("biometric", true)
        self.settings = settings

        if Self.legacySequences.contains(defaultSequence) {
            defaultSequence = AutoTypeSequence.standard
            settings.set(defaultSequence, "defaultSequence")
        }

        hotKey.onFire = { [weak self] in self?.fire() }
        doubleTap.onFire = { [weak self] in self?.fire() }
        // queue: nil 保证退出前同步刷盘；保留受指纹保护的钥匙串缓存，重启应用后仍可直接 Touch ID 解锁。
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.store.flush()
            }
        }
        sync()
    }

    // MARK: - 开关与热键

    private func sync() {
        if enabled {
            registerHotKey()
            startIdleTimer()
        } else {
            hotKey.unregister()
            doubleTap.stop()
            idleTimer?.invalidate()
            idleTimer = nil
            if store.isUnlocked { lockVault() }
        }
        logger.info("同步开关 已启用=\(self.enabled, privacy: .public)")
    }

    private func registerHotKey() {
        refreshPermission()
        guard enabled else { return }
        hotKey.unregister()
        doubleTap.stop()

        switch trigger {
        case .combo(let combo):
            if hotKey.register(combo) {
                triggerFailure = nil
            } else {
                triggerFailure = AppLanguage.localized("这个组合被其它 app 占用了，换一个")
                logger.error("全局快捷键注册失败：\(combo.display, privacy: .public)")
            }
        case .doubleTap(let modifier):
            if doubleTap.start(modifier) {
                triggerFailure = nil
            } else {
                triggerFailure = SystemPermissions.failureHint
            }
        }
    }

    func resetTrigger() { trigger = Self.defaultTrigger }

    private func saveTrigger() {
        guard let data = try? JSONEncoder().encode(trigger) else { return }
        settings.set(data, "trigger")
    }

    private static func loadTrigger(_ data: Data?) -> HotKeyTrigger? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(HotKeyTrigger.self, from: data)
    }

    // MARK: - 权限

    func refreshPermission() {
        trusted = SystemPermissions.trusted
        listenAccess = SystemPermissions.listenAccess
    }

    func requestPermission() {
        SystemPermissions.request()
        refreshPermission()
        registerHotKey()
    }

    func openAccessibilitySettings() { SystemPermissions.openAccessibilitySettings() }
    func openInputMonitoringSettings() { SystemPermissions.openInputMonitoringSettings() }
    func relaunch() { SystemPermissions.relaunch() }

    var permissionHint: String {
        if !trusted {
            return AppLanguage.localized("自动输入需要「辅助功能」权限（读取窗口标题、把账号密码打进目标 app）：点「请求授权」→ 系统弹窗里打开设置 → 勾选 MacQ。")
        }
        return AppLanguage.localized("「辅助功能」已授权。若组合键仍注册失败，说明它被别的 app 占用了，换一个。")
    }

    var permissionDiagnostic: String {
        String(format: AppLanguage.localized("辅助功能=%@ · 自动输入=%@"), trusted ? AppLanguage.localized("已授权") : AppLanguage.localized("未授权"), trusted ? AppLanguage.localized("可用") : AppLanguage.localized("不可用"))
    }

    // MARK: - Touch ID

    /// 这台机器能不能用指纹（没有 Touch Bar / 外接键盘时返回 false）
    var biometricAvailable: Bool {
        var error: NSError?
        return LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
    }

    /// 指纹解锁：通过后直接用钥匙串里的密钥解密
    func unlockWithBiometrics() async -> Bool {
        guard biometricAvailable, VaultKeychain.hasKey else { return false }
        let context = LAContext()
        context.localizedReason = AppLanguage.localized("解锁魔法密码")
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                                                      localizedReason: context.localizedReason)
            guard ok else { return false }
            try store.unlockWithCachedKey(context: context)
            resetActivity()
            startIdleTimer()
            logger.info("Touch ID 解锁成功")
            return true
        } catch {
            logger.info("Touch ID 解锁失败：\(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// 主密码解锁成功后缓存密钥，供下次指纹解锁
    func rememberKeyForBiometrics(_ key: SymmetricKey) {
        guard biometricEnabled else { return }
        if !VaultKeychain.store(key.withUnsafeBytes { Data($0) }) {
            logger.error("指纹密钥写入钥匙串失败，Touch ID 解锁将不可用")
        }
    }

    // MARK: - 锁定

    func noteActivity() {
        // 鼠标移动事件很密集，1 秒内重复刷新没有意义
        let now = Date()
        guard now.timeIntervalSince(lastActivity) > 1 else { return }
        lastActivity = now
    }

    /// 监听本 app 内的一切输入。只盯着几个 API 调用是不够的：
    /// 用户可能在打字、拖滚动条、点列表，这些都不经过 noteActivity，会被误判成闲置。
    private func startActivityMonitor() {
        guard activityMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [
            .keyDown, .keyUp, .flagsChanged,
            .leftMouseDown, .rightMouseDown, .otherMouseDown,
            .leftMouseUp, .rightMouseUp, .otherMouseUp,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .mouseMoved, .scrollWheel, .gesture, .magnify, .rotate,
        ]
        activityMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.noteActivity()
            return event
        }
    }

    private func stopActivityMonitor() {
        if let activityMonitor {
            NSEvent.removeMonitor(activityMonitor)
            self.activityMonitor = nil
        }
    }

    private func startIdleTimer() {
        idleTimer?.invalidate()
        guard enabled, autoLockMinutes > 0 else {
            idleTimer = nil
            stopActivityMonitor()
            return
        }
        startActivityMonitor()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.store.isUnlocked else { return }
                let idle = Date().timeIntervalSince(self.lastActivity)
                guard idle >= Double(self.autoLockMinutes) * 60 else { return }
                self.logger.info("闲置 \(Int(idle), privacy: .public)s，自动锁定")
                self.lockVault()
            }
        }
    }

    // MARK: - 热键 → 自动输入

    private func fire() {
        guard enabled, !recorder.isRecording else { return }
        AutoTypeRunner.cancel()
        if isPickerVisible {
            dismissPicker()
            return
        }
        guard store.hasVault else {
            // 还没建库：把主界面叫出来让用户先设主密码
            AppShell.shared.showMainWindow()
            return
        }
        // 必须在浮层出现前取目标：浮层会抢走前台身份
        pendingTarget = AutoTypeTargetReader.current()
        if store.isUnlocked {
            beginMatch()
        } else {
            showPicker(phase: .unlock)
        }
    }

    /// 解锁后（或已解锁）跑匹配：唯一命中直接输入，否则弹选择框
    func beginMatch() {
        let target = pendingTarget
        let candidates = target.map { PasswordMatcher.candidates(store.entries, target: $0) } ?? []
        pendingCandidates = candidates
        if candidates.count == 1 {
            logger.info("唯一命中「\(candidates[0].title, privacy: .public)」，直接自动输入")
            type(candidates[0])
        } else {
            logger.info("候选 \(candidates.count) 条，弹出选择框")
            showPicker(phase: .choose)
        }
    }

    /// 复制密码到剪贴板：打上防剪贴板管理器记录的 Concealed/Transient 标记，不自动清空剪贴板。
    func copySecret(_ text: String) {
        guard !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        noteActivity()
    }

    /// 把某条记录打进当前前台 app；返回 true 表示走自动输入，false 表示无目标窗口已复制密码到剪贴板。
    @discardableResult
    func type(_ entry: PasswordEntry) -> Bool {
        // 优先级：条目自定义 > 分组 > 全局默认
        let resolved = AutoTypeSequence.resolve(
            entry: entry,
            group: store.group(entry.groupID),
            sequences: store.sequences,
            fallback: defaultSequence
        )
        let sequence = resolved.sequence
        let groupName = store.path(of: entry.groupID)
        let events = AutoTypeSequence.events(sequence, entry: entry, groupName: groupName)
        let target = pendingTarget ?? AutoTypeTargetReader.current()
        pendingTarget = nil
        pendingCandidates = []
        noteActivity()
        hidePicker()
        guard let target else {
            // 没有目标（热键按下时最前面是我们自己）：把密码复制到剪贴板，避免打到错误窗口
            copySecret(entry.secret)
            store.markUsed(entry.id)
            logger.info("没有可输入的窗口，已复制到剪贴板")
            return false
        }
        logger.info("自动输入到 pid \(target.pid, privacy: .public)，来源=\(resolved.source.rawValue, privacy: .public)，序列=\(sequence, privacy: .public)")
        store.markUsed(entry.id)
        // 主动把激活权和 Key Window 推回目标窗口，并留出短暂回位缓冲再校验开打；
        // 若 `.accessory` 模式下后台还有常驻浮窗（如开发者工具箱）导致 WindowServer 扣住焦点，
        // waitThenType 会兜底 hide 交权并在本次自动输入完成后静默恢复后台浮窗。
        AutoTypeTargetReader.restoreFocus(to: target)
        let serial = AutoTypeRunner.prepare {
            PasswordPickerWindow.restoreHiddenAppIfNeeded()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            Self.waitThenType(events: events, target: target, attempts: 20, serial: serial, didForceHide: false)
        }
        return true
    }

    /// 等目标 app 与窗口真正拿回键盘焦点再敲键（浮层收起、WindowServer 交还 Key Window 之间是异步的）
    private static func waitThenType(events: [AutoTypeEvent],
                                     target: AutoTypeTarget,
                                     attempts: Int,
                                     serial: Int,
                                     didForceHide: Bool) {
        guard AutoTypeRunner.isValid(serial) else { return }
        let own = ProcessInfo.processInfo.processIdentifier
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let axFocused = AutoTypeTargetReader.focusedApplicationPID()
        if !AutoTypeTargetReader.isFocusRestored(targetPID: target.pid,
                                                 frontmostPID: front,
                                                 axFocusedPID: axFocused,
                                                 ownPID: own) {
            // 等了一秒还没回来就别硬打了：这时候敲下去会打到错误窗口或全打空
            guard attempts > 0 else {
                AutoTypeRunner.logFailure("目标 pid \(target.pid) 没有拿回焦点（front=\(front ?? 0) axFocused=\(axFocused ?? 0)），已放弃自动输入")
                AutoTypeRunner.finish(serial: serial)
                return
            }
            var forcedHide = didForceHide
            // 第一级无闪烁交权后若系统焦点仍粘在 MacQ（典型场景：主窗口已关处于 .accessory，
            // 且后台开着开发者工具箱等常驻面板），兜底调 NSApp.hide(nil) 强制 WindowServer 放权，
            // 等整段自动输入结束后再静默 unhideWithoutActivation 恢复原位。
            if !forcedHide,
               NSApp.activationPolicy() == .accessory,
               (front == own || axFocused == own) {
                PasswordPickerWindow.forceHideAppToReleaseFocus(autoRestoreAfter: nil)
                forcedHide = true
            }
            // 仅在仍是我们自己占着前台/系统焦点，或前台已是目标但 Key Window 未回位时才补一次交权；
            // 若用户中途主动切到了别的 app，绝不强抢焦点。
            if front == own || front == target.pid || axFocused == own {
                AutoTypeTargetReader.restoreFocus(to: target)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                waitThenType(events: events, target: target, attempts: attempts - 1, serial: serial, didForceHide: forcedHide)
            }
            return
        }
        AutoTypeRunner.run(events: events, targetPID: target.pid, serial: serial)
    }

    /// 锁定 vault。自动输入是排队在主队列里逐条发的，不清掉会继续往目标窗口敲。
    func lockVault() {
        AutoTypeRunner.cancel()
        dismissPicker()
        store.lock()
    }

    /// 从选择框或主界面选了一条；返回值同 type(_:)
    @discardableResult
    func choose(_ entry: PasswordEntry) -> Bool {
        pendingCandidates = []
        return type(entry)
    }

    // MARK: - 浮层

    func showPicker(phase: PasswordPickerWindow.Phase) {
        if picker == nil {
            let window = PasswordPickerWindow(tool: self)
            window.onFocusLost = { [weak self] in self?.dismissPicker(restoreFocus: false) }
            window.onCancel = { [weak self] in self?.dismissPicker(restoreFocus: true) }
            picker = window
        }
        picker?.show(phase: phase)
    }

    func hidePicker() { picker?.hide() }

    /// 主动取消或失焦关闭浮层：一并清理 pendingTarget，防止之后在主窗口误打进陈旧目标。
    /// 主动取消（Esc / 再次按热键）时顺手把焦点交还给原外部目标窗口。
    func dismissPicker(restoreFocus: Bool = true) {
        let target = restoreFocus ? pendingTarget : nil
        pendingTarget = nil
        pendingCandidates = []
        picker?.hide(restoreFocus: restoreFocus)
        if let target {
            AutoTypeTargetReader.restoreFocus(to: target)
            if NSApp.activationPolicy() == .accessory {
                let own = ProcessInfo.processInfo.processIdentifier
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    guard AutoTypeTargetReader.focusedApplicationPID() == own else { return }
                    PasswordPickerWindow.forceHideAppToReleaseFocus(autoRestoreAfter: 0.25)
                    AutoTypeTargetReader.restoreFocus(to: target)
                }
            }
        }
    }

    var isPickerVisible: Bool { picker?.isVisible ?? false }

    // MARK: - 主界面用的入口

    /// 建库：成功后按设置决定是否把派生密钥交给钥匙串（Touch ID 用）
    func createVault(master: String) throws {
        let key = try store.createVault(master: master)
        rememberKeyForBiometrics(key)
        resetActivity()
        startIdleTimer()
    }

    /// 强制重置活动时间，绕过节流。解锁、切回前台这类「肯定算活动」的时刻用它。
    private func resetActivity() {
        lastActivity = Date()
    }

    /// 主密码解锁（主界面与浮层共用）
    func unlock(master: String) throws {
        let key = try store.unlock(master: master)
        rememberKeyForBiometrics(key)
        resetActivity()
        startIdleTimer()
    }

    func changeMaster(from old: String, to new: String) throws {
        let derived = try store.changeMaster(from: old, to: new)
        if biometricEnabled, store.isUnlocked {
            rememberKeyForBiometrics(derived)
        }
        noteActivity()
    }

    /// 浮层里的「解锁」按钮 / 回车
    func pickerSubmit() { picker?.submitMaster() }

    /// 浮层里的 Touch ID 按钮
    func pickerUnlockWithBiometrics() { picker?.unlockWithBiometrics() }
}
