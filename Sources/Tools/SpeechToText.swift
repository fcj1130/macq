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
final class SpeechToText: ToggleableTool {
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

    /// 当前阶段，界面用来显示状态
    enum Phase: Equatable {
        case idle
        case listening
        case transcribing
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    /// 上一次识别出的文字（设置页展示，便于确认链路通了）
    private(set) var lastText = ""
    private(set) var lastElapsed: TimeInterval = 0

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

    /// 麦克风预热（常驻 450ms 环形缓冲，按下即录）
    var preroll: Bool {
        didSet { settings.set(preroll, "preroll"); syncIfIdle() }
    }

    var enabled: Bool {
        didSet {
            settings.set(enabled, "enabled")
            sync()
        }
    }

    /// 选中的模型（存 slug，清单更新后仍能对上）
    var selectedSlug: String? {
        didSet { settings.set(selectedSlug, "selectedSlug") }
    }

    /// 选中的量化版本（同一模型可下多份）
    var selectedQuant: String? {
        didSet { settings.set(selectedQuant, "selectedQuant") }
    }

    /// 当前选中的模型记录
    var selectedModel: SpeechModel? {
        guard let selectedSlug else { return nil }
        return catalog.models.first { $0.slug == selectedSlug }
    }

    /// 选中模型已下载的文件（nil 表示还没下）
    var selectedFile: SpeechModel.File? {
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
        preroll = settings.bool("preroll", true)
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
        FileManager.default.fileExists(atPath: path(for: file).path)
    }

    /// 已下载的模型（界面顶部「已下载」区域用）
    var downloadedModels: [SpeechModel] {
        catalog.models.filter { isDownloaded(file(for: $0)) }
    }

    /// 切换到某个已下载的模型
    func use(_ model: SpeechModel) {
        select(model)
        syncIfIdle()
        preloadModel()
    }

    /// 设置变化时的联动。录音/识别期间不动麦克风和热键，免得把正在录的音丢掉。
    private func syncIfIdle() {
        guard phase == .idle else { return }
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
    func file(for model: SpeechModel) -> SpeechModel.File {
        if model.slug == selectedSlug,
           let quant = selectedQuant,
           let match = model.files.first(where: { $0.quant == quant }) {
            return match
        }
        return model.defaultFile
    }

    /// 下载模型的权重文件；第一个下好的模型自动成为当前模型
    func download(_ model: SpeechModel) {
        let file = file(for: model)
        log.info("开始下载 \(model.slug, privacy: .public) / \(file.filename, privacy: .public)")
        store.download(model: model, file: file, mirrors: catalog.mirrors, source: downloadSource, to: path(for: file)) { [weak self] in
            guard let self else { return }
            self.log.info("下载完成 \(model.slug, privacy: .public)")
            if self.selectedSlug == nil {
                self.select(model)
            }
            self.sync()
        }
    }

    /// 总开关变化时的联动：注册热键、准备麦克风
    private func sync() {
        monitor.stop()
        recorder.shutdown()
        phase = .idle

        guard enabled else {
            log.info("语音转文字已关闭")
            return
        }
        guard SystemPermissions.trusted, SystemPermissions.listenAccess else {
            phase = .failed("缺少辅助功能或输入监控权限")
            return
        }

        recorder.prerollSeconds = preroll ? 0.45 : 0
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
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
        hud.hide()
        stopStreaming()
        if monitor.start(holdKey) {
            log.info("长按 \(self.holdKey.rawValue, privacy: .public) 已就绪")
        } else {
            phase = .failed("键盘监听启动失败")
        }
        preloadModel()
    }

    /// 退出前释放引擎。
    ///
    /// ggml 的 Metal residency set 在进程退出时断言 [rsets->data count] == 0，
    /// 加载过模型不显式释放就会在 exit 阶段崩溃（实测）。这里同步等 actor 释放完。
    func releaseEngineBeforeExit() {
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

    /// 申请麦克风权限（系统弹窗）
    func requestMicrophone() {
        Task {
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            await MainActor.run {
                if granted {
                    self.sync()
                } else {
                    self.phase = .failed("麦克风权限被拒绝")
                }
            }
        }
    }

    // MARK: - 按住说话

    private func beginTalk() {
        guard selectedModelURL != nil else {
            phase = .failed("还没有下载可用的模型")
            hud.show(.failed("还没有下载可用的模型"), autoHideAfter: 2.5)
            return
        }
        // 先出胶囊再启引擎：创建 AVAudioEngine（含重采样器、装 tap）要几十到几百毫秒，
        // 先给视觉反馈，按下就有反应（Talvio 的 overlay 也是先行显示）。
        phase = .listening
        hud.show(.listening)
        guard recorder.start() else {
            phase = .failed("麦克风启动失败")
            hud.show(.failed("麦克风启动失败"), autoHideAfter: 2.5)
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
        // 预热帧先喂：开口前那 450ms 不在实时回调里，不补就会丢字
        let prerolled = recorder.prerollFrames
        if !prerolled.isEmpty { feed.yield(prerolled) }
        recorder.onFrame = { samples in feed.yield(samples) }

        feedTask = Task { [weak self] in
            guard let self else { return }
            // 等上一条流真的被取消，否则两条流抢同一份 compute lease
            await self.cancelTask?.value
            do {
                try await self.transcriber.load(path: url.path)
                try await self.transcriber.startStream(language: self.languageCode)
                self.streamingActive = true
                for await frame in frames {
                    if let text = try await self.transcriber.feedStream(frame) {
                        self.hud.liveText(text)
                    }
                }
            } catch {
                // 模型不支持流式：静默退回松手后整段识别
                self.streamingActive = false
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
        let previousCancel = cancelTask
        cancelTask = Task { [transcriber] in
            await previous?.value
            await previousCancel?.value
            await transcriber.cancelStream()
        }
    }

    private func endTalk() {
        frameFeed?.finish()
        frameFeed = nil
        recorder.onFrame = nil
        let pcm = recorder.stop()
        // 音频已经拿到手，识别不需要麦克风了。但不立刻销毁引擎：
        // 连续按热键会反复创建 AVAudioEngine，20 秒无操作才释放。
        // （20 秒后麦克风的系统指示图标会自动消失）
        defer { recorder.scheduleShutdown() }

        // 少于 0.1 秒当误触。必须用实时帧数：pcm 里还含 450ms 预热，
        // 拿 pcm.count 判的话「一按就松」永远算够长，会把环境音送去识别。
        guard recorder.liveSampleCount > 1_600 else {
            phase = .idle
            hud.show(.failed("太短了，再说一次"), autoHideAfter: 1.6)
            return
        }
        phase = .transcribing
        hud.show(.transcribing)
        Task { await finishTalk(pcm) }
    }

    /// 松手后：优先用流式的最终文本，拿不到再整段重跑一次
    private func finishTalk(_ pcm: [Float]) async {
        // 等喂帧的任务把队列收干净，否则会和 finalize 抢模型锁
        await feedTask?.value
        feedTask = nil

        var text = ""
        if streamingActive {
            text = (try? await transcriber.finishStream()) ?? ""
            streamingActive = false
        }
        if !text.isEmpty {
            deliver(text)
            return
        }
        await transcribe(pcm)
    }

    /// 统一出口：整理文本 → 粘贴 → 胶囊提示
    private func deliver(_ raw: String) {
        let text = SpeechScript.normalize(raw, toSimplified: toSimplified)
        lastText = text
        phase = .idle
        guard !text.isEmpty else {
            hud.show(.failed("没听清"), autoHideAfter: 1.6)
            return
        }
        SpeechTextInjector.insert(text, autoEnter: autoEnter)
        // 成功提示短促收尾（Talvio 是 280ms）：字已经进输入框了，
        // 停留太久反而挡视线，也让人以为还没结束。
        hud.show(.done, autoHideAfter: 0.32)
    }

    private func transcribe(_ pcm: [Float]) async {
        guard let url = selectedModelURL else {
            phase = .failed("模型文件不见了")
            return
        }
        do {
            try await transcriber.load(path: url.path)
            let result = try await transcriber.transcribe(pcm, language: languageCode)
            lastElapsed = result.elapsed
            deliver(result.text)
            log.info("识别完成 \(pcm.count / 16, privacy: .public)ms → \(String(format: "%.2f", result.elapsed), privacy: .public)s：\(result.text, privacy: .public)")
        } catch {
            phase = .failed(Self.describe(error))
            hud.show(.failed(Self.describe(error)), autoHideAfter: 3)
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
