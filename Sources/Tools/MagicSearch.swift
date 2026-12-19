import AppKit
import Carbon.HIToolbox
import Observation
import OSLog

// MARK: - 取消标志

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }
}

/// POSIX realpath：Foundation 的 resolvingSymlinksInPath 不解析 /tmp 这类顶层符号链接，
/// 导致增量刷新时目录名对不上索引里记录的路径。
private func canonicalPath(_ url: URL) -> String {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard realpath(url.path, &buffer) != nil else { return url.path }
    return String(cString: buffer)
}

// MARK: - 索引容器

/// 一把锁罩住整个索引：搜索持锁 2ms 左右，扫盘/增量在锁外建好再换入。
final class SearchStore: @unchecked Sendable {
    private let lock = NSLock()
    private var index = SearchIndex()

    func search(_ text: String, limit: Int) -> [SearchHit] {
        lock.lock(); defer { lock.unlock() }
        return index.search(text, limit: limit)
    }

    func install(_ newIndex: SearchIndex) {
        lock.lock(); index = newIndex; lock.unlock()
    }

    var stats: (records: Int, names: Int, bytes: Int) {
        lock.lock(); defer { lock.unlock() }
        return (index.liveCount, index.nameCount, index.estimatedBytes)
    }

    /// 增量刷新：先删掉目录里已经消失的记录，再补新出现的。
    /// 返回新增条数；-1 表示变更面太大，建议整体重建。
    ///
    /// excluded 必须和全量扫描用同一套排除规则（~/Library、~/.Trash），
    /// 否则 FSEvents 会把 ~/Library 里天天变的几万个文件灌进索引。
    func apply(_ changes: [String], excluded: [String] = [], skipHidden: Bool = false) -> Int {
        let manager = FileManager.default
        var directories: Set<String> = []
        var missing: [String] = []

        for path in changes {
            if !excluded.isEmpty,
               excluded.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { continue }
            // 枚举器给出的路径是解析过符号链接的（/tmp → /private/tmp），这里必须对齐。
            // 只能解析**父目录**：已经删掉的文件路径 resolvingSymlinksInPath 不再解析符号链接。
            let url = URL(fileURLWithPath: path)
            let resolvedParent = canonicalPath(url.deletingLastPathComponent())
            let resolved = resolvedParent.hasSuffix("/") ? resolvedParent + url.lastPathComponent
                                                          : resolvedParent + "/" + url.lastPathComponent
            if !manager.fileExists(atPath: path) { missing.append(resolved) }
            directories.insert(resolvedParent)
        }
        guard !directories.isEmpty else { return 0 }
        guard directories.count <= 64 else { return -1 }

        // 锁只罩住索引操作：目录读取是磁盘 I/O，放在锁外，否则搜索会被卡住
        lock.lock()
        let live = index.liveNames(inParents: directories)
        lock.unlock()

        var enumerationOptions: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if skipHidden { enumerationOptions.insert(.skipsHiddenFiles) }

        var vanished: [String: Set<String>] = [:]
        var additions: [URL] = []

        for directory in directories {
            let urls = (try? manager.contentsOfDirectory(
                at: URL(fileURLWithPath: directory),
                includingPropertiesForKeys: Array(SearchScanner.resourceKeys),
                options: enumerationOptions
            )) ?? []
            let existing = live[directory] ?? []
            let present = Set(urls.map { $0.lastPathComponent })
            let gone = existing.subtracting(present)
            if !gone.isEmpty { vanished[directory] = gone }
            for url in urls where !existing.contains(url.lastPathComponent) {
                additions.append(url)
            }
        }

        lock.lock(); defer { lock.unlock() }
        index.removeRecords(entries: vanished, subtreePrefixes: missing)
        for url in additions {
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDirectory {
                // 移入/新建的目录必须连子孙一起扫。重命名文件夹时旧子树的记录
                // 已被上面按前缀删掉，不递归就等于把里面所有文件丢光。
                let subtreeOptions = SearchScanOptions(
                    roots: [url],
                    includeHidden: !skipHidden,
                    includeLibrary: true,
                    extraExcludedPrefixes: excluded
                )
                _ = SearchScanner.scan(subtreeOptions, into: index, isCancelled: { false })
            } else {
                _ = SearchScanner.append(url: url, into: index)
            }
        }
        index.compactIfNeeded()
        return additions.count
    }

    /// 分批应用：一次变更几百个目录时，单批超过 64 个会被判成"变更面太大"而
    /// 退化成 14 秒全量重建，分批后每条路径都还有机会走增量。
    func applyBatched(_ changes: [String], excluded: [String], skipHidden: Bool, chunk: Int = 40) -> Int {
        var added = 0
        var start = changes.startIndex
        while start < changes.endIndex {
            let end = changes.index(start, offsetBy: chunk, limitedBy: changes.endIndex) ?? changes.endIndex
            let result = apply(Array(changes[start..<end]), excluded: excluded, skipHidden: skipHidden)
            if result < 0 { return -1 }
            added += result
            start = end
        }
        return added
    }
}

// MARK: - 魔法搜索

@MainActor
@Observable
final class MagicSearch: ToggleableTool {
    static let shared = MagicSearch()

    enum Phase: Equatable {
        case idle
        case loading
        case scanning(Int)
        case ready

        var isBusy: Bool {
            switch self {
            case .loading, .scanning: return true
            case .idle, .ready: return false
            }
        }
    }

    /// 全局快捷键默认 ⌥⌘Space（组合键走 Carbon，不需要任何权限）
    static let defaultTrigger = HotKeyTrigger.combo(KeyCombo(
        keyCode: UInt32(kVK_Space),
        carbonModifiers: UInt32(cmdKey | optionKey),
        display: "⌥⌘Space"
    ))

    var enabled: Bool {
        didSet {
            settings.set(enabled, "enabled")
            sync()
        }
    }

    var trigger: HotKeyTrigger {
        didSet {
            saveTrigger()
            registerHotKey()
        }
    }

    var includeLibrary: Bool {
        didSet {
            settings.set(includeLibrary, "includeLibrary")
            guard enabled else { return }
            rebuild()
        }
    }

    private(set) var phase: Phase = .idle
    private(set) var indexedCount = 0
    private(set) var indexBytes = 0
    private(set) var indexedAt: Date?
    private(set) var triggerFailure: String?
    private(set) var palette: SearchPaletteWindow?

    let recorder = HotKeyRecorder()
    let store = SearchStore()

    private let settings: ToolSettings
    private let hotKey = GlobalHotKey()
    private let doubleTap = ModifierDoubleTapMonitor()
    private let watcher = FSEventsWatcher()
    private let queue = DispatchQueue(label: "com.mymy.macq.magicsearch.index", qos: .utility)
    private let logger = Logger(subsystem: "com.mymy.macq", category: "magicsearch")

    private var scanGeneration = 0
    private var currentCancel: CancelFlag?
    private var pendingChanges: Set<String> = []
    private var changeWorkItem: DispatchWorkItem?

    init(settings: ToolSettings? = nil) {
        let settings = settings ?? ToolSettings(tool: "magicSearch", schema: 1)
        self.settings = settings
        enabled = settings.bool("enabled", false)
        includeLibrary = settings.bool("includeLibrary", false)
        trigger = Self.loadTrigger(settings.data("trigger")) ?? Self.defaultTrigger

        hotKey.onFire = { [weak self] in self?.fire() }
        doubleTap.onFire = { [weak self] in self?.fire() }
        watcher.onPaths = { [weak self] paths, needsRescan in
            self?.collect(paths, needsRescan: needsRescan)
        }

        sync()
    }

    // MARK: 开关

    private func sync() {
        if enabled {
            registerHotKey()
            if phase == .idle { loadOrScan() }
            if phase == .ready { startWatching() }
        } else {
            hotKey.unregister()
            doubleTap.stop()
            watcher.stop()
            currentCancel?.cancel()
            currentCancel = nil
            // 扫描被取消后没人再把 phase 改回来，这里补一刀：
            // 否则关掉开关再打开时会永远停在"正在建立索引"，索引永远不加载
            if phase.isBusy { phase = .idle }
            hidePalette()
        }
        logger.info("魔法搜索已启用=\(self.enabled, privacy: .public) 状态=\(String(describing: self.phase), privacy: .public)")
    }

    private func registerHotKey() {
        hotKey.unregister()
        doubleTap.stop()
        guard enabled else { return }

        switch trigger {
        case .combo(let combo):
            if hotKey.register(combo) {
                triggerFailure = nil
            } else {
                triggerFailure = AppLanguage.localized("这个组合被其它 app 占用了，换一个")
                logger.error("全局快捷键注册失败：\(combo.display, privacy: .public)")
            }
        case .doubleTap(let modifier):
            if doubleTap.start(modifier), SystemPermissions.trusted {
                triggerFailure = nil
            } else {
                triggerFailure = SystemPermissions.failureHint
            }
        }
    }

    private func fire() {
        guard enabled else { return }
        guard !recorder.isRecording else { return }
        showPalette()
    }

    // MARK: 索引生命周期

    var roots: [URL] {
        [FileManager.default.homeDirectoryForCurrentUser,
         URL(fileURLWithPath: "/Applications", isDirectory: true)]
    }

    func loadOrScan() {
        guard enabled, !phase.isBusy else { return }
        phase = .loading
        let store = self.store

        queue.async { [weak self] in
            let cacheURL = SearchIndexCache.defaultURL
            if let cached = SearchIndexCache.load(from: cacheURL) {
                // 从上次建索引的位置补发事件（App 没运行期间的文件变动），
                // 否则关机一晚上再打开，新建的文件一个都搜不到
                let since = SearchIndexCache.loadEventId()
                    ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
                store.install(cached)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.refreshStats()
                    self.phase = .ready
                    self.indexedAt = Date()
                    self.startWatching(since: since)
                }
            } else {
                DispatchQueue.main.async { self?.rebuild() }
            }
        }
    }

    func rebuild() {
        guard enabled else { return }
        scanGeneration += 1
        let generation = scanGeneration
        currentCancel?.cancel()
        let flag = CancelFlag()
        currentCancel = flag
        phase = .scanning(0)

        let options = SearchScanOptions(roots: roots, includeLibrary: includeLibrary)
        let store = self.store
        let logger = self.logger
        // 记下扫描开始时的位置：扫完从这里接上，扫描期间发生的变动也能补到
        let scanStartEventId = FSEventsGetCurrentEventId()

        queue.async { [weak self] in
            let started = Date()
            let index = SearchIndex()
            var lastReport = Date.distantPast
            _ = SearchScanner.scan(options, into: index, progress: { files in
                let now = Date()
                guard now.timeIntervalSince(lastReport) > 0.25 else { return }
                lastReport = now
                DispatchQueue.main.async {
                    guard let self, self.scanGeneration == generation else { return }
                    self.phase = .scanning(files)
                }
            }, isCancelled: { flag.isCancelled })

            guard !flag.isCancelled else { return }
            try? SearchIndexCache.save(index, to: SearchIndexCache.defaultURL)
            SearchIndexCache.saveEventId(scanStartEventId)
            store.install(index)
            logger.info("索引重建完成：\(index.recordCount) 条，用时 \(Date().timeIntervalSince(started), privacy: .public) 秒")

            DispatchQueue.main.async {
                guard let self, self.scanGeneration == generation else { return }
                self.refreshStats()
                self.phase = .ready
                self.indexedAt = Date()
                self.startWatching(since: scanStartEventId)
            }
        }
    }

    private func refreshStats() {
        let stats = store.stats
        indexedCount = stats.records
        indexBytes = stats.bytes
    }

    // MARK: 增量

    private func startWatching(since eventId: FSEventStreamEventId =
                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow)) {
        watcher.start(paths: roots.map { $0.path }, since: eventId)
    }

    private func collect(_ paths: [String], needsRescan: Bool = false) {
        guard enabled, phase == .ready else { return }
        if needsRescan {
            // FSEvents 丢了事件（队列溢出 / 内核丢弃），增量已经不可信
            logger.error("FSEvents 事件丢失，改为整体重建")
            rebuild()
            return
        }
        pendingChanges.formUnion(paths)
        if pendingChanges.count > 4000 {
            // 停机久了会一次性补发海量事件，增量不划算
            pendingChanges.removeAll()
            logger.notice("待处理变更超过 4000 条，改为整体重建")
            rebuild()
            return
        }
        changeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.flushChanges() }
        changeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
    }

    private func flushChanges() {
        guard enabled, phase == .ready, !pendingChanges.isEmpty else { return }
        let changes = Array(pendingChanges)
        pendingChanges.removeAll()
        let store = self.store
        let options = SearchScanOptions(roots: roots, includeLibrary: includeLibrary)

        let excluded = SearchScanner.excludedPrefixes(options)
        // 水位线在应用前取：apply 期间的新事件 ID 都比它大，下轮还会补发，不会漏
        let watermark = FSEventsGetCurrentEventId()
        queue.async { [weak self] in
            let added = store.applyBatched(changes, excluded: excluded,
                                           skipHidden: !options.includeHidden)
            if added >= 0 { SearchIndexCache.saveEventId(watermark) }
            DispatchQueue.main.async {
                guard let self else { return }
                if added < 0 {
                    self.rebuild()
                } else {
                    // 只新增时条数才变，但删除同样要让界面上的文件数跟着掉
                    self.refreshStats()
                }
            }
        }
    }

    // MARK: 搜索窗口

    func showPalette() {
        if palette == nil {
            let window = SearchPaletteWindow(search: self)
            window.onFocusLost = { [weak self] in self?.hidePalette() }
            palette = window
        }
        palette?.show()
    }

    func hidePalette() {
        palette?.hide()
    }

    var isPaletteVisible: Bool { palette?.isVisible ?? false }

    var indexSummary: String {
        guard indexedCount > 0 else { return AppLanguage.localized("还没有索引") }
        return "\(indexedCount) " + AppLanguage.localized("个文件") + " · " + SearchHit.sizeText(UInt64(indexBytes))
    }

    var phaseText: String {
        switch phase {
        case .idle: return AppLanguage.localized("空闲")
        case .loading: return AppLanguage.localized("正在读取索引…")
        case .scanning(let files): return String(format: AppLanguage.localized("正在建立索引…已扫描 %d 项"), files)
        case .ready: return AppLanguage.localized("索引就绪")
        }
    }

    // MARK: 快捷键持久化

    private func saveTrigger() {
        guard let data = try? JSONEncoder().encode(trigger) else { return }
        settings.set(data, "trigger")
    }

    private static func loadTrigger(_ data: Data?) -> HotKeyTrigger? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(HotKeyTrigger.self, from: data)
    }

    func resetTrigger() {
        trigger = Self.defaultTrigger
    }
}
