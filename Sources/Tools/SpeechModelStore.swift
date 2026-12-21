import Foundation
import CryptoKit
import Observation
import TranscribeCpp

/// 模型权重下载器：Hugging Face 直链优先，失败依次回落官方镜像。
///
/// 状态按文件名记（states[filename]），行内直接读，进度不会串到别的模型上。
@MainActor
@Observable
final class SpeechModelStore {
    enum State: Equatable {
        case idle
        case downloading(Double)
        case verifying
        case failed(String)
    }

    private(set) var states: [String: State] = [:]

    /// 已下载字节数（只给界面显示，不参与逻辑）
    private(set) var bytes: [String: Int64] = [:]

    /// 当前下载速度（字节/秒，滚动平均，只给界面显示）
    private(set) var speeds: [String: Int64] = [:]

    /// 算速度用的上一次采样
    private var samples: [String: (bytes: Int64, time: TimeInterval)] = [:]

    private var running: [String: Download] = [:]

    func state(of file: SpeechModel.File) -> State {
        states[file.filename] ?? .idle
    }

    func progress(of file: SpeechModel.File) -> Double? {
        if case .downloading(let p) = state(of: file) { return p }
        return nil
    }

    /// 下载一个量化文件到 destination，完成后按清单里的 sha256 校验。
    /// - Parameter completion: 成功落盘后回调（界面用来顺手选中刚下好的模型）
    func download(
        model: SpeechModel,
        file: SpeechModel.File,
        mirrors: [String],
        source: SpeechDownloadSource = .china,
        to destination: URL,
        completion: (@MainActor () -> Void)? = nil
    ) {
        guard running[file.filename] == nil else { return }
        states[file.filename] = .downloading(0)
        bytes[file.filename] = 0
        speeds[file.filename] = 0
        samples[file.filename] = nil

        let name = file.filename
        let download = Download()
        running[name] = download

        download.task = Task { [weak self] in
            do {
                try await self?.fetch(model: model, file: file, mirrors: mirrors, source: source, to: destination, owner: download)
                guard let self, self.running[name] === download else { return }
                self.states[name] = .idle
                self.bytes[name] = 0
                self.speeds[name] = 0
                self.samples[name] = nil
                self.running[name] = nil
                completion?()
            } catch is CancellationError {
                guard let self, self.running[name] === download else { return }
                let partial = destination.appendingPathExtension("part")
                try? FileManager.default.removeItem(at: partial)
                SpeechChunkedDownload.cleanup(partial: partial)
                self.states[name] = .idle
                self.bytes[name] = 0
                self.speeds[name] = 0
                self.samples[name] = nil
                self.running[name] = nil
            } catch {
                guard let self, self.running[name] === download else { return }
                self.states[name] = .failed(Self.describe(error))
                self.speeds[name] = 0
                self.samples[name] = nil
                self.running[name] = nil
            }
        }
    }

    func cancel(_ file: SpeechModel.File, partial: URL? = nil) {
        let name = file.filename
        running[name]?.cancel()
        running[name] = nil
        if let partial {
            try? FileManager.default.removeItem(at: partial)
            SpeechChunkedDownload.cleanup(partial: partial)
        }
        states[name] = .idle
        bytes[name] = 0
        speeds[name] = 0
        samples[name] = nil
    }

    /// 删除已下载的权重与所有残留临时分片（可重新下载，不弹二次确认）
    func delete(_ file: SpeechModel.File, at destination: URL) {
        let partial = destination.appendingPathExtension("part")
        cancel(file, partial: partial)
        try? FileManager.default.removeItem(at: destination)
        states[file.filename] = .idle
    }

    // MARK: - 实际下载

    /// 一次下载的中转对象：既能让界面取消，也能让 delegate 找到底层 task
    final class Download {
        fileprivate var task: Task<Void, Never>?
        fileprivate var transfer: TransferDelegate?

        func cancel() {
            task?.cancel()
            transfer?.cancel()
        }
    }

    private func fetch(
        model: SpeechModel,
        file: SpeechModel.File,
        mirrors: [String],
        source: SpeechDownloadSource,
        to destination: URL,
        owner: Download
    ) async throws {
        var candidates: [URL] = []
        // 国内镜像优先：hf-mirror.com 与官方同一套路径规则（id/resolve/revision/文件名）
        if source == .china, let mirror = model.mirroredURL(for: file, base: SpeechDownloadSource.chinaBase) {
            candidates.append(mirror)
        }
        if let direct = model.downloadURL(for: file) { candidates.append(direct) }
        for mirror in mirrors {
            let base = mirror.hasSuffix("/") ? mirror : mirror + "/"
            if let url = URL(string: base + file.filename) { candidates.append(url) }
        }

        // 每个地址试两种走法：先直连（国内镜像直连快 20 倍），再退回系统代理（翻墙场景）
        var lastError: Error = TranscribeError.invalidArgument(AppLanguage.localized("没有可用的下载地址"))
        for url in candidates {
            for bypassProxy in [true, false] {
                try Task.checkCancellation()
                do {
                    try await transfer(file: file, from: url, to: destination, bypassProxy: bypassProxy, owner: owner)
                    return
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastError = error
                }
            }
        }
        throw lastError
    }

    private func transfer(
        file: SpeechModel.File,
        from url: URL,
        to destination: URL,
        bypassProxy: Bool,
        owner: Download
    ) async throws {
        let name = file.filename
        let partial = destination.appendingPathExtension("part")

        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        // 大文件走 8 路并行 Range；小文件或服务器不支持 Range 时退回单流
        let parallelSession = SpeechChunkedDownload.session(bypassProxy: bypassProxy)
        defer { parallelSession.finishTasksAndInvalidate() }

        if FileManager.default.fileExists(atPath: partial.path) == false,
           Int64(file.sizeBytes) >= SpeechChunkedDownload.minBytes,
           let probe = await SpeechChunkedDownload.probe(url, session: parallelSession),
           probe.ranged, probe.total > 0 {
            // 保留已完成的 .chunkN 以便换源或重试时断点续传；仅在取消或校验失败时清分片
            try await SpeechChunkedDownload.run(
                url: url, partial: partial, total: probe.total, session: parallelSession
            ) { [weak self] written, total in
                Task { @MainActor in
                    guard let self, self.running[name] === owner else { return }
                    self.recordProgress(name: name, fraction: Double(written) / Double(max(total, 1)), written: written)
                }
            }
            guard running[name] === owner else { throw CancellationError() }
            states[name] = .verifying
            speeds[name] = 0
            samples[name] = nil
            try await Self.verifySHA256(of: partial, expected: file.sha256)
            SpeechChunkedDownload.cleanup(partial: partial)
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: partial, to: destination)
            return
        }

        // 已有半截文件就断点续传
        var existing: Int64 = 0
        if let attributes = try? FileManager.default.attributesOfItem(atPath: partial.path),
           let size = attributes[.size] as? Int64 {
            existing = size
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        if existing > 0 {
            request.setValue("bytes=" + String(existing) + "-", forHTTPHeaderField: "Range")
        }

        let delegate = TransferDelegate(
            partial: partial,
            existing: existing,
            totalBytes: Int64(file.sizeBytes)
        ) { [weak self] fraction, written in
            Task { @MainActor in
                guard let self, self.running[name] === owner else { return }
                self.recordProgress(name: name, fraction: fraction, written: written)
            }
        }
        owner.transfer = delegate

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        if bypassProxy { config.connectionProxyDictionary = [:] }
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        // 注意：必须用经典的 downloadTask + resume()。
        // async 版 download(for:delegate:) 在这里（系统 SOCKS 代理环境）收不到 didWriteData，
        // 进度会一直停在 0%，所以走老接口。
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                delegate.attach(continuation)
                let task = session.downloadTask(with: request)
                delegate.own(task)
                task.resume()
            }
        } onCancel: {
            delegate.cancel()
        }

        guard running[name] === owner else { throw CancellationError() }
        states[name] = .verifying
        speeds[name] = 0
        samples[name] = nil
        try await Self.verifySHA256(of: partial, expected: file.sha256)

        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: partial, to: destination)
    }

    /// 记录进度并估算速度（0.5 秒一次采样，指数平滑，避免数字乱跳）
    private func recordProgress(name: String, fraction: Double, written: Int64) {
        states[name] = .downloading(fraction)
        bytes[name] = written

        let now = Date().timeIntervalSince1970
        guard let sample = samples[name] else {
            samples[name] = (written, now)
            return
        }
        let elapsed = now - sample.time
        guard elapsed >= 0.5 else { return }

        let instant = Double(written - sample.bytes) / elapsed
        let previous = Double(speeds[name] ?? 0)
        let smoothed = previous > 0 ? previous * 0.6 + instant * 0.4 : instant
        speeds[name] = Int64(max(0, smoothed))
        samples[name] = (written, now)
    }

    /// 分块算 sha256，2GB 级权重也不会把内存吃满
    private static func verifySHA256(of url: URL, expected: String) async throws {
        let digest = try await Task.detached(priority: .utility) { () -> String in
            var hasher = SHA256()
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty {
                try Task.checkCancellation()
                hasher.update(data: chunk)
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }.value

        if digest.caseInsensitiveCompare(expected) != .orderedSame {
            try? FileManager.default.removeItem(at: url)
            SpeechChunkedDownload.cleanup(partial: url)
            throw TranscribeError.invalidArgument(AppLanguage.localized("校验失败，文件已删除"))
        }
    }

    private static func describe(_ error: Error) -> String {
        if let error = error as? TranscribeError, case .invalidArgument(let text) = error { return text }
        let ns = error as NSError
        if ns.code == NSURLErrorCancelled { return AppLanguage.localized("已取消") }
        switch ns.code {
        case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost: return AppLanguage.localized("网络断开")
        case NSURLErrorTimedOut: return AppLanguage.localized("连接超时")
        case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost: return AppLanguage.localized("连不上服务器")
        default: return ns.localizedDescription
        }
    }
}

/// 下载任务的 delegate：报进度、落地到 .part、把结果回传给 continuation。
final class TransferDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let partial: URL
    private let existing: Int64
    private let totalBytes: Int64
    private let appending: Bool
    private let onProgress: @Sendable (Double, Int64) -> Void

    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var task: URLSessionDownloadTask?
    private var finished = false

    init(
        partial: URL,
        existing: Int64,
        totalBytes: Int64,
        onProgress: @escaping @Sendable (Double, Int64) -> Void
    ) {
        self.partial = partial
        self.existing = existing
        self.totalBytes = totalBytes
        self.appending = existing > 0
        self.onProgress = onProgress
    }

    func attach(_ continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func own(_ task: URLSessionDownloadTask) {
        lock.lock()
        self.task = task
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    // MARK: - URLSessionDownloadDelegate

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        // 仅在服务器真正返回 206 Partial Content 时才把 existing 计入已下载字节，防 200 重传时进度偏大
        let baseOffset: Int64 = (appending && (downloadTask.response as? HTTPURLResponse)?.statusCode == 206) ? existing : 0
        // 服务器可能不给长度（透传时为 -1），用清单体积兜底
        let total = totalBytes > 0 ? totalBytes : totalBytesWritten + baseOffset
        guard total > 0 else { return }
        let written = baseOffset + totalBytesWritten
        let fraction = min(1, max(0, Double(written) / Double(total)))
        onProgress(fraction, written)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        do {
            let http = downloadTask.response as? HTTPURLResponse
            if let http, !(200...299).contains(http.statusCode) {
                throw TranscribeError.invalidArgument("HTTP " + String(http.statusCode))
            }
            // 仅在服务器真正返回 206 Partial Content 时才追加；返回 200 整文件时直接覆盖，防文件翻倍
            let shouldAppend = appending && (http?.statusCode == 206)
            try Self.merge(temp: location, into: partial, appending: shouldAppend)
            resume(returning: nil)
        } catch {
            resume(returning: error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // 取消要转成 CancellationError，让上层按「用户取消」处理
        if let error {
            let ns = error as NSError
            resume(returning: ns.code == NSURLErrorCancelled ? CancellationError() : error)
        } else {
            resume(returning: nil)
        }
    }

    // MARK: - 内部

    private func resume(returning error: Error?) {
        lock.lock()
        guard !finished, let continuation else {
            lock.unlock()
            return
        }
        finished = true
        self.continuation = nil
        lock.unlock()

        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }

    private static func merge(temp: URL, into partial: URL, appending: Bool) throws {
        if !appending || !FileManager.default.fileExists(atPath: partial.path) {
            if FileManager.default.fileExists(atPath: partial.path) {
                try FileManager.default.removeItem(at: partial)
            }
            try FileManager.default.moveItem(at: temp, to: partial)
            return
        }
        let handle = try FileHandle(forWritingTo: partial)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let source = try FileHandle(forReadingFrom: temp)
        defer { try? source.close() }
        while let chunk = try source.read(upToCount: 4 << 20), !chunk.isEmpty {
            try handle.write(contentsOf: chunk)
        }
        try FileManager.default.removeItem(at: temp)
    }
}
