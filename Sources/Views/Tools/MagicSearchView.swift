import SwiftUI

/// 魔法搜索设置页
struct MagicSearchView: View {
    let tool: MagicSearch
    @AppStorage(AppLanguage.storageKey) private var languageRaw = AppLanguage.systemLanguage.rawValue
    @State private var confirmingRebuild = false

    private func tr(_ key: String) -> String { AppLanguage.localized(key, languageRaw: languageRaw) }

    var body: some View {
        @Bindable var tool = tool
        Form {
            Section {
                Toggle(tr("启用魔法搜索"), isOn: $tool.enabled)
            } footer: {
                Text(String(format: tr("按下 %@ 唤出搜索窗口，输入即搜。索引常驻内存，只在后台增量更新。"), tool.trigger.display))
            }

            Section {
                HStack {
                    Text(tr("唤起窗口"))
                    Spacer()
                    Text(tool.recorder.isRecording ? tr("按下组合键或双击修饰键…") : tool.trigger.display)
                        .font(.system(.body, design: .rounded).weight(.medium))
                        .foregroundStyle(tool.recorder.isRecording ? .secondary : .primary)
                    Button(tool.recorder.isRecording ? tr("取消") : tr("录制")) {
                        if tool.recorder.isRecording {
                            tool.recorder.stop()
                        } else {
                            tool.recorder.start { trigger in tool.trigger = trigger }
                        }
                    }
                    Button(tr("重置")) { tool.resetTrigger() }
                }
                if let failure = tool.triggerFailure {
                    Text(failure)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text(tr("快捷键"))
            } footer: {
                Text(tr("组合键（至少一个 ⌘ / ⌃ / ⌥）不需要任何系统权限；双击单个修饰键需要辅助功能与输入监控权限。"))
            }

            if case .doubleTap = tool.trigger, (!tool.trusted || !tool.listenAccess) {
                permissionSection(tool)
            }

            Section {
                Toggle(tr("把 ~/Library 也纳入索引"), isOn: $tool.includeLibrary)
                LabeledContent(tr("索引范围")) {
                    Text(tr("用户目录 + 应用程序"))
                }
            } header: {
                Text(tr("索引"))
            } footer: {
                Text(tr("~/Library 里有大量缓存与应用数据，默认跳过。改动范围后会立即重建索引。"))
            }

            Section {
                LabeledContent(tr("状态")) {
                    HStack(spacing: 6) {
                        if tool.phase.isBusy { ProgressView().controlSize(.small) }
                        Text(tool.phaseText)
                    }
                }
                LabeledContent(tr("已索引")) {
                    Text(tool.indexSummary)
                }
                if let indexedAt = tool.indexedAt {
                    LabeledContent(tr("最近更新")) {
                        Text(indexedAt.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                Button(tr("打开搜索窗口")) { tool.showPalette() }
                    .disabled(!tool.enabled)
                Button(tr("立即重建索引"), role: .destructive) { confirmingRebuild = true }
                    .disabled(!tool.enabled || tool.phase.isBusy)
            } header: {
                Text(tr("状态"))
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(tr("重建整个索引？"), isPresented: $confirmingRebuild, titleVisibility: .visible) {
            Button(tr("开始重建"), role: .destructive) { tool.rebuild() }
            Button(tr("取消"), role: .cancel) {}
        } message: {
            Text(tr("会重新扫描一次用户目录与应用程序，约十几秒；期间搜索仍可用旧索引。"))
        }
    }
}

#Preview {
    MagicSearchView(tool: .shared)
        .frame(width: 520, height: 520)
}
