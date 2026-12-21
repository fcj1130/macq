import Foundation

// MARK: - 扫描

struct SearchScanOptions {
    var roots: [URL]
    var includeHidden = false
    /// ~/Library 体积大、内容杂，默认不索引
    var includeLibrary = false
    var extraExcludedPrefixes: [String] = []
}

/// 锁外扫盘暂存的单条元数据：批量写进 SearchIndex 时只做纯内存操作，避免持锁磁盘 I/O。
struct ScannedEntry {
    let name: String
    let parent: String
    let isDirectory: Bool
    let size: UInt64
    let modified: UInt64
    let created: UInt64
}

/// 扫盘器：把目录树灌进 SearchIndex。
///
/// 用 FileManager 的目录枚举 + 一次性取 5 个属性，实测比 fts(3) 快
/// （本机 82 万文件约 10 秒，fts 要 24 秒）。第一次全量扫完之后都走缓存 + FSEvents 增量，
/// 只有首次安装和手动重建会再走这里。
enum SearchScanner {
    static let resourceKeys: Set<URLResourceKey> = [
        .isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey
    ]

    static func excludedPrefixes(_ settings: SearchScanOptions) -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var excluded = settings.extraExcludedPrefixes
        excluded.append(home + "/.Trash")
        if !settings.includeLibrary { excluded.append(home + "/Library") }
        return excluded
    }

    /// 检查路径相对任意扫描根目录下是否存在隐藏路径段（如 .git / .cache / .DS_Store）。
    /// 只看根目录之下的相对部分，避免系统临时目录或根路径自身影响判断。
    static func hasHiddenComponent(path: String, under roots: [String]) -> Bool {
        var relative = path
        var bestLength = 0
        for root in roots {
            let trimmed = root.count > 1 && root.hasSuffix("/") ? String(root.dropLast()) : root
            if path == trimmed {
                return false
            }
            if path.hasPrefix(trimmed + "/"), trimmed.count > bestLength {
                bestLength = trimmed.count
                relative = String(path.dropFirst(trimmed.count + 1))
            }
        }
        return relative.split(separator: "/").contains { segment in
            segment.hasPrefix(".") && segment != "." && segment != ".."
        }
    }

    /// 检查目录自身或其任意祖先（截止到扫描根目录）是否为 macOS Package（如 .app / .xcodeproj）。
    /// 与全量扫描的 `.skipsPackageDescendants` 保持一致，防止增量把 app 包内部文件灌进索引。
    static func isInsidePackage(directory: String, under roots: [String], cache: inout [String: Bool]) -> Bool {
        let normalizedRoots = Set(roots.map { $0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : $0 })
        var current = directory.count > 1 && directory.hasSuffix("/") ? String(directory.dropLast()) : directory
        var hops = 0
        while !current.isEmpty, current != "/", hops < 64 {
            if normalizedRoots.contains(current) { return false }
            if let cached = cache[current] {
                if cached { return true }
            } else {
                let url = URL(fileURLWithPath: current)
                let isPkg = (try? url.resourceValues(forKeys: [.isPackageKey]))?.isPackage ?? false
                cache[current] = isPkg
                if isPkg { return true }
            }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current { break }
            current = parent
            hops += 1
        }
        return false
    }

    static func scan(_ settings: SearchScanOptions,
                     into index: SearchIndex,
                     progress: (Int) -> Void = { _ in },
                     isCancelled: () -> Bool = { false }) -> Int {
        let manager = FileManager.default
        let excluded = excludedPrefixes(settings)

        var enumerationOptions: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if !settings.includeHidden { enumerationOptions.insert(.skipsHiddenFiles) }

        var total = 0
        for root in settings.roots {
            if isCancelled() { break }
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: root.path, isDirectory: &isDirectory) else { continue }

            if !isDirectory.boolValue {
                if append(url: root, into: index) { total += 1 }
                continue
            }

            guard let enumerator = manager.enumerator(
                at: root,
                includingPropertiesForKeys: Array(resourceKeys),
                options: enumerationOptions,
                errorHandler: { _, _ in true }
            ) else { continue }

            while let url = enumerator.nextObject() as? URL {
                if isCancelled() { break }
                if excluded.contains(where: { url.path == $0 || url.path.hasPrefix($0 + "/") }) {
                    if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                        enumerator.skipDescendants()
                    }
                    continue
                }
                if append(url: url, into: index) { total += 1 }
                if total % 2048 == 0 { progress(total) }
            }
        }
        progress(total)
        return total
    }

    /// 在锁外收集一个新增路径（文件、普通目录及其子孙、或 Package 包自身但不展开其内部）。
    /// 超过 maxEntries 返回 nil，提示上层改走整体异步重建。
    static func collectAddition(url: URL,
                                skipHidden: Bool,
                                excluded: [String],
                                maxEntries: Int) -> [ScannedEntry]? {
        guard let values = try? url.resourceValues(forKeys: resourceKeys),
              let selfEntry = makeEntry(url: url, values: values)
        else { return [] }

        var result: [ScannedEntry] = [selfEntry]
        let isDirectory = values.isDirectory ?? false
        let isPackage = values.isPackage ?? false
        guard isDirectory, !isPackage else { return result }

        var enumerationOptions: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if skipHidden { enumerationOptions.insert(.skipsHiddenFiles) }

        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: Array(resourceKeys),
            options: enumerationOptions,
            errorHandler: { _, _ in true }
        ) else { return result }

        while let child = enumerator.nextObject() as? URL {
            if !excluded.isEmpty,
               excluded.contains(where: { child.path == $0 || child.path.hasPrefix($0 + "/") }) {
                if (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }
            let childValues = try? child.resourceValues(forKeys: resourceKeys)
            if let entry = makeEntry(url: child, values: childValues) {
                result.append(entry)
                if result.count > maxEntries { return nil }
            }
        }
        return result
    }

    static func append(url: URL, into index: SearchIndex) -> Bool {
        let values = try? url.resourceValues(forKeys: resourceKeys)
        guard let entry = makeEntry(url: url, values: values) else { return false }
        index.add(
            name: entry.name,
            parent: entry.parent,
            isDirectory: entry.isDirectory,
            size: entry.size,
            modified: entry.modified,
            created: entry.created
        )
        return true
    }

    private static func makeEntry(url: URL, values: URLResourceValues?) -> ScannedEntry? {
        let name = url.lastPathComponent
        guard !name.isEmpty else { return nil }
        return ScannedEntry(
            name: name,
            parent: url.deletingLastPathComponent().path,
            isDirectory: values?.isDirectory ?? false,
            size: UInt64(max(0, values?.fileSize ?? 0)),
            modified: seconds(values?.contentModificationDate),
            created: seconds(values?.creationDate)
        )
    }

    private static func seconds(_ date: Date?) -> UInt64 {
        guard let date else { return 0 }
        let value = date.timeIntervalSince1970
        return value > 0 ? UInt64(value) : 0
    }
}

// MARK: - 缓存

/// 可在锁外安全序列化的索引只读快照（借 Swift 数组 CoW，在锁内拷贝几乎零耗时）。
struct SearchIndexSnapshot: @unchecked Sendable {
    let records: [SearchRecord]
    let names: [String]
    let parents: [String]
    let extensions: [String]
}

/// 索引磁盘缓存：定长记录 + 三个字符串表 + 配置标志 + FSEvents 水位线，lzfse 压一下。
/// 把 eventId 与索引本体一起原子写入同一个文件，彻底杜绝「索引是旧快照、eventId 却推进了」导致的重启丢文件。
enum SearchIndexCache {
    private static let magic: UInt32 = 0x4D51_5332   // "MQS2"
    private static let version: UInt32 = 2
    private static let includeLibraryFlag: UInt32 = 1

    static var defaultURL: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base
            .appendingPathComponent("com.mymy.macq/MagicSearch", isDirectory: true)
            .appendingPathComponent("index-v2.bin")
    }

    static func save(_ index: SearchIndex,
                     to url: URL,
                     includeLibrary: Bool = false,
                     eventId: FSEventStreamEventId = FSEventStreamEventId(kFSEventStreamEventIdSinceNow)) throws {
        let snapshot = SearchIndexSnapshot(
            records: index.records,
            names: index.names.strings,
            parents: index.parents.strings,
            extensions: index.extensions.strings
        )
        try save(snapshot, to: url, includeLibrary: includeLibrary, eventId: eventId)
    }

    static func save(_ snapshot: SearchIndexSnapshot,
                     to url: URL,
                     includeLibrary: Bool = false,
                     eventId: FSEventStreamEventId = FSEventStreamEventId(kFSEventStreamEventIdSinceNow)) throws {
        let liveCount = snapshot.records.reduce(0) { $0 + ($1.isDeleted ? 0 : 1) }
        var data = Data()
        data.reserveCapacity(liveCount * 33 + 4096)

        appendU32(magic, to: &data)
        appendU32(version, to: &data)
        appendU32(includeLibrary ? includeLibraryFlag : 0, to: &data)
        appendU64(UInt64(eventId), to: &data)
        appendStrings(snapshot.names, to: &data)
        appendStrings(snapshot.parents, to: &data)
        appendStrings(snapshot.extensions, to: &data)
        appendU32(UInt32(liveCount), to: &data)
        for record in snapshot.records where !record.isDeleted {
            appendU32(record.nameIndex, to: &data)
            appendU32(record.parentIndex, to: &data)
            appendU32(record.extensionIndex, to: &data)
            data.append(record.flags)
            appendU64(record.size, to: &data)
            appendU64(record.modified, to: &data)
            appendU64(record.created, to: &data)
        }

        let payload: Data
        if let compressed = try? (data as NSData).compressed(using: .lzfse) {
            payload = compressed as Data
        } else {
            payload = data
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try payload.write(to: url, options: .atomic)
    }

    static func load(from url: URL) -> SearchIndex? {
        loadSnapshot(from: url, expectedIncludeLibrary: nil)?.index
    }

    static func loadSnapshot(from url: URL,
                             expectedIncludeLibrary: Bool? = nil) -> (index: SearchIndex, eventId: FSEventStreamEventId)? {
        guard let raw = try? Data(contentsOf: url) else { return nil }
        let data: Data
        if let decompressed = try? (raw as NSData).decompressed(using: .lzfse) {
            data = decompressed as Data
        } else {
            data = raw
        }

        return data.withUnsafeBytes { buffer -> (SearchIndex, FSEventStreamEventId)? in
            var reader = ByteReader(bytes: buffer)
            guard reader.u32() == magic,
                  reader.u32() == version,
                  let flags = reader.u32(),
                  let eventIdRaw = reader.u64()
            else { return nil }

            if let expectedIncludeLibrary {
                let storedIncludeLibrary = (flags & includeLibraryFlag) != 0
                guard storedIncludeLibrary == expectedIncludeLibrary else { return nil }
            }

            guard let names = reader.strings(),
                  let parents = reader.strings(),
                  let extensions = reader.strings(),
                  let recordCount = reader.u32(),
                  recordCount <= 50_000_000
            else { return nil }

            // 校验剩余字节足够承载全部定长记录（每条 33 字节），防损坏缓存触发巨额 reserveCapacity
            guard reader.remaining >= Int(recordCount) * 33 else { return nil }

            var records: [SearchRecord] = []
            records.reserveCapacity(Int(recordCount))
            for _ in 0..<recordCount {
                guard let nameIndex = reader.u32(),
                      let parentIndex = reader.u32(),
                      let extensionIndex = reader.u32(),
                      let flags = reader.u8(),
                      let size = reader.u64(),
                      let modified = reader.u64(),
                      let created = reader.u64(),
                      Int(nameIndex) < names.count,
                      Int(parentIndex) < parents.count,
                      Int(extensionIndex) < extensions.count
                else { return nil }
                records.append(SearchRecord(nameIndex: nameIndex, parentIndex: parentIndex,
                                            extensionIndex: extensionIndex, flags: flags,
                                            size: size, modified: modified, created: created))
            }

            let signatures = names.map { NameSignature(folded: SearchIndex.fold($0)) }
            let index = SearchIndex.restore(records: records, names: names, parents: parents,
                                            extensions: extensions, signatures: signatures)
            return (index, FSEventStreamEventId(eventIdRaw))
        }
    }

    // MARK: 二进制读写

    private static func appendU32(_ value: UInt32, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    private static func appendU64(_ value: UInt64, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    private static func appendStrings(_ strings: [String], to data: inout Data) {
        appendU32(UInt32(strings.count), to: &data)
        for value in strings {
            appendU32(UInt32(value.utf8.count), to: &data)
            data.append(contentsOf: value.utf8)
        }
    }

    struct ByteReader {
        let bytes: UnsafeRawBufferPointer
        var cursor = 0

        var remaining: Int { bytes.count - cursor }

        mutating func u8() -> UInt8? {
            guard cursor + 1 <= bytes.count else { return nil }
            defer { cursor += 1 }
            return bytes[cursor]
        }

        mutating func u32() -> UInt32? {
            guard cursor + 4 <= bytes.count else { return nil }
            defer { cursor += 4 }
            return UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: cursor, as: UInt32.self))
        }

        mutating func u64() -> UInt64? {
            guard cursor + 8 <= bytes.count else { return nil }
            defer { cursor += 8 }
            return UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: cursor, as: UInt64.self))
        }

        mutating func strings() -> [String]? {
            guard let count = u32(), count <= 20_000_000 else { return nil }
            var result: [String] = []
            result.reserveCapacity(Int(count))
            for _ in 0..<count {
                guard let length = u32(), length <= 65_536, cursor + Int(length) <= bytes.count else { return nil }
                let slice = bytes[cursor..<cursor + Int(length)]
                result.append(String(decoding: slice, as: UTF8.self))
                cursor += Int(length)
            }
            return result
        }
    }
}

// MARK: - FSEvents 增量监听

/// 只报告「哪个路径变了」，具体怎么更新索引由调用方决定。
/// 用文件级事件（kFSEventStreamCreateFlagFileEvents）才能拿到具体文件，
/// 否则只给目录，增量就退化回整目录重扫。
final class FSEventsWatcher {
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "com.mymy.macq.magicsearch.fsevents")
    private let stateLock = NSLock()
    private var active = false
    /// 回调在主线程（调用方在这里做防抖）。第二个参数为 true 表示事件丢了，增量不可信。
    var onPaths: (([String], Bool) -> Void)?

    /// 这两个标志表示内核/用户态丢事件，此时只能整体重建
    fileprivate static let droppedFlags = FSEventStreamEventFlags(
        kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped
    )

    /// since 传上次记录的 eventId 可以让系统补发停机期间的事件（传 kFSEventStreamEventIdSinceNow 只看以后）
    func start(paths: [String],
               since eventId: FSEventStreamEventId = FSEventStreamEventId(kFSEventStreamEventIdSinceNow)) {
        stop()
        guard !paths.isEmpty else { return }
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents
                           | kFSEventStreamCreateFlagNoDefer
                           | kFSEventStreamCreateFlagWatchRoot)
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            fseventsCallback,
            &context,
            paths as CFArray,
            eventId,
            0.5,
            flags
        ) else { return }
        stateLock.lock(); active = true; stateLock.unlock()
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    func stop() {
        stateLock.lock(); active = false; stateLock.unlock()
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    private var isActive: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return active
    }

    fileprivate func handle(_ paths: [String], needsRescan: Bool) {
        guard isActive, !paths.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isActive else { return }
            self.onPaths?(paths, needsRescan)
        }
    }

    deinit { stop() }
}

private let fseventsCallback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
    guard let info else { return }
    let watcher = Unmanaged<FSEventsWatcher>.fromOpaque(info).takeUnretainedValue()
    let paths = eventPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
    var changed: [String] = []
    changed.reserveCapacity(count)
    var needsRescan = false
    for index in 0..<count {
        if eventFlags[index] & FSEventsWatcher.droppedFlags != 0 { needsRescan = true }
        changed.append(String(cString: paths[index]))
    }
    watcher.handle(changed, needsRescan: needsRescan)
}

