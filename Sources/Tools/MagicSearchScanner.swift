import Foundation

// MARK: - 扫描

struct SearchScanOptions {
    var roots: [URL]
    var includeHidden = false
    /// ~/Library 体积大、内容杂，默认不索引
    var includeLibrary = false
    var extraExcludedPrefixes: [String] = []
}

/// 扫盘器：把目录树灌进 SearchIndex。
///
/// 用 FileManager 的目录枚举 + 一次性取 4 个属性，实测比 fts(3) 快
/// （本机 82 万文件约 10 秒，fts 要 24 秒）。第一次全量扫完之后都走缓存 + FSEvents 增量，
/// 只有首次安装和手动重建会再走这里。
enum SearchScanner {
    static let resourceKeys: Set<URLResourceKey> = [
        .isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey
    ]

    static func excludedPrefixes(_ settings: SearchScanOptions) -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var excluded = settings.extraExcludedPrefixes
        excluded.append(home + "/.Trash")
        if !settings.includeLibrary { excluded.append(home + "/Library") }
        return excluded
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

    static func append(url: URL, into index: SearchIndex) -> Bool {
        let name = url.lastPathComponent
        guard !name.isEmpty else { return false }
        let values = try? url.resourceValues(forKeys: resourceKeys)
        index.add(
            name: name,
            parent: url.deletingLastPathComponent().path,
            isDirectory: values?.isDirectory ?? false,
            size: UInt64(max(0, values?.fileSize ?? 0)),
            modified: seconds(values?.contentModificationDate),
            created: seconds(values?.creationDate)
        )
        return true
    }

    private static func seconds(_ date: Date?) -> UInt64 {
        guard let date else { return 0 }
        let value = date.timeIntervalSince1970
        return value > 0 ? UInt64(value) : 0
    }
}

// MARK: - 缓存

/// 索引磁盘缓存：定长记录 + 三个字符串表，lzfse 压一下。
/// 冷启动读盘比扫盘快一个数量级（80 万条约 0.3 秒 vs 10 秒）。
enum SearchIndexCache {
    private static let magic: UInt32 = 0x4D51_5331   // "MQS1"
    private static let version: UInt32 = 1

    static var defaultURL: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base
            .appendingPathComponent("com.mymy.macq/MagicSearch", isDirectory: true)
            .appendingPathComponent("index-v1.bin")
    }

    /// 上次建索引时的 FSEvents 位置，下次启动从这里补发停机期间的变动
    static var eventIdURL: URL {
        defaultURL.deletingLastPathComponent().appendingPathComponent("events-v1.txt")
    }

    static func saveEventId(_ identifier: FSEventStreamEventId) {
        try? String(identifier).write(to: eventIdURL, atomically: true, encoding: .utf8)
    }

    static func loadEventId() -> FSEventStreamEventId? {
        guard let text = try? String(contentsOf: eventIdURL, encoding: .utf8) else { return nil }
        return FSEventStreamEventId(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func save(_ index: SearchIndex, to url: URL) throws {
        var data = Data()
        data.reserveCapacity(index.recordCount * 33 + 4096)

        appendU32(magic, to: &data)
        appendU32(version, to: &data)
        appendStrings(index.names.strings, to: &data)
        appendStrings(index.parents.strings, to: &data)
        appendStrings(index.extensions.strings, to: &data)
        appendU32(UInt32(index.recordCount), to: &data)
        for record in index.records {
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
        guard let raw = try? Data(contentsOf: url) else { return nil }
        let data: Data
        if let decompressed = try? (raw as NSData).decompressed(using: .lzfse) {
            data = decompressed as Data
        } else {
            data = raw
        }

        return data.withUnsafeBytes { buffer -> SearchIndex? in
            var reader = ByteReader(bytes: buffer)
            guard reader.u32() == magic, reader.u32() == version else { return nil }
            guard let names = reader.strings(),
                  let parents = reader.strings(),
                  let extensions = reader.strings(),
                  let recordCount = reader.u32()
            else { return nil }

            var records: [SearchRecord] = []
            records.reserveCapacity(Int(recordCount))
            for _ in 0..<recordCount {
                guard let nameIndex = reader.u32(),
                      let parentIndex = reader.u32(),
                      let extensionIndex = reader.u32(),
                      let flags = reader.u8(),
                      let size = reader.u64(),
                      let modified = reader.u64(),
                      let created = reader.u64()
                else { return nil }
                records.append(SearchRecord(nameIndex: nameIndex, parentIndex: parentIndex,
                                            extensionIndex: extensionIndex, flags: flags,
                                            size: size, modified: modified, created: created))
            }

            let signatures = names.map { NameSignature(folded: $0.lowercased()) }
            return SearchIndex.restore(records: records, names: names, parents: parents,
                                       extensions: extensions, signatures: signatures)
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
            let utf8 = Array(value.utf8)
            appendU32(UInt32(utf8.count), to: &data)
            data.append(contentsOf: utf8)
        }
    }

    struct ByteReader {
        let bytes: UnsafeRawBufferPointer
        var cursor = 0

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
            guard let count = u32() else { return nil }
            var result: [String] = []
            result.reserveCapacity(Int(count))
            for _ in 0..<count {
                guard let length = u32(), cursor + Int(length) <= bytes.count else { return nil }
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
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    fileprivate func handle(_ paths: [String], needsRescan: Bool) {
        guard !paths.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            self?.onPaths?(paths, needsRescan)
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

