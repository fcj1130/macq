import AppKit
import OSLog

/// 长按触发键（只支持修饰键：按住说话、松开结束，不会和普通输入冲突）
enum SpeechHoldKey: String, Codable, CaseIterable, Identifiable {
    case fn, option, command, control, shift

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .fn: "fn"
        case .option: "⌥"
        case .command: "⌘"
        case .control: "⌃"
        case .shift: "⇧"
        }
    }

    var title: String {
        switch self {
        case .fn: AppLanguage.localized("长按 fn")
        case .option: AppLanguage.localized("长按 ⌥")
        case .command: AppLanguage.localized("长按 ⌘")
        case .control: AppLanguage.localized("长按 ⌃")
        case .shift: AppLanguage.localized("长按 ⇧")
        }
    }

    static let trackedModifiers: CGEventFlags = [
        .maskSecondaryFn, .maskAlternate, .maskCommand, .maskControl, .maskShift,
    ]

    var flag: CGEventFlags {
        switch self {
        case .fn: .maskSecondaryFn
        case .option: .maskAlternate
        case .command: .maskCommand
        case .control: .maskControl
        case .shift: .maskShift
        }
    }

    func isDown(_ flags: CGEventFlags) -> Bool {
        flags.contains(flag)
    }
}

/// 「按住说话」的全局监听：.listenOnly，只观察修饰键与按键，不改写、不吞事件。
///
/// 修饰键不产生 keyDown，靠 flagsChanged 捕获按下/松开；同时监听 keyDown 排除组合键
/// （如 ⌘C / ⇧A），并延迟 holdDelay（默认 200ms）才正式触发，防止日常快捷键误弹录音。
@MainActor
final class SpeechHoldKeyMonitor {
    private nonisolated(unsafe) var tap: CFMachPort?
    private nonisolated(unsafe) var source: CFRunLoopSource?
    private var key: SpeechHoldKey?
    /// 目标修饰键物理上是否处于按下状态
    private var physicallyDown = false
    /// 是否已经越过防误触延迟、对外触发了 onPress
    private var active = false
    /// 本次按下期间是否被其它按键/其它修饰键污染（构成组合键），直到完全松手才复位
    private var tainted = false
    private var pendingWork: DispatchWorkItem?

    /// 防误触延迟（秒）：单点修饰键或组合键通常在 200ms 内结束或按下普通键
    var holdDelay: TimeInterval = 0.20

    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?

    private(set) var running = false
    private let log = Logger(subsystem: "com.mymy.macq", category: "SpeechHoldKey")

    deinit {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
    }

    @discardableResult
    func start(_ key: SpeechHoldKey) -> Bool {
        stop()
        self.key = key
        resetState()

        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
            | CGEventMask(1 << CGEventType.keyDown.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<SpeechHoldKeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
                // 忽略我们自己注入的事件（模拟 ⌘V / 回车），否则会自激
                if SynthesizedInput.isActive { return Unmanaged.passUnretained(event) }
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    MainActor.assumeIsolated { monitor.reenable() }
                    return Unmanaged.passUnretained(event)
                }
                if type == .keyDown {
                    MainActor.assumeIsolated { monitor.handleKeyDown() }
                } else if type == .flagsChanged {
                    let flags = event.flags
                    MainActor.assumeIsolated { monitor.handle(flags: flags) }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            log.error("建立键盘事件监听失败（缺权限？）")
            return false
        }

        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        running = true
        return true
    }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        source = nil
        key = nil
        running = false
        resetState()
    }

    /// 供探针在无事件 tap 权限时测试防误触状态机
    func configureForProbe(_ key: SpeechHoldKey, holdDelay: TimeInterval) {
        self.key = key
        self.holdDelay = holdDelay
        resetState()
    }

    private func resetState() {
        pendingWork?.cancel()
        pendingWork = nil
        physicallyDown = false
        active = false
        tainted = false
    }

    private func reenable() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: true)
        log.info("事件监听被系统暂停，已重新启用")
    }

    /// 按下任意普通键时：若目标修饰键还在等待防误触延迟，立刻取消（说明是 ⌘C / ⇧A 等组合键）
    func handleKeyDown() {
        guard physicallyDown, !active else { return }
        tainted = true
        pendingWork?.cancel()
        pendingWork = nil
    }

    /// 只关心目标键的按下/松开；按下其它修饰键或 200ms 内松手一律静默忽略。
    func handle(flags: CGEventFlags) {
        guard let key else { return }
        let down = key.isDown(flags)
        let otherModifiers = flags.intersection(SpeechHoldKey.trackedModifiers.subtracting(key.flag))
        let hasOtherModifiers = !otherModifiers.isEmpty

        if down {
            if hasOtherModifiers, !active {
                // 组合修饰键（如 ⌘⇧ / ⌥⌘）：标记污染并取消待触发
                physicallyDown = true
                tainted = true
                pendingWork?.cancel()
                pendingWork = nil
                return
            }
            guard !physicallyDown else { return }
            physicallyDown = true
            tainted = false
            scheduleActivation()
        } else {
            guard physicallyDown else { return }
            physicallyDown = false
            tainted = false
            pendingWork?.cancel()
            pendingWork = nil
            if active {
                active = false
                onRelease?()
            }
        }
    }

    private func scheduleActivation() {
        pendingWork?.cancel()
        if holdDelay <= 0 {
            guard physicallyDown, !tainted, !active else { return }
            active = true
            onPress?()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.physicallyDown, !self.tainted, !self.active else { return }
                self.pendingWork = nil
                self.active = true
                self.onPress?()
            }
        }
        pendingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay, execute: work)
    }
}
