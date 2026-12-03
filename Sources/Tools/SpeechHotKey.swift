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
        case .fn: "长按 fn"
        case .option: "长按 ⌥"
        case .command: "长按 ⌘"
        case .control: "长按 ⌃"
        case .shift: "长按 ⇧"
        }
    }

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

/// 「按住说话」的全局监听：.listenOnly，只观察修饰键，不改写、不吞事件。
///
/// 修饰键不产生 keyDown，只能靠 flagsChanged —— 需要辅助功能 + 输入监控权限。
@MainActor
final class SpeechHoldKeyMonitor {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var key: SpeechHoldKey?
    private var held = false

    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?

    private(set) var running = false
    private let log = Logger(subsystem: "com.mymy.macq", category: "SpeechHoldKey")

    @discardableResult
    func start(_ key: SpeechHoldKey) -> Bool {
        stop()
        self.key = key
        held = false

        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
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
                let flags = event.flags
                MainActor.assumeIsolated { monitor.handle(flags: flags) }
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
        held = false
    }

    private func reenable() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: true)
        log.info("事件监听被系统暂停，已重新启用")
    }

    /// 只关心目标键的按下/松开两个沿，中间状态忽略
    private func handle(flags: CGEventFlags) {
        guard let key else { return }
        let down = key.isDown(flags)
        guard down != held else { return }
        held = down
        if down {
            onPress?()
        } else {
            onRelease?()
        }
    }
}
