import AVFoundation
import OSLog

/// 麦克风录音：16kHz 单声道 float32（transcribe.cpp 要求的格式）。
///
/// 按需启停引擎：按下热键才启动麦克风、松开立刻销毁，系统菜单栏麦克风指示灯只在说话时亮。
///
/// 不标 @MainActor：音频回调在专用线程上，靠内部锁保护状态；对外接口都从主线程调用。
final class SpeechRecorder: @unchecked Sendable {
    enum State: Equatable {
        case stopped
        case ready
        case recording
        case failed(String)
    }

    private(set) var state: State = .stopped

    /// 目标格式：16kHz 单声道 float32
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?

    /// 缓冲与录音状态用一把锁
    private let lock = NSLock()
    private var captured: [Float] = []
    private var recording = false
    /// 本次录音的实时帧数，用来判「按一下就松手」的误触
    private var liveSamples = 0

    /// 重采样器在音频线程用，单独一把锁
    private let converterLock = NSLock()
    private var converter: AVAudioConverter?

    /// 回调在锁内读写：音频线程每 20ms 读一次，主线程松手时会把它置 nil。
    /// 裸读可回收的闭包属性会让引用计数与对象释放产生竞争。
    private var levelSink: (@Sendable (Float) -> Void)?
    private var frameSink: (@Sendable ([Float]) -> Void)?

    /// 实时音量回调（0...1，约 20Hz），驱动底部浮窗的波形条
    var onLevel: (@Sendable (Float) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return levelSink }
        set { lock.lock(); levelSink = newValue; lock.unlock() }
    }

    /// 每段 PCM 的原始帧回调（16k 单声道），流式识别用它做实时转写
    var onFrame: (@Sendable ([Float]) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return frameSink }
        set { lock.lock(); frameSink = newValue; lock.unlock() }
    }
    /// 最近一次音量（音频线程写，主线程读）
    private var latestLevel: Float = 0
    /// 音量上报定时器（主线程，20Hz）
    private var levelTimer: Timer?

    private let log = Logger(subsystem: "com.mymy.macq", category: "SpeechRecorder")

    deinit {
        stopEngine()
    }

    /// 检查麦克风权限。注意这里**不启动引擎**：
    /// 引擎常驻等于一直占用麦克风，macOS 会在菜单栏常亮一个麦克风指示图标。
    @discardableResult
    func prepare() -> Bool {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return false }
        state = .ready
        return true
    }

    /// 本次录音的实时帧数
    var liveSampleCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return liveSamples
    }

    /// 停止并释放麦克风
    func shutdown() {
        stopEngine()
        state = .stopped
    }

    /// 按下热键：启动引擎并开始收集
    @discardableResult
    func start() -> Bool {
        if engine == nil {
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
                state = .failed(AppLanguage.localized("没有麦克风权限"))
                return false
            }
            do {
                try startEngine()
            } catch {
                state = .failed(Self.describe(error))
                return false
            }
        }

        lock.lock()
        captured = []
        liveSamples = 0
        latestLevel = 0
        recording = true
        lock.unlock()
        startLevelTicker()
        state = .recording
        return true
    }

    /// 松开热键：返回这段 16kHz PCM
    func stop() -> [Float] {
        stopLevelTicker()
        lock.lock()
        recording = false
        let samples = captured
        captured = []
        lock.unlock()
        state = engine == nil ? .stopped : .ready
        return samples
    }

    // MARK: - 引擎

    private func startEngine() throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "SpeechRecorder", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "没有可用的麦克风输入"])
        }
        converterLock.lock()
        converter = AVAudioConverter(from: format, to: targetFormat)
        converterLock.unlock()

        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.consume(buffer)
        }
        engine.prepare()
        try engine.start()
        self.engine = engine
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }
        log.info("录音引擎已启动，输入 \(format.sampleRate, privacy: .public)Hz")
    }

    /// 录音期间切换麦克风/蓝牙耳机时自动重建输入 tap 与重采样器，避免静音或格式不匹配
    private func handleConfigurationChange() {
        guard state == .recording else { return }
        log.info("检测到音频输入配置变更，重建录音引擎")
        if let old = engine {
            if let configObserver {
                NotificationCenter.default.removeObserver(configObserver)
                self.configObserver = nil
            }
            old.inputNode.removeTap(onBus: 0)
            old.stop()
            engine = nil
        }
        do {
            try startEngine()
        } catch {
            log.error("重建录音引擎失败：\(error.localizedDescription, privacy: .public)")
        }
    }

    /// 主线程 20Hz 把最新音量推给 onLevel。音频线程只写 latestLevel。
    private func startLevelTicker() {
        stopLevelTicker()
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            let value = self.latestLevel
            let sink = self.levelSink
            self.lock.unlock()
            sink?(value)
        }
        RunLoop.main.add(timer, forMode: .common)
        levelTimer = timer
    }

    private func stopLevelTicker() {
        levelTimer?.invalidate()
        levelTimer = nil
    }

    private func stopEngine() {
        stopLevelTicker()
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        converterLock.lock()
        converter = nil
        converterLock.unlock()
        lock.lock()
        recording = false
        captured = []
        liveSamples = 0
        latestLevel = 0
        lock.unlock()
    }

    /// 音频线程回调：重采样到 16k 单声道并累积
    private func consume(_ buffer: AVAudioPCMBuffer) {
        let samples = convert(buffer)
        guard !samples.isEmpty else { return }
        lock.lock()
        let isRecording = recording
        // 在锁里取引用：值语义上等价于 retain 一次，主线程随后置 nil 也不会把它释放掉
        let frameSink = self.frameSink
        if isRecording {
            captured.append(contentsOf: samples)
            liveSamples += samples.count
        }
        lock.unlock()

        guard isRecording else { return }
        // 实时线程只做数值计算，结果存进受锁保护的 latestLevel，
        // 由主线程的 20Hz 定时器推给界面。实时回调里不做分配、不建 Task、不跨 actor。
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        let rms = (sum / Float(max(samples.count, 1))).squareRoot()
        lock.lock()
        latestLevel = min(1, rms * 12)
        lock.unlock()

        frameSink?(samples)
    }

    private func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        // 已经是 16k 单声道就直接取
        if buffer.format.sampleRate == 16_000, buffer.format.channelCount == 1,
           let data = buffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
        }

        converterLock.lock()
        let converter = self.converter
        converterLock.unlock()
        guard let converter else { return [] }

        let ratio = 16_000 / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else {
            return []
        }

        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let channel = output.floatChannelData?[0], output.frameLength > 0 else {
            return []
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }

    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        // AVFoundation 在设备被占用/无权限时用的通用错误码
        if ns.code == -50 || ns.code == 561_017_449 { return "麦克风不可用（被占用或没有权限）" }
        return ns.localizedDescription
    }
}
