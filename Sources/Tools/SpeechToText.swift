import AppKit
import AVFoundation
import Observation
import OSLog
import TranscribeCpp

/// 语音转文字：长按快捷键说话，松手后把识别结果输入到当前焦点输入框。
///
/// 引擎是 transcribe.cpp（见 Vendor/TranscribeCpp），模型来自 Resources/model-catalog.json
/// 描述的 Hugging Face 仓库 —— 不预置任何模型，用户自己下载、任意切换。
@MainActor
@Observable
final class SpeechToText: ToggleableTool, PermissionReporting {
    static let shared = SpeechToText()

    /// 模型权重存放目录：~/Library/Application Support/macq/models
    nonisolated static var modelsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("macq/models", isDirectory: true)
    }

    /// 内置清单（不预置模型，只描述可选项）
    let catalog: SpeechCatalog

    /// 推理引擎（加载模型 / 跑识别都在它的 actor 里，不占主线程）
    let transcriber = SpeechTranscriber()

    /// 权重下载器（HF 直链 → 镜像兜底 → sha256 校验）
    let store = SpeechModelStore()

    /// 麦克风录音（16k 单声道 float32）
    let recorder = SpeechRecorder()

    /// 「按住说话」的全局监听
    private let monitor = SpeechHoldKeyMonitor()

    /// 屏幕底部的录音胶囊
    let hud = SpeechHud()

    /// 流式识别：录音时把帧喂给引擎，胶囊上实时出字
    private var feedTask: Task<Void, Never>?
    private var frameFeed: AsyncStream<[Float]>.Continuation?
    private var streamingActive = false
    /// 取消上一条流的任务（引擎里的 compute lease 不释放会让下次 run 抛 .busy）
    private var cancelTask: Task<Void, Never>?
    /// 模型预热任务
    private var preloadTask: Task<Void, Never>?
    /// 每次按住说话/关开关自增，拦截迟到的旧识别回调避免覆盖新状态
    private var talkGeneration = 0

    /// 当前阶段，界面用来显示状态
    enum Phase: Equatable {
        case idle
        case listening
        case transcribing
        case failed(String)

        var isFailed: Bool {
            if case .failed = self { return true }
            return false
        }
    }

    private(set) var phase: Phase = .idle
    /// 上一次识别出的文字（设置页展示，便于确认链路通了）
    private(set) var lastText = ""
    private(set) var lastElapsed: TimeInterval = 0
    /// 权限状态（可观察，授权切回后自动刷新界面与状态）
    private(set) var trusted = SystemPermissions.trusted
    private(set) var listenAccess = SystemPermissions.listenAccess
    private(set) var micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    /// 本地模型文件变更计数（下载完成 / 删除文件时递增，驱动界面刷新已下载态）
    private(set) var localFilesRevision = 0

    /// 长按哪个键说话
    var holdKey: SpeechHoldKey {
        didSet { settings.set(holdKey.rawValue, "holdKey"); syncIfIdle() }
    }

    /// 识别语言：auto 自动 / zh / en
    var languageCode: String? {
        didSet { settings.set(languageCode ?? "auto", "language"); syncIfIdle() }
    }

    /// 繁体转简体
    var toSimplified: Bool {
        didSet { settings.set(toSimplified, "toSimplified") }
    }

    /// 粘贴后自动回车
    var autoEnter: Bool {
        didSet { settings.set(autoEnter, "autoEnter") }
    }

    /// 权重下载源
    var downloadSource: SpeechDownloadSource {
        didSet { settings.set(downloadSource.rawValue, "downloadSource") }
    }

    var enabled: Bool {
        didSet {
            settings.set(enabled, "enabled")
            sync()
        }
    }

    /// 选中的模型（存 slug，清单更新后仍能对上）
    var selectedSlug: String? {
        didSet { settings.set(selectedSlug ?? "", "selectedSlug") }
    }

    /// 选中的量化版本（同一模型可下多份）
    var selectedQuant: String? {
        didSet { settings.set(selectedQuant ?? "", "selectedQuant") }
    }

    /// 当前选中的模型记录
    var selectedModel: SpeechModel? {
        guard let selectedSlug else { return nil }
        return catalog.models.first { $0.slug == selectedSlug }
    }

    /// 选中模型已下载的文件（nil 表示还没下）
    var selectedFile: SpeechModel.File? {
        _ = localFilesRevision
        guard let model = selectedModel else { return nil }
        let want = selectedQuant ?? model.defaultQuant
        return model.files.first { $0.quant == want && FileManager.default.fileExists(atPath: path(for: $0).path) }
    }

    /// 引擎实际要加载的权重路径；未下载则为 nil
    var selectedModelURL: URL? {
        guard let file = selectedFile else { return nil }
        return path(for: file)
    }

    private let settings: ToolSettings
    private let log = Logger(subsystem: "com.mymy.macq", category: "SpeechToText")

    private static let schema = 1
    private static let migrations: [Int: (ToolSettings) -> Void] = [:]

    init(settings: ToolSettings? = nil, catalog: SpeechCatalog? = nil) {
        // ToolSettings 是主线程隔离的，默认值只能在 init 里造，不能写在参数默认值上
        let settings = settings ?? ToolSettings(tool: "speechToText", schema: Self.schema)
        self.settings = settings
        self.catalog = catalog ?? .loadFromBundle()
        settings.migrate(Self.migrations)
        enabled = settings.bool("enabled", false)
        // 空字符串表示「还没选」，存 UserDefaults 不能用 nil 覆盖旧值
        let slug = settings.string("selectedSlug", "")
        selectedSlug = slug.isEmpty ? nil : slug
        let quant = settings.string("selectedQuant", "")
        selectedQuant = quant.isEmpty ? nil : quant

        holdKey = SpeechHoldKey(rawValue: settings.string("holdKey", SpeechHoldKey.fn.rawValue)) ?? .fn
        let language = settings.string("language", "auto")
        languageCode = language == "auto" ? nil : language
        toSimplified = settings.bool("toSimplified", true)
        autoEnter = settings.bool("autoEnter", false)
        downloadSource = SpeechDownloadSource(rawValue: settings.string("downloadSource", SpeechDownloadSource.china.rawValue)) ?? .china

        // 启动时按已保存的开关状态挂好热键与录音
        sync()
    }

    /// 权重文件的落盘位置
    func path(for file: SpeechModel.File) -> URL {
        Self.modelsDirectory.appendingPathComponent(file.filename)
    }

    /// 这个量化版本是否已经下到本地
    func isDownloaded(_ file: SpeechModel.File) -> Bool {
        _ = localFilesRevision
        return FileManager.default.fileExists(atPath: path(for: file).path)
    }

    /// 已下载的模型（界面顶部「已下载」区域用）
    var downloadedModels: [SpeechModel] {
        _ = localFilesRevision
        return catalog.models.filter { model in
            guard let file = file(for: model) else { return false }
            return isDownloaded(file)
        }
    }

    /// 切换到某个已下载的模型
    func use(_ model: SpeechModel) {
        select(model)
        syncIfIdle()
        preloadModel()
    }

    /// 设置变化时的联动。录音/识别期间不动麦克风和热键，免得把正在录的音丢掉。
    private func syncIfIdle() {
        guard phase == .idle || phase.isFailed else { return }
        sync()
    }

    /// 预热模型：启用工具、切换模型后立刻加载，别让第一次按热键等一两秒。
    func preloadModel() {
        guard enabled, phase == .idle, let url = selectedModelURL else { return }
        preloadTask?.cancel()
        preloadTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.transcriber.load(path: url.path)
                self.log.info("模型已预热 \(url.lastPathComponent, privacy: .public)")
            } catch {
                self.log.info("模型预热失败：\(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// 选中某个模型（量化先落到它的默认档）
    func select(_ model: SpeechModel) {
        selectedSlug = model.slug
        selectedQuant = model.defaultQuant
    }

    /// 该模型要用的权重文件：选中模型沿用已记下的量化，其余一律默认档
    func file(for model: SpeechModel) -> SpeechModel.File? {
        if model.slug == selectedSlug,
           let quant = selectedQuant,
           let match = model.files.first(where: { $0.quant == quant }) {
            return match
        }
        return model.defaultFile
    }

    /// 下载模型的权重文件；第一个下好的模型自动成为当前模型
    func download(_ model: SpeechModel) {
        guard let file = file(for: model) else { return }
        log.info("开始下载 \(model.slug, privacy: .public) / \(file.filename, privacy: .public)")
        store.download(model: model, file: file, mirrors: catalog.mirrors, source: downloadSource, to: path(for: file)) { [weak self] in
            guard let self else { return }
            self.log.info("下载完成 \(model.slug, privacy: .public)")
            self.localFilesRevision += 1
            if self.selectedSlug == nil || self.selectedFile == nil {
                self.select(model)
            }
            self.syncIfIdle()
            self.preloadModel()
        }
    }

    /// 取消进行中的下载并清理临时分片
    func cancelDownload(_ model: SpeechModel) {
        guard let file = file(for: model) else { return }
        store.cancel(file, partial: path(for: file).appendingPathExtension("part"))
    }

    /// 删除模型权重：清理磁盘与分片；若删的是当前使用中的模型，同步卸载 Metal 显存并切到其它已下载模型
    func delete(_ model: SpeechModel) {
        guard let file = file(for: model) else { return }
        let wasCurrent = (selectedSlug == model.slug)
        store.delete(file, at: path(for: file))
        localFilesRevision += 1

        if wasCurrent {
            talkGeneration += 1
            preloadTask?.cancel()
            preloadTask = nil
            stopStreaming()
            recorder.shutdown()
            hud.hide()
            phase = .idle
            if let fallback = downloadedModels.first {
                // use() 内部会 preload 新模型，transcriber.load 自带先卸载旧权重，避免并发 unload 误卸新模型
                use(fallback)
            } else {
                selectedSlug = nil
                selectedQuant = nil
                preloadTask = Task { [weak self, transcriber] in
                    guard let self, self.selectedModelURL == nil else { return }
                    await transcriber.unload()
                }
            }
        }
    }

    // MARK: - 权限

    func refreshPermission() {
        let hadMic = micStatus == .authorized
        trusted = SystemPermissions.trusted
        listenAccess = SystemPermissions.listenAccess
        micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        // 仅在已开启且监听未启动，或刚刚补齐麦克风权限时自动补拉，避免识别失败后切窗口回来无故重置状态
        if enabled, trusted, listenAccess, (!monitor.running || (!hadMic && micStatus == .authorized)) {
            syncIfIdle()
        }
    }

    func requestPermission() {
        SystemPermissions.request()
        refreshPermission()
        syncIfIdle()
    }

    func openAccessibilitySettings() { SystemPermissions.openAccessibilitySettings() }
    func openInputMonitoringSettings() { SystemPermissions.openInputMonitoringSettings() }
    func relaunch() { SystemPermissions.relaunch() }

    var permissionHint: String {
        if !trusted {
            return AppLanguage.localized("语音转文字需要「辅助功能」权限以监听长按键并粘贴文字：点「请求授权」→ 系统设置中勾选 MacQ。")
        }
        if !listenAccess {
            return AppLanguage.localized("「辅助功能」已授权，但监听修饰键长按还需要「输入监控」权限（系统设置 › 隐私与安全性 › 输入监控）。")
        }
        return AppLanguage.localized("权限已就绪。")
    }

    var permissionDiagnostic: String {
        String(format: AppLanguage.localized("辅助功能=%@ · 输入监控=%@"),
               trusted ? AppLanguage.localized("已授权") : AppLanguage.localized("未授权"),
               listenAccess ? AppLanguage.localized("已授权") : AppLanguage.localized("未授权"))
    }

    /// 总开关变化时的联动：注册热键、准备麦克风；关闭时彻底释放流式与大模型显存
    private func sync() {
        trusted = SystemPermissions.trusted
        listenAccess = SystemPermissions.listenAccess
        micStatus = AVCaptureDevice.authorizationStatus(for: .audio)

        monitor.stop()
        recorder.shutdown()
        preloadTask?.cancel()
        preloadTask = nil
        hud.hide()
        stopStreaming()
        talkGeneration += 1
        phase = .idle

        guard enabled else {
            log.info("语音转文字已关闭")
            preloadTask = Task { [weak self, transcriber] in
                guard let self, !self.enabled else { return }
                await transcriber.unload()
            }
            return
        }
        guard trusted, listenAccess else {
            phase = .failed(AppLanguage.localized("缺少辅助功能或输入监控权限"))
            return
        }

        switch micStatus {
        case .authorized:
            // 引擎按需启动（常驻会一直占用麦克风，菜单栏会亮指示图标）。
            // 这里只确认权限与设备可用性。
            if !recorder.prepare() {
                log.info("麦克风不可用")
            }
        case .notDetermined:
            // 第一次开启工具时直接弹系统授权框
            requestMicrophone()
        default:
            log.info("麦克风权限未授予")
        }

        monitor.onPress = { [weak self] in self?.beginTalk() }
        monitor.onRelease = { [weak self] in self?.endTalk() }
        recorder.onLevel = { [weak self] level in
            Task { @MainActor in self?.hud.level(level) }
        }
        if monitor.start(holdKey) {
            log.info("长按 \(self.holdKey.rawValue, privacy: .public) 已就绪")
        } else {
            phase = .failed(AppLanguage.localized("键盘监听启动失败"))
        }
        preloadModel()
    }

    /// 退出前释放引擎。
    ///
    /// ggml 的 Metal residency set 在进程退出时断言 [rsets->data count] == 0，
    /// 加载过模型不显式释放就会在 exit 阶段崩溃（实测）。这里同步等 actor 释放完。
    func releaseEngineBeforeExit() {
        talkGeneration += 1
        preloadTask?.cancel()
        preloadTask = nil
        monitor.stop()
        stopStreaming()
        recorder.shutdown()
        hud.hide()
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached { [transcriber] in
            await transcriber.unload()
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 5)
    }

    /// 申请麦克风权限：未询问时弹系统框，已拒绝/受限时直接打开系统设置对应页
    func requestMicrophone() {
        micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        switch micStatus {
        case .notDetermined:
            Task {
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                await MainActor.run {
                    self.micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
                    if granted {
                        self.syncIfIdle()
                    } else {
                        self.phase = .failed(AppLanguage.localized("麦克风权限被拒绝"))
                    }
                }
            }
        case .denied, .restricted:
            openMicrophoneSettings()
        case .authorized:
            syncIfIdle()
        @unknown default:
            openMicrophoneSettings()
        }
    }

    func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - 按住说话

    private func beginTalk() {
        guard enabled, phase != .listening, phase != .transcribing else { return }
        guard selectedModelURL != nil else {
            let message = AppLanguage.localized("还没有下载可用的模型")
            phase = .failed(message)
            hud.show(.failed(message), autoHideAfter: 2.5)
            return
        }
        talkGeneration += 1
        // 先出胶囊再启引擎：创建 AVAudioEngine（含重采样器、装 tap）要几十到几百毫秒，
        // 先给视觉反馈，按下就有反应。
        phase = .listening
        hud.show(.listening)
        guard recorder.start() else {
            let message = AppLanguage.localized("麦克风启动失败")
            phase = .failed(message)
            hud.show(.failed(message), autoHideAfter: 2.5)
            return
        }
        startStreaming()
    }

    /// 开始流式识别：模型加载好之后开流，帧按顺序喂进去（AsyncStream 保证不乱序）
    private func startStreaming() {
        stopStreaming()
        guard let url = selectedModelURL else { return }

        let (frames, feed) = AsyncStream<[Float]>.makeStream()
        frameFeed = feed
        recorder.onFrame = { samples in feed.yield(samples) }
        let generation = talkGeneration

        feedTask = Task { [weak self] in
            guard let self else { return }
            // 等上一条流真的被取消，否则两条流抢同一份 compute lease
            await self.cancelTask?.value
            guard self.talkGeneration == generation, !Task.isCancelled else { return }
            do {
                try await self.transcriber.load(path: url.path)
                guard self.talkGeneration == generation, !Task.isCancelled else { return }
                try await self.transcriber.startStream(language: self.languageCode)
                guard self.talkGeneration == generation, !Task.isCancelled else {
                    await self.transcriber.cancelStream()
                    return
                }
                self.streamingActive = true
                for await frame in frames {
                    guard self.talkGeneration == generation, !Task.isCancelled else { break }
                    if let text = try await self.transcriber.feedStream(frame),
                       self.talkGeneration == generation {
                        self.hud.liveText(text)
                    }
                }
            } catch {
                // 模型不支持流式：静默退回松手后整段识别
                if self.talkGeneration == generation {
                    self.streamingActive = false
                }
                self.log.info("流式不可用：\(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func stopStreaming() {
        frameFeed?.finish()
        frameFeed = nil
        recorder.onFrame = nil
        streamingActive = false

        // 必须显式取消 actor 里那条流：只 finish AsyncStream 的话流对象还活着，
        // 引擎的 compute lease 不释放，下次 session.run 直接抛 .busy。
        let previous = feedTask
        feedTask = nil
        previous?.cancel()
        let previousCancel = cancelTask
        cancelTask = Task { [transcriber] in
            await previous?.value
            await previousCancel?.value
            await transcriber.cancelStream()
        }
    }

    private func endTalk() {
        // beginTalk 未成功进入录音态（如未下模型/麦克风失败）时，松手不覆盖原错误提示
        guard phase == .listening else { return }

        frameFeed?.finish()
        frameFeed = nil
        recorder.onFrame = nil
        let pcm = recorder.stop()
        let sampleCount = recorder.liveSampleCount
        // 音频已经拿到手，识别不需要麦克风了：立刻停引擎并销毁，系统菜单栏麦克风灯立即熄灭。
        defer { recorder.shutdown() }

        // 少于 0.1 秒当误触：推进 generation 并显式 stopStreaming() 释放引擎 compute lease，防止下次 .busy
        guard sampleCount > 1_600 else {
            talkGeneration += 1
            stopStreaming()
            phase = .idle
            hud.show(.failed(AppLanguage.localized("太短了，再说一次")), autoHideAfter: 1.6)
            return
        }
        let generation = talkGeneration
        phase = .transcribing
        hud.show(.transcribing)
        Task { await finishTalk(pcm, generation: generation) }
    }

    /// 松手后：优先用流式的最终文本，拿不到再整段重跑一次
    private func finishTalk(_ pcm: [Float], generation: Int) async {
        // 等喂帧的任务把队列收干净，否则会和 finalize 抢模型锁
        await feedTask?.value
        feedTask = nil
        guard enabled, talkGeneration == generation else {
            await transcriber.cancelStream()
            return
        }

        var text = ""
        if streamingActive {
            text = (try? await transcriber.finishStream()) ?? ""
            streamingActive = false
        }
        guard enabled, talkGeneration == generation else { return }
        if !text.isEmpty {
            deliver(text, generation: generation)
            return
        }
        await transcribe(pcm, generation: generation)
    }

    /// 统一出口：整理文本 → 粘贴 → 胶囊提示
    private func deliver(_ raw: String, generation: Int) {
        guard enabled, talkGeneration == generation else { return }
        let text = SpeechScript.normalize(raw, toSimplified: toSimplified)
        lastText = text
        phase = .idle
        guard !text.isEmpty else {
            hud.show(.failed(AppLanguage.localized("没听清")), autoHideAfter: 1.6)
            return
        }
        SpeechTextInjector.insert(text, autoEnter: autoEnter)
        // 成功提示短促收尾（Talvio 是 280ms）：字已经进输入框了，
        // 停留太久反而挡视线，也让人以为还没结束。
        hud.show(.done, autoHideAfter: 0.32)
    }

    private func transcribe(_ pcm: [Float], generation: Int) async {
        guard enabled, talkGeneration == generation else { return }
        guard let url = selectedModelURL else {
            phase = .failed(AppLanguage.localized("模型文件不见了"))
            hud.show(.failed(AppLanguage.localized("模型文件不见了")), autoHideAfter: 2.5)
            return
        }
        do {
            try await transcriber.load(path: url.path)
            guard enabled, talkGeneration == generation else { return }
            let result = try await transcriber.transcribe(pcm, language: languageCode)
            guard enabled, talkGeneration == generation else { return }
            lastElapsed = result.elapsed
            deliver(result.text, generation: generation)
            log.info("识别完成 \(pcm.count / 16, privacy: .public)ms → \(String(format: "%.2f", result.elapsed), privacy: .public)s：\(result.text, privacy: .public)")
        } catch {
            guard enabled, talkGeneration == generation else { return }
            let message = Self.describe(error)
            phase = .failed(message)
            hud.show(.failed(message), autoHideAfter: 3)
            log.error("识别失败：\(error.localizedDescription, privacy: .public)")
        }
    }

    /// 把引擎错误翻成人话（不能直接显示 NSError 的默认文案）
    private static func describe(_ error: Error) -> String {
        guard let error = error as? TranscribeError else {
            return (error as NSError).localizedDescription
        }
        switch error {
        case .invalidArgument(let text), .notImplemented(let text), .modelLoad(let text),
             .outOfMemory(let text), .backend(let text), .unsupported(let text),
             .badStructSize(let text), .inputTooLong(let text), .unsupportedRole(let text),
             .versionMismatch(let text), .busy(let text):
            return text
        case .modelFileNotFound(let path):
            return "模型文件不见了：\(path)"
        case .inputTooShort(let text):
            return "录音太短：\(text)"
        case .aborted(let message, _), .outputTruncated(let message, _), .outputRepetition(let message, _):
            return "识别中断：\(message)"
        case .other(let status, let message):
            return "识别失败（\(status)）：\(message)"
        }
    }
}
