import Foundation
import OSLog
import TranscribeCpp

/// transcribe.cpp 的推理封装。
///
/// 单独放进 actor：加载模型要读 80MB~2GB 权重、推理要跑 Metal，都不能占主线程。
/// 模型常驻（第一次说话才加载，切模型才重载），避免每次按热键都等一遍加载。
actor SpeechTranscriber {
    struct Result: Sendable {
        let text: String
        let language: String?
        /// 推理耗时，用于界面显示与判断是否卡顿
        let elapsed: TimeInterval
    }

    private var model: Model?
    private var session: Session?
    /// 流式识别句柄（支持流式的模型才有）。写全名，否则和 Foundation.Stream 撞名
    private var stream: TranscribeCpp.Stream?
    private var loadedPath: String?
    private let log = Logger(subsystem: "com.mymy.macq", category: "SpeechTranscriber")

    /// 加载权重；同一路径重复调用是空操作。切换模型时会先释放旧的。
    func load(path: String) throws {
        if loadedPath == path, session != nil { return }
        unload()
        let started = Date()
        let model = try Model(path: path)
        self.model = model
        self.session = try model.session()
        self.loadedPath = path
        let cost = String(format: "%.2f", Date().timeIntervalSince(started))
        log.info("已加载 \(model.arch, privacy: .public)/\(model.variant, privacy: .public) 后端 \(model.backend, privacy: .public)，耗时 \(cost, privacy: .public)s")
    }

    /// 释放权重。Metal 资源必须在进程退出前显式释放（macOS 15+ residency set 否则会断言崩溃）。
    func unload() {
        stream = nil
        session = nil
        model = nil
        loadedPath = nil
    }

    // MARK: - 流式（录音时实时出字）

    /// 开始一次流式识别。模型不支持时抛 .notImplemented，调用方退回整段识别。
    func startStream(language: String? = nil) throws {
        guard let session else { throw TranscribeError.invalidArgument("模型还没加载") }
        stream?.reset()
        stream = nil
        var options = RunOptions()
        options.language = language
        stream = try session.stream(options)
    }

    /// 喂一段 PCM，返回稳定显示文本（无变化时返回 nil）
    func feedStream(_ pcm: [Float]) throws -> String? {
        guard let stream else { return nil }
        let update = try stream.feed(pcm)
        guard update.committedChanged || update.tentativeChanged || update.resultChanged else { return nil }
        return Self.clean(stream.text.display)
    }

    /// 结束流式识别，返回最终文本
    func finishStream() throws -> String {
        guard let stream else { return "" }
        defer { self.stream = nil }
        try stream.finalize()
        return Self.clean(stream.text.display)
    }

    /// 放弃本次流式识别（模型切换、取消）
    func cancelStream() {
        stream?.reset()
        stream = nil
    }

    /// 去掉纯符号噪音（静音时模型常输出 ♪、[BLANK_AUDIO] 之类）
    private static func clean(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let noise: Set<String> = ["♪", "[BLANK_AUDIO]", "[ Silence ]", "(silence)", "🎵", "."]
        if noise.contains(trimmed) { return "" }
        // 只有音乐符号/标点也算空
        let meaningful = trimmed.unicodeScalars.contains { scalar in
            CharacterSet.alphanumerics.contains(scalar)
                || (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3040...0x30FF).contains(scalar.value)
        }
        return meaningful ? trimmed : ""
    }

    /// 识别一段 16kHz 单声道 float PCM。
    func transcribe(_ pcm: [Float], language: String? = nil) throws -> Result {
        guard let session else { throw TranscribeError.invalidArgument("模型还没加载") }
        var options = RunOptions()
        // 不要请求分段时间戳：moonshine 系模型会直接抛 unsupported timestamp granularity，
        // 而听写只要整段文本。
        options.language = language
        let started = Date()
        do {
            let transcript = try session.run(pcm, options: options)
            return Result(
                text: Self.clean(transcript.text),
                language: transcript.language,
                elapsed: Date().timeIntervalSince(started)
            )
        } catch let error as TranscribeError {
            // outputRepetition / outputTruncated / aborted 都是「带 partial 的软错误」：
            // 静音或杂音时模型会重复输出，官方会停解码并把已解出的部分放在 partial 里。
            // 有可用文字就当成功，否则继续抛。
            if let transcript = error.partial {
                let text = Self.clean(transcript.text)
                log.info("解码提前结束（\(error, privacy: .public)），原始输出：\(transcript.rawText, privacy: .public)")
                // 静音/噪音时 text 会是空，交给上层当「没听清」，不算失败
                return Result(text: text, language: transcript.language,
                              elapsed: Date().timeIntervalSince(started))
            }
            throw error
        }
    }
}
