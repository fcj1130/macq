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
            if !biometricEnabled { VaultKeychain.remove() }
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
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.store.flush()
                VaultKeychain.remove()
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
            if store.isUnlocked { store.lock() }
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
            try store.unlockWithCachedKey()
            noteActivity()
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
        _ = VaultKeychain.store(key.withUnsafeBytes { Data($0) })
    }

    // MARK: - 锁定

    func noteActivity() {
        lastActivity = Date()
    }

    private func startIdleTimer() {
        idleTimer?.invalidate()
        guard enabled, autoLockMinutes > 0 else {
            idleTimer = nil
            return
        }
        idleTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.store.isUnlocked else { return }
                let idle = Date().timeIntervalSince(self.lastActivity)
                guard idle >= Double(self.autoLockMinutes) * 60 else { return }
                self.logger.info("闲置 \(Int(idle), privacy: .public)s，自动锁定")
                self.store.lock()
            }
        }
    }

    // MARK: - 热键 → 自动输入

    private func fire() {
        guard enabled, !recorder.isRecording else { return }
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

    /// 把某条记录打进当前前台 app
    func type(_ entry: PasswordEntry) {
        let sequence = entry.autoType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? defaultSequence : entry.autoType
        let groupName = store.path(of: entry.groupID)
        let events = AutoTypeSequence.events(sequence, entry: entry, groupName: groupName)
        let target = pendingTarget ?? AutoTypeTargetReader.current()
        noteActivity()
        hidePicker()
        guard let pid = target?.pid else {
            // 没有目标（热键按下时最前面是我们自己）：只把内容复制到剪贴板，避免打到错误窗口
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(entry.secret, forType: .string)
            logger.info("没有可输入的窗口，已复制到剪贴板")
            return
        }
        logger.info("自动输入到 pid \(pid, privacy: .public)，序列=\(sequence, privacy: .public)")
        Self.waitThenType(events: events, targetPID: pid, attempts: 20)
    }

    /// 等目标 app 真的回到最前台再敲键（浮层收起、焦点回位之间有几十毫秒）
    private static func waitThenType(events: [AutoTypeEvent], targetPID: pid_t, attempts: Int) {
        let own = ProcessInfo.processInfo.processIdentifier
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if front != targetPID, attempts > 0 {
            if let app = NSRunningApplication(processIdentifier: targetPID), front == own {
                app.activate()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                waitThenType(events: events, targetPID: targetPID, attempts: attempts - 1)
            }
            return
        }
        AutoTypeRunner.run(events: events, targetPID: targetPID)
    }

    /// 从选择框里选了一条
    func choose(_ entry: PasswordEntry) {
        pendingCandidates = []
        type(entry)
    }

    // MARK: - 浮层

    func showPicker(phase: PasswordPickerWindow.Phase) {
        if picker == nil {
            let window = PasswordPickerWindow(tool: self)
            window.onFocusLost = { [weak self] in self?.hidePicker() }
            picker = window
        }
        picker?.show(phase: phase)
    }

    func hidePicker() { picker?.hide() }

    var isPickerVisible: Bool { picker?.isVisible ?? false }

    // MARK: - 主界面用的入口

    /// 建库：成功后按设置决定是否把派生密钥交给钥匙串（Touch ID 用）
    func createVault(master: String) throws {
        let key = try store.createVault(master: master)
        rememberKeyForBiometrics(key)
        noteActivity()
        startIdleTimer()
    }

    /// 主密码解锁（主界面与浮层共用）
    func unlock(master: String) throws {
        let key = try store.unlock(master: master)
        rememberKeyForBiometrics(key)
        noteActivity()
        startIdleTimer()
    }

    func changeMaster(from old: String, to new: String) throws {
        try store.changeMaster(from: old, to: new)
        noteActivity()
    }

    /// 浮层里的「解锁」按钮 / 回车
    func pickerSubmit() { picker?.submitMaster() }

    /// 浮层里的 Touch ID 按钮
    func pickerUnlockWithBiometrics() { picker?.unlockWithBiometrics() }
}
