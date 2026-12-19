import Darwin
import Foundation
import Observation
import OSLog

/// 历史保留期
enum ClipRetention: String, Codable, CaseIterable, Identifiable {
    case week
    case month
    case quarter
    case halfYear
    case year
    case forever

    var id: String { rawValue }

    var title: String {
        switch self {
        case .week: "1 周"
        case .month: "1 个月"
        case .quarter: "1 季度"
        case .halfYear: "半年"
        case .year: "1 年"
        case .forever: "无限制"
        }
    }

    /// 保留时长；无限制为 nil。按 30 天/月、365 天/年估算。
    var interval: TimeInterval? {
        switch self {
        case .week: 7 * 86_400
        case .month: 30 * 86_400
        case .quarter: 90 * 86_400
        case .halfYear: 182 * 86_400
        case .year: 365 * 86_400
        case .forever: nil
        }
    }

    func cutoff(now: Date = Date()) -> Date? {
        interval.map { now.addingTimeInterval(-$0) }
    }
}

/// 索引文件的外层结构：带版本号，结构真要改时才有地方做迁移。
private struct IndexFile: Codable {
    var version: Int
    var items: [ClipItem]
}

/// 剪贴板历史存储：`<root>/index.json` + `<root>/<uuid>.<ext>` 载荷文件。
@MainActor
@Observable
final class ClipboardStore {
    /// 正文索引前 N 个字符（新记录生效；配合内存预折叠缓存保证检索毫秒级响应）
    static let searchTextLimit = 2000
    static let previewLimit = 120
    /// index.json 的结构版本（写盘用；读盘兼容旧版，见 load()）
    nonisolated static let indexVersion = 1

    private(set) var items: [ClipItem] = []
    /// 每次 items 变动自增，供列表视图做 O(1) 查询结果缓存校验
    private(set) var revision: UInt64 = 0
    /// 真正占用磁盘的字节数（文件引用不计入），O(1) 缓存
    private(set) var storedBytes: Int = 0
    /// 各类型条目计数，O(1) 缓存，避免每次重绘全量遍历 4 遍
    private var kindCounts: [ClipKind: Int] = [:]
    /// 内存预折叠 UTF-8 搜索索引（不落盘），配合 memmem 实现 3000+ 条历史毫秒级检索
    private var foldedCache: [UUID: [UInt8]] = [:]

    let root: URL
    private let indexURL: URL
    private let logger = Logger(subsystem: "com.mymy.macq", category: "clipboard")
    private let ioQueue = DispatchQueue(label: "com.mymy.macq.clipboard.io", qos: .utility)
    private var saveTask: Task<Void, Never>?

    init(root: URL = ClipboardStore.defaultRoot()) {
        self.root = root
        indexURL = root.appendingPathComponent("index.json")
        load()
    }

    nonisolated static func defaultRoot() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("macq/Clipboard", isDirectory: true)
    }

    func payloadURL(_ item: ClipItem) -> URL? {
        item.payload.map { root.appendingPathComponent($0) }
    }

    func count(kind: ClipKind) -> Int {
        kindCounts[kind] ?? 0
    }

    /// 供 ClipboardMonitor 落盘前先判重，避免重复大文件/大图白写一次磁盘再删掉。
    func touchIfDuplicate(fingerprint: String, usedAt: Date) -> Bool {
        guard let index = items.firstIndex(where: { $0.fingerprint == fingerprint }) else { return false }
        var existing = items.remove(at: index)
        existing.usedAt = usedAt
        insertOrdered(existing)
        bumpRevision()
        save()
        return true
    }

    // MARK: - 读写

    /// 记录一条内容，重复内容只刷新时间；随后按上限/保留期清理。
    func insert(_ item: ClipItem, maxBytes: Int, retention: ClipRetention) {
        if let index = items.firstIndex(where: { $0.fingerprint == item.fingerprint }) {
            var existing = items.remove(at: index)
            // 内容相同：保留已有载荷，丢掉刚写的那份
            if let payload = item.payload, payload != existing.payload {
                try? FileManager.default.removeItem(at: root.appendingPathComponent(payload))
            }
            existing.usedAt = item.usedAt
            insertOrdered(existing)
        } else {
            insertOrdered(item)
            cacheFolded(for: item)
        }
        rebuildStats()
        if !applyEnforce(maxBytes: maxBytes, retention: retention) {
            bumpRevision()
        }
        save()
    }

    /// 复用：刷新时间为最新
    func touch(_ item: ClipItem) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        var updated = items.remove(at: index)
        updated.usedAt = Date()
        items.insert(updated, at: 0)
        bumpRevision()
        save()
    }

    func delete(_ ids: Set<UUID>) {
        let removed = items.filter { ids.contains($0.id) }
        guard !removed.isEmpty else { return }
        items.removeAll { ids.contains($0.id) }
        for item in removed { foldedCache.removeValue(forKey: item.id) }
        removePayloads(removed)
        rebuildStats()
        bumpRevision()
        save()
    }

    func clear() {
        let removed = items
        items = []
        foldedCache.removeAll()
        removePayloads(removed)
        rebuildStats()
        bumpRevision()
        save()
    }

    /// 按类型 + 关键字过滤（支持空格分隔多关键词同时匹配）；limit 用于分页加载。
    func query(kind: ClipKind? = nil, text: String = "", limit: Int = .max) -> [ClipItem] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens: [[UInt8]] = trimmed.isEmpty
            ? []
            : Self.fold(trimmed)
                .split(whereSeparator: \.isWhitespace)
                .map { Array($0.utf8) }
        var result: [ClipItem] = []
        if limit < .max { result.reserveCapacity(min(limit, items.count)) }
        for item in items {
            if let kind, item.kind != kind { continue }
            if !tokens.isEmpty {
                let haystack = foldedCache[item.id] ?? Self.foldUTF8(item.searchText.isEmpty ? item.preview : item.searchText)
                var matched = true
                for token in tokens {
                    if !Self.containsUTF8(haystack, needle: token) {
                        matched = false
                        break
                    }
                }
                if !matched { continue }
            }
            result.append(item)
            if result.count >= limit { break }
        }
        return result
    }

    // MARK: - 清理

    /// 淘汰超期与超量的条目（从最旧开始）
    func enforce(maxBytes: Int, retention: ClipRetention, now: Date = Date()) {
        guard applyEnforce(maxBytes: maxBytes, retention: retention, now: now) else { return }
        save()
    }

    @discardableResult
    private func applyEnforce(maxBytes: Int, retention: ClipRetention, now: Date = Date()) -> Bool {
        var kept: [ClipItem] = []
        var removed: [ClipItem] = []

        for item in items {
            if let cutoff = retention.cutoff(now: now), item.usedAt < cutoff {
                removed.append(item)
            } else {
                kept.append(item)
            }
        }

        // 只有真正落盘的条目参与占用淘汰（文件引用不占空间，不该因为它被删）
        var bytes = kept.reduce(0) { $0 + ($1.payload == nil ? 0 : $1.size) }
        while bytes > maxBytes {
            guard let index = kept.lastIndex(where: { $0.payload != nil }) else { break }
            bytes -= kept[index].size
            removed.append(kept.remove(at: index))
        }

        guard !removed.isEmpty else { return false }
        items = kept
        for item in removed { foldedCache.removeValue(forKey: item.id) }
        removePayloads(removed)
        rebuildStats()
        bumpRevision()
        logger.info("清理剪贴板历史 \(removed.count) 条，剩余 \(kept.count) 条")
        return true
    }

    private func removePayloads(_ items: [ClipItem]) {
        for item in items {
            guard let payload = item.payload else { continue }
            try? FileManager.default.removeItem(at: root.appendingPathComponent(payload))
        }
    }

    // MARK: - 内存索引与统计

    private func insertOrdered(_ item: ClipItem) {
        if let pos = items.firstIndex(where: { item.usedAt >= $0.usedAt }) {
            items.insert(item, at: pos)
        } else {
            items.append(item)
        }
    }

    private func rebuildStats() {
        var counts: [ClipKind: Int] = [:]
        var bytes = 0
        for item in items {
            counts[item.kind, default: 0] += 1
            if item.payload != nil { bytes += item.size }
        }
        kindCounts = counts
        storedBytes = bytes
    }

    private func rebuildFoldedCache() {
        var cache: [UUID: [UInt8]] = [:]
        cache.reserveCapacity(items.count)
        for item in items {
            let source = item.searchText.isEmpty ? item.preview : item.searchText
            cache[item.id] = Self.foldUTF8(source)
        }
        foldedCache = cache
    }

    private func cacheFolded(for item: ClipItem) {
        let source = item.searchText.isEmpty ? item.preview : item.searchText
        foldedCache[item.id] = Self.foldUTF8(source)
    }

    private func bumpRevision() {
        revision &+= 1
    }

    private static func foldUTF8(_ text: String) -> [UInt8] {
        Array(fold(text).utf8)
    }

    private static func containsUTF8(_ haystack: [UInt8], needle: [UInt8]) -> Bool {
        guard !needle.isEmpty else { return true }
        guard haystack.count >= needle.count else { return false }
        return haystack.withUnsafeBufferPointer { h in
            needle.withUnsafeBufferPointer { n in
                guard let hp = h.baseAddress, let np = n.baseAddress else { return false }
                return memmem(hp, h.count, np, n.count) != nil
            }
        }
    }

    /// 预折叠字符串：纯 ASCII 走极速小写，含非 ASCII 时折叠大小写与音标，供 UTF-8 快速子串匹配。
    private static func fold(_ text: String) -> String {
        if text.utf8.allSatisfy({ $0 < 128 }) {
            return text.lowercased()
        }
        return text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    // MARK: - 落盘

    /// 防抖异步写入（编码与原子写盘在后台串行队列执行，不阻塞主线程）；退出前用 flush() 同步落盘。
    private func save() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            self.writeAsync()
        }
    }

    func flush() {
        saveTask?.cancel()
        saveTask = nil
        let snapshot = items
        let root = self.root
        let indexURL = self.indexURL
        let logger = self.logger
        ioQueue.sync {
            Self.writeSnapshot(snapshot, root: root, indexURL: indexURL, logger: logger)
        }
    }

    private func writeAsync() {
        let snapshot = items
        let root = self.root
        let indexURL = self.indexURL
        let logger = self.logger
        ioQueue.async {
            Self.writeSnapshot(snapshot, root: root, indexURL: indexURL, logger: logger)
        }
    }

    private nonisolated static func writeSnapshot(_ snapshot: [ClipItem], root: URL, indexURL: URL, logger: Logger) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let data = try encoder.encode(IndexFile(version: Self.indexVersion, items: snapshot))
            try data.write(to: indexURL, options: .atomic)
        } catch {
            logger.error("写入剪贴板索引失败：\(error.localizedDescription)")
        }
    }

    private func load() {
        let manager = FileManager.default
        try? manager.createDirectory(at: root, withIntermediateDirectories: true)

        guard let data = try? Data(contentsOf: indexURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // 先按带版本的新格式读；失败则兼容旧版裸数组（ClipItem 本身容错，缺字段不致命）
        let file = try? decoder.decode(IndexFile.self, from: data)
        let decoded = file?.items ?? (try? decoder.decode([ClipItem].self, from: data))
        guard let decoded else {
            logger.error("剪贴板索引损坏，从空历史开始（载荷文件保留）")
            return
        }
        if let version = file?.version, version > Self.indexVersion {
            logger.error("索引版本 \(version) 高于当前支持的 \(Self.indexVersion)，可能有字段读不出来")
        }
        // 丢掉载荷已丢失的条目
        items = decoded.filter { item in
            guard let payload = item.payload else { return true }
            return manager.fileExists(atPath: root.appendingPathComponent(payload).path)
        }
        items.sort { $0.usedAt > $1.usedAt }
        rebuildStats()
        rebuildFoldedCache()
        bumpRevision()
        cleanOrphans()
    }

    /// 删掉索引里已经没有的载荷文件
    private func cleanOrphans() {
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(atPath: root.path) else { return }
        let referenced = Set(items.compactMap(\.payload))
        for file in files where file != indexURL.lastPathComponent && !referenced.contains(file) {
            try? manager.removeItem(at: root.appendingPathComponent(file))
        }
    }
}
