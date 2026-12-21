import Foundation

/// 8 路并行 Range 下载。
///
/// 为什么并行：远距离单条 TCP 流受带宽延迟积限制（Talvio 源码注释里实测
/// 单流 10.1 MB/s、8 流 19.1 MB/s）。大文件拆成 8 MiB 的块，多个连接一起拉，
/// 每块单独落盘成 .chunkN，中断后已完成的块直接跳过。
///
/// 只做传输，sha256 校验和最终改名仍由 SpeechModelStore 负责。
enum SpeechChunkedDownload {
    /// 每块的字节数：够大以摊薄握手与 HF→CDN 跳转的开销，够小以便出错只重传一块
    static let chunkSize: Int64 = 8 << 20
    /// 并发连接数：Talvio 实测 8 路后收益趋于平缓
    static let concurrency = 8
    /// 小于这个体积，并行的准备工作（探测 + 合并）比省下的时间还多
    static let minBytes: Int64 = 16 << 20

    /// 下载用的会话。
    ///
    /// 故意绕开系统代理：实测同一条 hf-mirror 链接，直连 0.41 MB/s、经本机代理
    /// 只有 0.019 MB/s（慢 20 倍）。代理只对「必须翻墙」的源有用，所以由调用方
    /// 决定用直连还是系统会话。
    static func session(bypassProxy: Bool) -> URLSession {
        let config = URLSessionConfiguration.default
        // 30 秒收不到任何数据就换连接重来（CDN 边缘卡死时的常见表现）
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        config.httpMaximumConnectionsPerHost = concurrency
        if bypassProxy {
            // 空字典 = 不使用任何代理，覆盖系统代理设置
            config.connectionProxyDictionary = [:]
        }
        return URLSession(configuration: config)
    }

    /// 探测总大小，顺便确认服务器支持 Range。不支持返回 nil（调用方退回单流）。
    static func probe(_ url: URL, session: URLSession) async -> (total: Int64, ranged: Bool)? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode)
        else { return nil }

        let ranged = http.statusCode == 206
        if let total = http.value(forHTTPHeaderField: "Content-Range")
            .flatMap(totalFromContentRange) {
            return (total, ranged)
        }
        // 没给 Content-Range 时用 Content-Length 兜底
        let length = ranged
            ? Int64(data.count)
            : (http.value(forHTTPHeaderField: "Content-Length").flatMap { Int64($0) } ?? 0)
        if length > 0 { return (length, ranged) }
        return nil
    }

    /// "bytes 0-0/751094240" -> 751094240
    private static func totalFromContentRange(_ header: String) -> Int64? {
        guard let slash = header.lastIndex(of: "/") else { return nil }
        return Int64(header[header.index(after: slash)...].trimmingCharacters(in: .whitespaces))
    }

    /// 分块下载并合并到 partial。onProgress 回传 (已下载字节, 总字节)。
    static func run(
        url: URL,
        partial: URL,
        total: Int64,
        session: URLSession,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        let chunkCount = Int((total + chunkSize - 1) / chunkSize)
        let chunkPaths = (0..<chunkCount).map { chunkPath(partial, $0) }

        // 已完成的块（上次中断留下的）
        var doneBytes: Int64 = 0
        for (index, path) in chunkPaths.enumerated() {
            let expected = sizeOfChunk(index: index, count: chunkCount, total: total)
            if fileSize(path) == expected { doneBytes += expected }
        }
        onProgress(doneBytes, total)

        let counter = Counter(doneBytes)
        try await withThrowingTaskGroup(of: Void.self) { group in
            var pending: [Int] = []
            for index in 0..<chunkCount {
                let expected = sizeOfChunk(index: index, count: chunkCount, total: total)
                if fileSize(chunkPaths[index]) == expected { continue }
                pending.append(index)
            }

            var iterator = pending.makeIterator()
            var inFlight = 0
            while inFlight < concurrency, let index = iterator.next() {
                inFlight += 1
                let path = chunkPaths[index]
                let expected = sizeOfChunk(index: index, count: chunkCount, total: total)
                group.addTask {
                    try await fetchChunk(url: url, index: index, total: total, path: path, session: session)
                    await counter.add(expected, total: total, onProgress)
                }
            }
            // 每完成一块就补一块，保持 8 路常满
            while inFlight > 0 {
                try Task.checkCancellation()
                try await group.next()
                inFlight -= 1
                guard let index = iterator.next() else { continue }
                inFlight += 1
                let path = chunkPaths[index]
                let expected = sizeOfChunk(index: index, count: chunkCount, total: total)
                group.addTask {
                    try await fetchChunk(url: url, index: index, total: total, path: path, session: session)
                    await counter.add(expected, total: total, onProgress)
                }
            }
        }

        // 按顺序合并
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath: partial.path) {
            try FileManager.default.removeItem(at: partial)
        }
        FileManager.default.createFile(atPath: partial.path, contents: nil)
        let handle = try FileHandle(forWritingTo: partial)
        defer { try? handle.close() }
        for (index, path) in chunkPaths.enumerated() {
            try Task.checkCancellation()
            let expected = sizeOfChunk(index: index, count: chunkCount, total: total)
            guard fileSize(path) == expected else {
                throw TransferError.incomplete(chunk: index)
            }
            try {
                let input = try FileHandle(forReadingFrom: path)
                defer { try? input.close() }
                while let block = try input.read(upToCount: 4 << 20), !block.isEmpty {
                    try Task.checkCancellation()
                    try handle.write(contentsOf: block)
                }
            }()
            try? FileManager.default.removeItem(at: path)
        }
    }

    /// 清掉所有分块临时文件
    static func cleanup(partial: URL) {
        let directory = partial.deletingLastPathComponent()
        let prefix = partial.lastPathComponent + ".chunk"
        if let items = try? FileManager.default.contentsOfDirectory(atPath: directory.path) {
            for item in items where item.hasPrefix(prefix) {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(item))
            }
        }
    }

    // MARK: - 单块

    private static func fetchChunk(url: URL, index: Int, total: Int64, path: URL, session: URLSession) async throws {
        let start = Int64(index) * chunkSize
        let end = min(start + chunkSize, total) - 1
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        request.setValue("bytes=" + String(start) + "-" + String(end), forHTTPHeaderField: "Range")

        // 单块最多试 3 次：连接被中途掐断 / 卡死时换个连接往往就正常了
        var lastError: Error = TransferError.badResponse
        for attempt in 0..<3 {
            try Task.checkCancellation()
            do {
                let (data, response) = try await session.data(for: request)
                try Task.checkCancellation()

                guard let http = response as? HTTPURLResponse else { throw TransferError.badResponse }
                // 服务器忽略 Range 会给 200 + 整个文件，此时不能当块写入
                guard http.statusCode == 206 else { throw TransferError.notRanged(status: http.statusCode) }
                guard Int64(data.count) == end - start + 1 else {
                    throw TransferError.incomplete(chunk: index)
                }
                try data.write(to: path, options: .atomic)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if attempt < 2 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
        }
        throw lastError
    }

    private static func sizeOfChunk(index: Int, count: Int, total: Int64) -> Int64 {
        index == count - 1 ? total - Int64(index) * chunkSize : chunkSize
    }

    private static func chunkPath(_ partial: URL, _ index: Int) -> URL {
        URL(fileURLWithPath: partial.path + ".chunk" + String(index))
    }

    private static func fileSize(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
    }

    enum TransferError: LocalizedError {
        case badResponse
        case notRanged(status: Int)
        case incomplete(chunk: Int)

        var errorDescription: String? {
            switch self {
            case .badResponse: return "下载响应异常"
            case .notRanged(let status): return "服务器不支持分块下载（HTTP \(status)）"
            case .incomplete(let chunk): return "第 \(chunk) 块未下完"
            }
        }
    }
}

/// 并行块的进度累加器
private actor Counter {
    private var done: Int64

    init(_ done: Int64) {
        self.done = done
    }

    func add(_ bytes: Int64, total: Int64, _ report: @Sendable (Int64, Int64) -> Void) {
        done += bytes
        report(done, total)
    }
}
