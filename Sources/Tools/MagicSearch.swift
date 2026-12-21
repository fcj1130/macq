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

    func search(_ text: String, filter: SearchFileType? = nil, limit: Int) -> [SearchHit] {
        lock.lock(); defer { lock.unlock() }
        return index.search(text, filter: filter, limit: limit)
    }

    func install(_ newIndex: SearchIndex) {
        lock.lock(); index = newIndex; lock.unlock()
    }

    var stats: (records: Int, names: Int, bytes: Int) {
        lock.lock(); defer { lock.unlock() }
        return (index.liveCount, index.nameCount, index.estimatedBytes)
    }

    /// 极短持锁拷贝一份 CoW 快照，供后台无锁压缩落盘，不阻塞搜索。
    func snapshot() -> SearchIndexSnapshot {
        lock.lock(); defer { lock.unlock() }
        return SearchIndexSnapshot(
            records: index.records,
            names: index.names.strings,
            parents: index.parents.strings,
            extensions: index.extensions.strings
        )
    }

    /// 增量刷新：先删掉目录里已经消失的记录，再补新出现的。
    /// 返回新增条数；-1 表示变更面太大，建议整体重建。
    ///
    /// 与全量扫描保持完全一致的过滤规则：跳过 excluded（~/Library、~/.Trash）、
    /// 隐藏目录祖先（.git/.cache…）及 Package 包内部（.app/Contents…）。
    /// 所有磁盘 I/O（包括新目录子树扫描）全部在锁外完成，写回阶段只做纯内存写入。
    func apply(_ changes: [String],
               roots: [String] = [],
               excluded: [String] = [],
               skipHidden: Bool = false) -> Int {
        let manager = FileManager.default
        var directories: Set<String> = []
        var missing: [String] = []
        var packageCache: [String: Bool] = [:]

        let normalizedRoots = roots.map { root in
            let resolved = canonicalPath(URL(fileURLWithPath: root))
            return resolved.count > 1 && resolved.hasSuffix("/") ? String(resolved.dropLast()) : resolved
        }

        func isWithinRoots(_ dir: String) -> Bool {
            guard !normalizedRoots.isEmpty else { return true }
            return normalizedRoots.contains { dir == $0 || dir.hasPrefix($0 + "/") }
        }

        for path in changes {
            if !excluded.isEmpty,
               excluded.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { continue }
            if skipHidden, SearchScanner.hasHiddenComponent(path: path, under: normalizedRoots) { continue }

            let url = URL(fileURLWithPath: path)
            let resolvedSelf = canonicalPath(url)
            let trimmedSelf = resolvedSelf.count > 1 && resolvedSelf.hasSuffix("/") ? String(resolvedSelf.dropLast()) : resolvedSelf

            // FSEvents 经常上报扫描根目录本身（如 /Users/xxx、/Applications）：
            // 绝不能取它的父目录（/Users 或 /），否则会把整个主目录当成新目录反复重扫导致死循环！
            if normalizedRoots.contains(trimmedSelf) {
                directories.insert(trimmedSelf)
                continue
            }

            // 枚举器给出的路径是解析过符号链接的（/tmp → /private/tmp），这里必须对齐。
            // 只能解析**父目录**：已经删掉的文件路径 resolvingSymlinksInPath 不再解析符号链接。
            let resolvedParent = canonicalPath(url.deletingLastPathComponent())
            guard isWithinRoots(resolvedParent) else { continue }
            if !excluded.isEmpty,
               excluded.contains(where: { resolvedParent == $0 || resolvedParent.hasPrefix($0 + "/") }) { continue }
            if skipHidden, SearchScanner.hasHiddenComponent(path: resolvedParent, under: normalizedRoots) { continue }
            if SearchScanner.isInsidePackage(directory: resolvedParent, under: normalizedRoots, cache: &packageCache) { continue }

            let resolved = resolvedParent.hasSuffix("/") ? resolvedParent + url.lastPathComponent
                                                          : resolvedParent + "/" + url.lastPathComponent
            if !manager.fileExists(atPath: path) { missing.append(resolved) }
            directories.insert(resolvedParent)
        }
        guard !directories.isEmpty else { return 0 }
        guard directories.count <= 64 else { return -1 }

        // 锁只罩住索引操作：目录读取与子树扫描全部放在锁外，否则搜索会被卡住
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
                if !excluded.isEmpty,
                   excluded.contains(where: { url.path == $0 || url.path.hasPrefix($0 + "/") }) { continue }
                additions.append(url)
            }
        }

        // 锁外收集新增项（目录自身 + 非 package 目录的完整子树），超过阈值改走异步重建。
        // 同批次同时收到父目录与深层子文件事件时按 (parent, name) 去重，并记录新扫子树前缀以防跨批次重复。
        let maxIncrementalEntries = 20_000
        var collected: [ScannedEntry] = []
        var seen: Set<String> = []
        var addedSubtrees: [String] = []
        for url in additions {
            let remaining = maxIncrementalEntries - collected.count
            guard remaining > 0,
                  let batch = SearchScanner.collectAddition(url: url,
                                                            skipHidden: skipHidden,
                                                            excluded: excluded,
                                                            maxEntries: remaining)
            else { return -1 }
            if batch.first?.isDirectory == true {
                addedSubtrees.append(url.path)
            }
            for entry in batch {
                let key = entry.parent + "\0" + entry.name
                if seen.insert(key).inserted {
                    collected.append(entry)
                }
            }
        }

        lock.lock(); defer { lock.unlock() }
        let prefixesToClean = addedSubtrees.isEmpty ? missing : (missing + addedSubtrees)
        index.removeRecords(entries: vanished, subtreePrefixes: prefixesToClean)
        for entry in collected {
            index.add(
                name: entry.name,
                parent: entry.parent,
                isDirectory: entry.isDirectory,
                size: entry.size,
                modified: entry.modified,
                created: entry.created
            )
        }
        index.compactIfNeeded()
        return collected.count
    }

    /// 分批应用：一次变更几百个目录时，单批超过 64 个会被判成"变更面太大"而
    /// 退化成全量重建，分批后每条路径都还有机会走增量。
    func applyBatched(_ changes: [String],
                      roots: [String] = [],
                      excluded: [String],
                      skipHidden: Bool,
                      chunk: Int = 40) -> Int {
        var added = 0
        var start = changes.startIndex
        while start < changes.endIndex {
            let end = changes.index(start, offsetBy: chunk, limitedBy: changes.endIndex) ?? changes.endIndex
            let result = apply(Array(changes[start..<end]),
                               roots: roots,
                               excluded: excluded,
                               skipHidden: skipHidden)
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
final class MagicSearch: ToggleableTool, PermissionReporting {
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
    /// FSEvents 丢事件或单次变动过大时置 true，提示用户可手动点「重建索引」，不再后台自动反复全量重建
    private(set) var needsManualRebuild = false
    private(set) var triggerFailure: String?
    private(set) var trusted = SystemPermissions.trusted
    private(set) var listenAccess = SystemPermissions.listenAccess
    private(set) var palette: SearchPaletteWindow?

    let recorder = HotKeyRecorder()
    let store = SearchStore()

    private let settings: ToolSettings
    private let hotKey = GlobalHotKey()
    private let doubleTap = ModifierDoubleTapMonitor()
    private let watcher = FSEventsWatcher()
    private let queue = DispatchQueue(label: "com.mymy.macq.magicsearch.index", qos: .utility)
    /// 专用串行写盘队列：确保定时异步落盘、重建落盘与退出同步落盘严格有序，互不覆盖，也不被扫盘阻塞退出
    private let persistQueue = DispatchQueue(label: "com.mymy.macq.magicsearch.persist", qos: .utility)
    private let logger = Logger(subsystem: "com.mymy.macq", category: "magicsearch")

    private var scanGeneration = 0
    private var currentCancel: CancelFlag?
    private var pendingChanges: Set<String> = []
    private var changeWorkItem: DispatchWorkItem?
    /// 当前已装载到内存的索引对应的 includeLibrary 配置，用于关闭后改配置再开启时触发重建
    private var loadedIncludeLibrary: Bool?
    /// 内存索引当前对应的最新 FSEvents 水位线，用于关闭开关后再开启时无缝补发停用期间的变更
    private var lastEventId: FSEventStreamEventId?
    /// 增量刷新成功后的最新水位线（尚未与内存索引成对落盘）
    private var dirtyEventId: FSEventStreamEventId?
    private var persistWorkItem: DispatchWorkItem?
    @ObservationIgnored private nonisolated(unsafe) var terminateObserver: NSObjectProtocol?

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
        // queue: nil 保证退出前同步把增量更新后的索引与对应 eventId 成对原子落盘
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.persistNowIfDirty() }
        }

        sync()
    }

    deinit {
        if let terminateObserver {
            NotificationCenter.default.removeObserver(terminateObserver)
        }
    }

    // MARK: 开关

    private func sync() {
        if enabled {
            registerHotKey()
            if phase == .idle {
                loadOrScan()
            } else if phase == .ready {
                if loadedIncludeLibrary != includeLibrary {
                    rebuild()
                } else {
                    let resumeFrom = lastEventId ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
                    startWatching(since: resumeFrom)
                }
            }
        } else {
            hotKey.unregister()
            doubleTap.stop()
            watcher.stop()
            changeWorkItem?.cancel()
            changeWorkItem = nil
            pendingChanges.removeAll()
            persistWorkItem?.cancel()
            persistWorkItem = nil
            // 递增 generation 让在途的 loadOrScan / rebuild 回调全部作废，避免关开关后偷偷启动监听
            scanGeneration += 1
            currentCancel?.cancel()
            currentCancel = nil
            if phase.isBusy { phase = .idle }
            persistAsyncIfDirty()
            hidePalette()
        }
        logger.info("魔法搜索已启用=\(self.enabled, privacy: .public) 状态=\(String(describing: self.phase), privacy: .public)")
    }

    private func registerHotKey() {
        refreshPermission()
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

    // MARK: 权限（双击修饰键需要）

    func refreshPermission() {
        trusted = SystemPermissions.trusted
        listenAccess = SystemPermissions.listenAccess
    }

    func requestPermission() {
        SystemPermissions.request()
        refreshPermission()
        registerHotKey()
    }

    func openAccessibilitySettings() { SystemPermissions.openAccessibilitySettings() }
    func openInputMonitoringSettings() { SystemPermissions.openInputMonitoringSettings() }
    func relaunch() { SystemPermissions.relaunch() }

    var permissionHint: String {
        if !trusted {
            return AppLanguage.localized("双击修饰键唤起需要「辅助功能」权限：点「请求授权」→ 系统弹窗里打开设置 → 勾选 MacQ。")
        }
        if !listenAccess {
            return AppLanguage.localized("「辅助功能」已授权，但监听修饰键双击还需要「输入监控」权限（系统设置 › 隐私与安全性 › 输入监控）。")
        }
        return AppLanguage.localized("权限看起来都给了，但唤起方式仍注册失败——把下面这行体检结果发给我。")
    }

    var permissionDiagnostic: String {
        String(format: AppLanguage.localized("辅助功能=%@ · 输入监控=%@"),
               trusted ? AppLanguage.localized("已授权") : AppLanguage.localized("未授权"),
               listenAccess ? AppLanguage.localized("已授权") : AppLanguage.localized("未授权"))
    }

    private func fire() {
        guard enabled else { return }
        guard !recorder.isRecording else { return }
        if isPaletteVisible {
            hidePalette()
            return
        }
        showPalette()
    }

    // MARK: 索引生命周期

    var roots: [URL] {
        [FileManager.default.homeDirectoryForCurrentUser,
         URL(fileURLWithPath: "/Applications", isDirectory: true)]
    }

    func loadOrScan() {
        guard enabled, !phase.isBusy else { return }
        scanGeneration += 1
        let generation = scanGeneration
        phase = .loading
        let store = self.store
        let expectedIncludeLibrary = self.includeLibrary

        queue.async { [weak self] in
            let cacheURL = SearchIndexCache.defaultURL
            if let snapshot = SearchIndexCache.loadSnapshot(from: cacheURL,
                                                            expectedIncludeLibrary: expectedIncludeLibrary) {
                // 后台预热搜索所需的字节缓冲与 CSR，避免首次打字持锁卡顿
                snapshot.index.prepareForSearch()
                DispatchQueue.main.async {
                    guard let self, self.enabled, self.scanGeneration == generation else { return }
                    store.install(snapshot.index)
                    self.loadedIncludeLibrary = expectedIncludeLibrary
                    self.lastEventId = snapshot.eventId
                    self.dirtyEventId = nil
                    self.needsManualRebuild = false
                    self.refreshStats()
                    self.phase = .ready
                    self.indexedAt = Date()
                    self.startWatching(since: snapshot.eventId)
                    self.palette?.refreshCurrentQuery()
                }
            } else {
                DispatchQueue.main.async {
                    guard let self, self.enabled, self.scanGeneration == generation else { return }
                    self.rebuild()
                }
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
        changeWorkItem?.cancel()
        changeWorkItem = nil
        pendingChanges.removeAll()
        persistWorkItem?.cancel()
        persistWorkItem = nil
        dirtyEventId = nil
        needsManualRebuild = false
        phase = .scanning(0)

        let includeLibrary = self.includeLibrary
        let options = SearchScanOptions(roots: roots, includeLibrary: includeLibrary)
        let store = self.store
        let persistQueue = self.persistQueue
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
                    guard let self, self.enabled, self.scanGeneration == generation else { return }
                    self.phase = .scanning(files)
                }
            }, isCancelled: { flag.isCancelled })

            guard !flag.isCancelled else { return }
            index.prepareForSearch()
            let snapshot = SearchIndexSnapshot(
                records: index.records,
                names: index.names.strings,
                parents: index.parents.strings,
                extensions: index.extensions.strings
            )
            persistQueue.sync {
                try? SearchIndexCache.save(snapshot,
                                           to: SearchIndexCache.defaultURL,
                                           includeLibrary: includeLibrary,
                                           eventId: scanStartEventId)
            }
            logger.info("索引重建完成：\(index.recordCount) 条，用时 \(Date().timeIntervalSince(started), privacy: .public) 秒")

            DispatchQueue.main.async {
                guard let self, self.enabled, self.scanGeneration == generation else { return }
                store.install(index)
                self.loadedIncludeLibrary = includeLibrary
                self.lastEventId = scanStartEventId
                self.dirtyEventId = nil
                self.refreshStats()
                self.phase = .ready
                self.indexedAt = Date()
                self.startWatching(since: scanStartEventId)
                self.palette?.refreshCurrentQuery()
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
            // 不再后台自动全量重建（避免大盘长时间扫盘打扰），仅标记提示用户按需手动点「重建索引」
            pendingChanges.removeAll()
            needsManualRebuild = true
            logger.notice("FSEvents 事件溢出，已暂停本批增量，等待用户手动重建索引")
            return
        }
        pendingChanges.formUnion(paths)
        if pendingChanges.count > 4000 {
            pendingChanges.removeAll()
            needsManualRebuild = true
            logger.notice("待处理变更超过 4000 条，跳过自动全量重建，等待用户手动重建索引")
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
        let generation = scanGeneration
        let store = self.store
        let rootPaths = roots.map { canonicalPath($0) }
        let options = SearchScanOptions(roots: roots, includeLibrary: includeLibrary)
        let excluded = SearchScanner.excludedPrefixes(options)
        // 水位线在应用前取：apply 期间的新事件 ID 都比它大，下轮还会补发，不会漏
        let watermark = FSEventsGetCurrentEventId()

        queue.async { [weak self] in
            let added = store.applyBatched(changes,
                                           roots: rootPaths,
                                           excluded: excluded,
                                           skipHidden: !options.includeHidden)
            DispatchQueue.main.async {
                guard let self, self.enabled, self.scanGeneration == generation else { return }
                if added < 0 {
                    // 单批变动太大时不自动全量重建（防止循环扫盘），标记待手动重建
                    self.needsManualRebuild = true
                    self.logger.notice("本批增量变更过大，已跳过自动重建，等待用户手动重建索引")
                } else {
                    self.lastEventId = watermark
                    self.dirtyEventId = watermark
                    self.schedulePersist()
                    self.refreshStats()
                }
            }
        }
    }

    /// 节流把增量更新后的内存索引与对应的 watermark 成对原子落盘（5 分钟一次），
    /// 避免每次小文件改动都压缩写盘，同时保证退出/重启后不丢增量。
    private func schedulePersist() {
        guard persistWorkItem == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.persistWorkItem = nil
                self?.persistAsyncIfDirty()
            }
        }
        persistWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 300, execute: item)
    }

    private func persistAsyncIfDirty() {
        guard let eventId = dirtyEventId else { return }
        dirtyEventId = nil
        let snapshot = store.snapshot()
        let includeLibrary = self.loadedIncludeLibrary ?? self.includeLibrary
        let cacheURL = SearchIndexCache.defaultURL
        persistQueue.async {
            try? SearchIndexCache.save(snapshot,
                                       to: cacheURL,
                                       includeLibrary: includeLibrary,
                                       eventId: eventId)
        }
    }

    /// 进程退出前同步原子落盘（串行到 persistQueue，避免被在途旧写盘覆盖，也不被扫盘阻塞退出）。
    func persistNowIfDirty() {
        persistWorkItem?.cancel()
        persistWorkItem = nil
        currentCancel?.cancel()
        let eventId = dirtyEventId
        dirtyEventId = nil
        let snapshot = eventId != nil ? store.snapshot() : nil
        let includeLibrary = self.loadedIncludeLibrary ?? self.includeLibrary
        let cacheURL = SearchIndexCache.defaultURL
        persistQueue.sync {
            guard let eventId, let snapshot else { return }
            try? SearchIndexCache.save(snapshot,
                                       to: cacheURL,
                                       includeLibrary: includeLibrary,
                                       eventId: eventId)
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
