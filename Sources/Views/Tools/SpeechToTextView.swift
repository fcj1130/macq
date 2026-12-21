import SwiftUI
import AVFoundation

/// 语音转文字设置页：开关 + 模型列表（搜索 / 只看中文 / 按推荐·速度·准确度·体积排序）。
struct SpeechToTextView: View {
    let tool: SpeechToText
    @AppStorage(AppLanguage.storageKey) private var languageRaw = AppLanguage.systemLanguage.rawValue

    @State private var query = ""
    @State private var chineseOnly = false
    @State private var sort: SortOption = .recommended
    /// 列表里被点中的行（只做视觉选中，不切换模型；切换只在顶部下拉）
    @State private var focusedSlug: String?
    /// 列表范围：全部 / 已下载（含正在下载）
    @State private var scope: Scope = .all
    /// 「当前模型」下拉是否展开（自绘弹层，才能给速度和准确度上色）
    @State private var showModelMenu = false

    enum Scope: String, CaseIterable, Identifiable {
        case all, downloaded
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: "全部"
            case .downloaded: "已下载"
            }
        }
    }

    private func tr(_ key: String) -> String { AppLanguage.localized(key, languageRaw: languageRaw) }

    enum SortOption: String, CaseIterable, Identifiable {
        case recommended, speed, accuracy, size
        var id: String { rawValue }
        var title: String {
            switch self {
            case .recommended: "推荐"
            case .speed: "速度"
            case .accuracy: "准确度"
            case .size: "体积"
            }
        }
    }

    var body: some View {
        @Bindable var tool = tool

        VStack(spacing: 0) {
            header(tool: $tool)
            Divider()
            currentModelRow()
            Divider()
            settingsRow()
            Divider()
            permissionBanner()
            filterBar(tool: $tool)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(filteredModels) { model in
                        row(model, tool: $tool)
                    }
                    if filteredModels.isEmpty {
                        Text(scope == .downloaded ? tr("还没有下载任何模型") : tr("没有匹配的模型"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 20)
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding(14)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            tool.refreshPermission()
            adoptIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            tool.refreshPermission()
        }
    }

    /// 有已下载的模型、但当前记录为空或指向未下载的模型时，自动认领第一个
    private func adoptIfNeeded() {
        let downloaded = downloadedModels
        guard !downloaded.isEmpty else { return }
        if let slug = tool.selectedSlug, downloaded.contains(where: { $0.slug == slug }) { return }
        tool.use(downloaded[0])
    }

    // MARK: - 顶部

    private func header(tool: Bindable<SpeechToText>) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Toggle(isOn: tool.enabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("开启语音转文字")).font(.headline)
                    Text(tr("长按快捷键说话，松开即输入到当前输入框"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)

            Spacer()

            statusChip
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    /// 顶部「当前模型」：下拉在右侧，只列已下载的模型，选中即切换。
    /// 下拉项里顺带展示速度 / 准确度，方便直接比较。
    private func currentModelRow() -> some View {
        HStack(spacing: 10) {
            Text(tr("当前模型"))
                .font(.callout.weight(.medium))

            Spacer()

            if downloadedModels.isEmpty {
                Text(tr("还没有下载任何模型"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Button {
                    showModelMenu.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Text(tool.selectedModel?.name ?? tr("请选择模型"))
                            .font(.callout)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showModelMenu, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(downloadedModels) { model in
                            modelMenuRow(model)
                        }
                    }
                    .padding(6)
                    .frame(minWidth: 320)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.quaternary.opacity(0.35))
    }

    /// 下拉里的一行：模型名 + 速度（闪电，蓝）+ 准确度（靶心，绿）
    private func modelMenuRow(_ model: SpeechModel) -> some View {
        let isCurrent = model.slug == tool.selectedSlug

        return Button {
            tool.use(model)
            showModelMenu = false
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .opacity(isCurrent ? 1 : 0)
                    .frame(width: 12)

                Text(model.name)
                    .font(.callout)
                    .lineLimit(1)

                Spacer(minLength: 16)

                metric(icon: "bolt.fill", value: model.speedScore, tint: .blue)
                metric(icon: "target", value: model.accuracyScore, tint: .green)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isCurrent ? Color.accentColor.opacity(0.12) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 图标 + 数值（代替「速度 42」这类文字）
    private func metric(icon: String, value: Int, tint: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(tint)
            Text(String(value))
                .font(.caption.monospacedDigit())
                .foregroundStyle(tint)
        }
        .frame(width: 34, alignment: .leading)
        .help(icon == "bolt.fill" ? tr("速度") : tr("准确度"))
    }

    private var statusChip: some View {
        let (text, color, icon): (String, Color, String) = {
            switch tool.phase {
            case .listening:
                return (tr("正在聆听…"), .red, "waveform")
            case .transcribing:
                return (tr("识别中…"), .blue, "ellipsis.circle")
            case .failed(let message):
                return (message, .orange, "exclamationmark.circle")
            case .idle:
                if tool.selectedModel == nil { return (tr("未选择模型"), .secondary, "questionmark.circle") }
                if tool.selectedFile == nil { return (tr("模型未下载"), .orange, "exclamationmark.circle") }
                return (tr("就绪"), .green, "checkmark.circle.fill")
            }
        }()
        return Label(text, systemImage: icon)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(color.opacity(0.12), in: Capsule())
    }

    /// 识别设置：长按键、语言、下载源、繁转简、自动回车、上次结果
    private func settingsRow() -> some View {
        @Bindable var tool = tool

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Picker(tr("长按说话"), selection: $tool.holdKey) {
                    ForEach(SpeechHoldKey.allCases) { key in
                        Text(key.title).tag(key)
                    }
                }
                .pickerStyle(.menu)
                .fixedSize()

                Picker(tr("语言"), selection: Binding(
                    get: { tool.languageCode ?? "auto" },
                    set: { tool.languageCode = $0 == "auto" ? nil : $0 }
                )) {
                    Text(tr("自动识别")).tag("auto")
                    Text(tr("中文")).tag("zh")
                    Text(tr("English")).tag("en")
                }
                .pickerStyle(.menu)
                .fixedSize()

                Picker(tr("下载源"), selection: $tool.downloadSource) {
                    ForEach(SpeechDownloadSource.allCases) { source in
                        Text(source.title).tag(source)
                    }
                }
                .pickerStyle(.menu)
                .fixedSize()

                Toggle(tr("繁转简"), isOn: $tool.toSimplified)
                    .toggleStyle(.checkbox)
                Toggle(tr("自动回车"), isOn: $tool.autoEnter)
                    .toggleStyle(.checkbox)

                Spacer()
            }

            if !tool.lastText.isEmpty {
                Text(tr("上次识别") + "：" + tool.lastText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    /// 权限没给全时的提示条（依赖 tool 的可观察状态，授权切回后自动刷新）
    @ViewBuilder
    private func permissionBanner() -> some View {
        let needsAX = !tool.trusted || !tool.listenAccess
        let needsMic = tool.micStatus != .authorized

        if needsAX || needsMic {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        if needsAX {
                            Text(tr("需要辅助功能与输入监控权限才能监听长按键"))
                                .font(.caption)
                        }
                        if needsMic {
                            Text(tr("需要麦克风权限才能录音"))
                                .font(.caption)
                        }
                    }
                    Spacer()
                }
                HStack(spacing: 8) {
                    if needsMic {
                        Button(tr("授权麦克风")) { tool.requestMicrophone() }
                            .controlSize(.small)
                    }
                    if needsAX {
                        Button(tr("请求授权")) { tool.requestPermission() }
                            .controlSize(.small)
                        Button(tr("打开「辅助功能」设置")) { tool.openAccessibilitySettings() }
                            .controlSize(.small)
                        Button(tr("打开「输入监控」设置")) { tool.openInputMonitoringSettings() }
                            .controlSize(.small)
                    }
                    Button(tr("重新检测")) { tool.refreshPermission() }
                        .controlSize(.small)
                    if needsAX {
                        Button(tr("重启 MacQ")) { tool.relaunch() }
                            .controlSize(.small)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.10))
            .overlay(alignment: .bottom) { Divider() }
        }
    }

    // MARK: - 筛选栏

    private func filterBar(tool _: Bindable<SpeechToText>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // 范围 tab：全部 / 已下载（进行中的任务在 tab 右侧标数量）
            HStack(spacing: 6) {
                ForEach(Scope.allCases) { option in
                    scopeTab(option)
                }
                Spacer()
            }

            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(tr("搜索模型、语言或参数量"), text: $query)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .frame(maxWidth: 320)

                Toggle(tr("只看中文"), isOn: $chineseOnly)
                    .toggleStyle(.checkbox)

                Spacer()

                Picker("", selection: $sort) {
                    ForEach(SortOption.allCases) { option in
                        Text(tr(option.title)).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 300)
            }

            HStack(spacing: 8) {
                Text(tr("共") + " \(filteredModels.count) " + tr("个模型"))
                if chineseOnly {
                    Text("· " + tr("已筛掉不支持中文的"))
                }
                Spacer()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    /// 一个范围 tab；「已下载」右侧带计数，下载中有任务时再加一个橙色小标
    private func scopeTab(_ option: Scope) -> some View {
        let active = scope == option
        let count = option == .all ? tool.catalog.models.count : activeCount
        let inProgress = option == .downloaded ? downloadingCount : 0

        return Button {
            scope = option
        } label: {
            HStack(spacing: 5) {
                Text(tr(option.title))
                    .font(.callout.weight(active ? .semibold : .regular))
                Text(String(count))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if inProgress > 0 {
                    Text("↓" + String(inProgress))
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.orange, in: Capsule())
                        .help(tr("正在下载"))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(active ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05))
            )
            .foregroundStyle(active ? Color.accentColor : Color.primary)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 单个模型

    private func row(_ model: SpeechModel, tool _: Bindable<SpeechToText>) -> some View {
        let selected = model.slug == focusedSlug
        let isCurrent = model.slug == tool.selectedSlug
        let file = tool.file(for: model)
        let downloaded = file.map { tool.isDownloaded($0) } ?? false

        return HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(model.name)
                        .font(.headline)
                        .lineLimit(1)
                    if model.recommended {
                        Badge(text: tr("推荐"), color: .blue)
                    }
                    if model.speaksChinese {
                        Badge(text: tr("中文"), color: .green)
                    }
                    if model.capabilities.streaming {
                        Badge(text: tr("流式"), color: .purple)
                    }
                    Spacer(minLength: 0)
                }

                Text(model.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 12) {
                    Label(model.languageText, systemImage: "globe")
                    Text(model.parameters)
                    Text(model.defaultQuant)
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                HStack(spacing: 16) {
                    ScoreBar(title: tr("速度"), value: model.speedScore, tint: .blue)
                    ScoreBar(title: tr("准确"), value: model.accuracyScore, tint: .green)
                    Spacer(minLength: 0)
                }
                .padding(.top, 2)
            }

            VStack(alignment: .trailing, spacing: 6) {
                if let file {
                    if downloaded {
                        HStack(spacing: 8) {
                            // 只有当前模型带标记，其余不画圆圈
                            if isCurrent {
                                Image(systemName: "smallcircle.filled.circle")
                                    .foregroundStyle(Color.accentColor)
                                    .help(tr("当前模型"))
                            }
                            Text(file.sizeText)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Button {
                                tool.delete(model)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                            .help(tr("删除本地文件"))
                        }
                    } else {
                        downloadControls(model, file: file)
                    }
                }
            }
            .frame(width: 168, alignment: .trailing)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.10) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.06), lineWidth: selected ? 2 : 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture {
            // 点行只做选中高亮；切换模型只能走顶部「当前模型」下拉
            focusedSlug = model.slug
        }
    }

    /// 每行右侧的下载 / 进度 / 已下载（不做量化子版本选择，一律清单默认档）
    @ViewBuilder
    private func downloadControls(_ model: SpeechModel, file: SpeechModel.File) -> some View {
        switch tool.store.state(of: file) {
        case .downloading(let progress):
            ProgressView(value: progress)
                .progressViewStyle(.linear)
                .frame(width: 120)
            Text(Self.progressText(
                written: tool.store.bytes[file.filename] ?? 0,
                total: file.sizeBytes,
                speed: tool.store.speeds[file.filename] ?? 0,
                percent: progress
            ))
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            Button(tr("取消")) { tool.cancelDownload(model) }
                .buttonStyle(.link)
                .font(.caption2)
        case .verifying:
            ProgressView()
                .controlSize(.small)
            Text(tr("校验中…"))
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .failed(let message):
            Text(message)
                .font(.caption2)
                .foregroundStyle(.red)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
            Button(tr("重试")) { tool.download(model) }
                .controlSize(.small)
        case .idle:
            Button {
                tool.download(model)
            } label: {
                Label("\(tr("下载")) \(file.sizeText)", systemImage: "arrow.down.circle")
                    .font(.caption)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
    }

    /// 「已下 / 总大小 · 速度 · 百分比」
    private static func progressText(written: Int64, total: Int, speed: Int64, percent: Double) -> String {
        var parts = [ByteCountFormatter.string(fromByteCount: written, countStyle: .file)
                     + " / "
                     + ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file)]
        if speed > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: speed, countStyle: .file) + "/s")
        }
        parts.append("\(Int(percent * 100))%")
        return parts.joined(separator: " · ")
    }

    // MARK: - 数据

    /// 已下载的模型（不受搜索/筛选影响，供「当前模型」下拉用）
    private var downloadedModels: [SpeechModel] {
        tool.downloadedModels
    }

    /// 这个模型是不是「有本地文件或正在下载」（已下载 tab 的口径）
    private func isActive(_ model: SpeechModel) -> Bool {
        guard let file = tool.file(for: model) else { return false }
        if tool.isDownloaded(file) { return true }
        switch tool.store.state(of: file) {
        case .downloading, .verifying, .failed: return true
        case .idle: return false
        }
    }

    /// 已下载 tab 里的数量
    private var activeCount: Int {
        tool.catalog.models.filter(isActive).count
    }

    /// 正在下载（含校验中）的数量
    private var downloadingCount: Int {
        tool.catalog.models.filter { model in
            guard let file = tool.file(for: model) else { return false }
            switch tool.store.state(of: file) {
            case .downloading, .verifying: return true
            case .idle, .failed: return false
            }
        }.count
    }

    private var filteredModels: [SpeechModel] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        var list = tool.catalog.models
        if scope == .downloaded {
            list = list.filter(isActive)
        }
        if chineseOnly {
            list = list.filter(\.speaksChinese)
        }
        if !q.isEmpty {
            list = list.filter { model in
                model.name.lowercased().contains(q)
                    || model.slug.lowercased().contains(q)
                    || model.family.lowercased().contains(q)
                    || model.parameters.lowercased().contains(q)
                    || model.languages.contains { $0.lowercased().contains(q) }
            }
        }
        switch sort {
        case .recommended:
            list.sort { ($0.recommendedRank ?? 9_999, $0.name) < ($1.recommendedRank ?? 9_999, $1.name) }
        case .speed:
            list.sort { $0.speedScore > $1.speedScore }
        case .accuracy:
            list.sort { $0.accuracyScore > $1.accuracyScore }
        case .size:
            list.sort { ($0.defaultFile?.sizeBytes ?? Int.max) < ($1.defaultFile?.sizeBytes ?? Int.max) }
        }
        return list
    }
}

/// 小标签（推荐 / 中文 / 流式）
private struct Badge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }
}

/// 速度 / 准确度条：0–100 映射成一条细胶囊
private struct ScoreBar: View {
    let title: String
    let value: Int
    let tint: Color

    private let width: CGFloat = 56

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Capsule()
                .fill(Color.primary.opacity(0.08))
                .frame(width: width, height: 4)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(tint)
                        .frame(width: width * CGFloat(max(0, min(100, value))) / 100, height: 4)
                }
            Text("\(value)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .frame(width: 26, alignment: .leading)
        }
    }
}
