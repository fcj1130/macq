import AppKit
import SwiftUI

/// 按住说话时屏幕底部的小胶囊（对标 Talvio 的录音浮窗）。
///
/// 不抢焦点、不吃点击、所有空间都显示：borderless + nonactivatingPanel + ignoresMouseEvents。
@MainActor
@Observable
final class SpeechHudModel {
    enum Mode: Equatable {
        case hidden
        case listening
        case transcribing
        case done
        case failed(String)
    }

    var mode: Mode = .hidden
    /// 0...1 的实时音量，驱动波形条
    var level: Float = 0
    /// 流式识别出的实时文字（仅支持流式的模型有）
    var liveText = ""
}

@MainActor
final class SpeechHud {
    let model = SpeechHudModel()

    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    /// 距屏幕底部的高度（Talvio 也是 40pt）
    private let bottomInset: CGFloat = 40
    /// 窗口比胶囊宽：胶囊自己 hug 内容居中，多余的是透明留白（不吃点击）
    private let size = CGSize(width: 480, height: 56)

    func show(_ mode: SpeechHudModel.Mode, autoHideAfter delay: TimeInterval? = nil) {
        hideWork?.cancel()
        hideWork = nil
        model.mode = mode
        model.level = 0
        if mode != .listening { model.liveText = "" }
        present()

        if let delay {
            let work = DispatchWorkItem { [weak self] in self?.hide() }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    func level(_ value: Float) {
        model.level = value
    }

    func liveText(_ text: String) {
        model.liveText = text
    }

    func hide() {
        hideWork?.cancel()
        hideWork = nil
        model.mode = .hidden
        panel?.orderOut(nil)
    }

    private func present() {
        guard let screen = screenForHud() else { return }
        let panel = panel ?? makePanel()
        self.panel = panel
        panel.setFrame(frame(on: screen), display: true)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.ignoresMouseEvents = true
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = NSHostingView(
            rootView: SpeechHudView(model: model)
                .environment(\.locale, Locale(identifier: AppLanguage.stored.localeIdentifier))
        )
        return panel
    }

    /// 跟随鼠标所在屏幕，贴底部居中（合盖或无屏时安全返回 nil）
    private func screenForHud() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private func frame(on screen: NSScreen) -> NSRect {
        let visible = screen.visibleFrame
        return NSRect(
            x: visible.midX - size.width / 2,
            y: visible.minY + bottomInset,
            width: size.width,
            height: size.height
        )
    }
}

/// 胶囊本体：状态图标 + 波形/转轮 + 一行文案
struct SpeechHudView: View {
    let model: SpeechHudModel

    var body: some View {
        HStack(spacing: 9) {
            leading
            if !model.liveText.isEmpty, model.mode == .listening {
                Text(model.liveText)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: 360, alignment: .leading)
            } else {
                Text(label)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 36)
        .background(
            Capsule()
                .fill(.black.opacity(0.82))
                .overlay(Capsule().stroke(.white.opacity(0.10), lineWidth: 1))
                .shadow(color: .black.opacity(0.28), radius: 10, y: 3)
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(model.mode == .hidden ? 0 : 1)
        .animation(.easeOut(duration: 0.14), value: model.mode)
    }

    private var label: String {
        switch model.mode {
        case .hidden: ""
        case .listening: AppLanguage.localized("正在聆听")
        case .transcribing: AppLanguage.localized("识别中…")
        case .done: AppLanguage.localized("已输入")
        case .failed(let message): message
        }
    }

    @ViewBuilder
    private var leading: some View {
        switch model.mode {
        case .hidden, .listening:
            LevelBars(level: model.level, tint: .red)
                .frame(width: 30, height: 16)
        case .transcribing:
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.7)
                .frame(width: 30, height: 16)
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.system(size: 14))
                .frame(width: 30, height: 16)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.system(size: 13))
                .frame(width: 30, height: 16)
        }
    }
}

/// 五根随音量起伏的竖条
private struct LevelBars: View {
    let level: Float
    let tint: Color

    private let heights: [CGFloat] = [0.45, 0.8, 1.0, 0.7, 0.4]

    var body: some View {
        HStack(alignment: .center, spacing: 2.5) {
            ForEach(Array(heights.enumerated()), id: \.offset) { _, factor in
                Capsule()
                    .fill(tint)
                    .frame(width: 2.5, height: barHeight(factor))
            }
        }
        .frame(maxHeight: .infinity)
        .animation(.easeOut(duration: 0.08), value: level)
    }

    private func barHeight(_ factor: CGFloat) -> CGFloat {
        // 20 dB 动态范围：太小的时候也留一点高度，看起来不像卡住
        let amplitude = CGFloat(max(0, min(1, level * 6)))
        return 3 + 13 * factor * max(0.25, amplitude)
    }
}
