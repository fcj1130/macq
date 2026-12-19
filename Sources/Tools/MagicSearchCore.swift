import Foundation

// MARK: - 名字签名（预筛位掩码）
//
// 搜索要在几十万条唯一文件名上做子串匹配。直接对每个名字跑一次子串比较，
// 光 Foundation 的 Unicode 折叠就够慢了；这里先拿一个固定宽度的位掩码做 O(1) 排除：
//
// - letters：a..z 出现了哪些（大小写折叠）
// - digits：0..9 出现了哪些
// - extra：是否含非 ASCII（中文/日文/韩文/emoji）
// - buckets：64 个哈希桶，装「相邻 ASCII 字母数字二元组」和「非 ASCII 标量」
//
// 查询要求的位只要名字里没有，就一定不匹配；所以位不全的直接跳过是安全的（不会漏）。
struct NameSignature: Equatable {
    var letters: UInt32 = 0
    var digits: UInt16 = 0
    var extra: UInt8 = 0
    var buckets: UInt64 = 0

    static let nonASCII: UInt8 = 1

    init() {}

    init(folded text: String) {
        self.init()
        var previous: UInt8 = 0
        var hasPrevious = false

        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value < 0x80 {
                let byte = UInt8(value)
                if byte >= 0x61, byte <= 0x7A {
                    letters |= UInt32(1) << UInt32(byte - 0x61)
                } else if byte >= 0x30, byte <= 0x39 {
                    digits |= UInt16(1) << UInt16(byte - 0x30)
                }
                if Self.isAlphanumeric(byte) {
                    if hasPrevious {
                        buckets |= UInt64(1) << UInt64(Self.bucket(previous, byte))
                    }
                    previous = byte
                    hasPrevious = true
                } else {
                    hasPrevious = false
                }
            } else {
                extra |= Self.nonASCII
                buckets |= UInt64(1) << UInt64(Self.bucket(value))
                hasPrevious = false
            }
        }
    }

    /// 查询要求的位是否都在名字里。返回 false 表示一定不匹配。
    func isSuperset(of other: NameSignature) -> Bool {
        (other.letters & ~letters) == 0
            && (other.digits & ~digits) == 0
            && (other.extra & ~extra) == 0
            && (other.buckets & ~buckets) == 0
    }

    func union(_ other: NameSignature) -> NameSignature {
        var result = self
        result.letters |= other.letters
        result.digits |= other.digits
        result.extra |= other.extra
        result.buckets |= other.buckets
        return result
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39)
    }

    private static func bucket(_ a: UInt8, _ b: UInt8) -> Int {
        Int((UInt32(a) &* 131 &+ UInt32(b)) & 63)
    }

    private static func bucket(_ scalar: UInt32) -> Int {
        Int((scalar &* 2_654_435_761) >> 26) & 63
    }
}

// MARK: - 字符串池
//
// 索引里最占地方的是路径字符串。同一目录下几百个文件的父路径完全相同，
// 重名文件（README.md、index.js…）也遍地都是。池化后只存一份 + 32 位槽位号。
struct StringPool {
    private(set) var strings: [String] = []
    private var lookup: [String: UInt32] = [:]

    var count: Int { strings.count }

    mutating func intern(_ value: String) -> UInt32 {
        if let existing = lookup[value] { return existing }
        let identifier = UInt32(strings.count)
        strings.append(value)
        lookup[value] = identifier
        return identifier
    }

    func string(_ index: UInt32) -> String {
        let slot = Int(index)
        return slot < strings.count ? strings[slot] : ""
    }

    /// 反查槽位（增量刷新时把路径/文件名换成整数比较，避免逐条构造 String）
    func slot(of value: String) -> UInt32? { lookup[value] }
}

// MARK: - 单条记录

struct SearchRecord {
    var nameIndex: UInt32
    var parentIndex: UInt32
    var extensionIndex: UInt32
    var flags: UInt8
    var size: UInt64
    var modified: UInt64
    var created: UInt64

    static let directoryFlag: UInt8 = 1
    static let deletedFlag: UInt8 = 2

    var isDirectory: Bool { flags & Self.directoryFlag != 0 }
    var isDeleted: Bool { flags & Self.deletedFlag != 0 }
}

/// 名字槽位 → 记录下标的倒排（CSR：偏移数组 + 平铺下标数组）。
///
/// 记录数是几十万，但唯一名字只有十几万；对名字做一遍前缀和就能把
/// 「重名桶展开」变成两次数组访问，不用逐个记录比对名字。
struct CSRTable {
    var offsets: [UInt32]
    var entries: [UInt32]

    func slice(for nameIndex: UInt32) -> ArraySlice<UInt32> {
        let slot = Int(nameIndex)
        guard slot >= 0, slot + 1 < offsets.count else { return entries[0..<0] }
        let start = Int(offsets[slot])
        let end = Int(offsets[slot + 1])
        guard start <= end, end <= entries.count else { return entries[0..<0] }
        return entries[start..<end]
    }

    static func build(records: [SearchRecord], nameCount: Int) -> CSRTable {
        var offsets = [UInt32](repeating: 0, count: max(nameCount, 0) + 1)
        var live = 0
        for record in records where !record.isDeleted {
            let slot = Int(record.nameIndex)
            if slot < nameCount {
                offsets[slot + 1] += 1
                live += 1
            }
        }
        if nameCount > 0 {
            for slot in 0..<nameCount { offsets[slot + 1] += offsets[slot] }
        }

        var entries = [UInt32](repeating: 0, count: live)
        var cursor = offsets
        for (ordinal, record) in records.enumerated() where !record.isDeleted {
            let slot = Int(record.nameIndex)
            guard slot < nameCount else { continue }
            entries[Int(cursor[slot])] = UInt32(ordinal)
            cursor[slot] += 1
        }
        return CSRTable(offsets: offsets, entries: entries)
    }
}

// MARK: - 文件类型分组

enum SearchFileType: String, CaseIterable, Identifiable {
    case doc, code, image, media, archive, folder

    var id: String { rawValue }

    var title: String {
        switch self {
        case .doc: return "文档"
        case .code: return "代码"
        case .image: return "图片"
        case .media: return "影音"
        case .archive: return "压缩包"
        case .folder: return "文件夹"
        }
    }

    var systemImage: String {
        switch self {
        case .doc: return "doc.text"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .image: return "photo"
        case .media: return "play.rectangle"
        case .archive: return "archivebox"
        case .folder: return "folder"
        }
    }

    private static let table: [String: SearchFileType] = {
        var map: [String: SearchFileType] = [:]
        func fill(_ type: SearchFileType, _ extensions: String) {
            for ext in extensions.split(separator: " ") { map[String(ext)] = type }
        }
        fill(.doc, "txt md markdown rtf pdf doc docx pages xls xlsx numbers ppt pptx key csv epub")
        fill(.code, "swift m mm h hpp c cc cpp cs rs go py rb php java kt kts scala js jsx ts tsx vue svelte json yaml yml toml ini conf xml sql sh zsh bash fish lua pl r dart ex exs erl hs clj")
        fill(.image, "png jpg jpeg gif bmp tiff tif heic heif webp svg ico raw dng psd ai sketch fig")
        fill(.media, "mp3 m4a aac wav flac aiff ogg mp4 mov m4v avi mkv wmv flv webm")
        fill(.archive, "zip rar 7z tar gz bz2 xz zst dmg iso pkg tgz")
        return map
    }()

    private static let extensionsByType: [SearchFileType: Set<String>] = {
        var result: [SearchFileType: Set<String>] = [:]
        for (ext, type) in table { result[type, default: []].insert(ext) }
        return result
    }()

    /// 这一类包含哪些扩展名（搜索时直接在名字后缀上比对，不必逐条记录查表）
    var extensions: Set<String> { Self.extensionsByType[self] ?? [] }

    static func match(extension ext: String, isDirectory: Bool) -> SearchFileType? {
        if isDirectory { return .folder }
        return table[ext]
    }
}

// MARK: - 查询

struct SearchQuery {
    var include: [String] = []
    var exclude: [String] = []
    var extensions: Set<String> = []
    var types: Set<SearchFileType> = []
    var scopes: [String] = []
    var directoriesOnly = false
    /// 有词元带 / 时，除了名字还要匹配完整路径
    var wholePath = false
    var signature = NameSignature()
    var raw = ""

    var isActive: Bool {
        !include.isEmpty || !exclude.isEmpty || !extensions.isEmpty || !types.isEmpty
            || !scopes.isEmpty || directoriesOnly
    }

    init(raw: String) {
        self.raw = raw
        var terms: [String] = []

        for rawWord in raw.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
            var word = rawWord.lowercased()
            var negated = false
            if word.hasPrefix("!") {
                negated = true
                word.removeFirst()
            }
            guard !word.isEmpty else { continue }
            let folded = word.lowercased()

            if folded.hasPrefix("ext:") {
                for item in folded.dropFirst(4).split(separator: ",") {
                    let ext = item.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    if !ext.isEmpty { extensions.insert(ext) }
                }
                continue
            }
            if folded.hasPrefix("type:") {
                for item in folded.dropFirst(5).split(separator: ",") {
                    if item == "folder" || item == "dir" {
                        directoriesOnly = true
                        continue
                    }
                    if let type = SearchFileType(rawValue: String(item)) { types.insert(type) }
                }
                continue
            }
            if folded.hasPrefix("in:") {
                var scope = String(folded.dropFirst(3))
                if scope.hasPrefix("~") {
                    scope = (scope as NSString).expandingTildeInPath.lowercased()
                }
                while scope.hasSuffix("/") { scope.removeLast() }
                if !scope.isEmpty { scopes.append(scope) }
                continue
            }

            if negated {
                exclude.append(folded)
            } else {
                terms.append(folded)
            }
        }

        // 以 / 结尾 = 只看文件夹
        var normalized: [String] = []
        for term in terms {
            if term.hasSuffix("/") {
                directoriesOnly = true
                let trimmed = String(term.dropLast())
                if !trimmed.isEmpty { normalized.append(trimmed) }
            } else {
                normalized.append(term)
            }
        }

        include = normalized
        wholePath = normalized.contains { $0.contains("/") }
        for term in normalized {
            signature = signature.union(NameSignature(folded: term))
        }
    }

}

// MARK: - 结果

struct SearchHit: Identifiable {
    let path: String
    let name: String
    let isDirectory: Bool
    let size: UInt64
    let modified: Date?
    let tier: Int

    var id: String { path }

    var modifiedText: String {
        guard let modified else { return "" }
        return Self.formatter.string(from: modified)
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    static func sizeText(_ bytes: UInt64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let units = ["KB", "MB", "GB", "TB"]
        var value = Double(bytes) / 1024
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        return String(format: "%.1f %@", value, units[unit])
    }

}



// MARK: - 索引

final class SearchIndex {
    private(set) var records: [SearchRecord] = []
    private(set) var names = StringPool()
    private(set) var parents = StringPool()
    private(set) var extensions = StringPool()
    /// 与 names.strings 平行：唯一名字的签名
    private(set) var signatures: [NameSignature] = []
    /// 唯一名字的小写 UTF-8 拼接缓冲 + 每条起始下标（搜索只做字节扫描，零分配）
    private var foldedBlob: [UInt8] = []
    private var foldedOffsets: [UInt32] = []

    private var csr: CSRTable?

    var recordCount: Int { records.count }
    var nameCount: Int { names.count }

    var liveCount: Int {
        records.reduce(0) { $0 + ($1.isDeleted ? 0 : 1) }
    }

    /// 估算内存占用（给设置页看）
    var estimatedBytes: Int {
        records.count * MemoryLayout<SearchRecord>.stride
            + (csr.map { $0.entries.count * 4 + $0.offsets.count * 4 } ?? 0)
            + signatures.count * MemoryLayout<NameSignature>.stride
            + names.strings.reduce(0) { $0 + $1.utf8.count + 24 }
            + parents.strings.reduce(0) { $0 + $1.utf8.count + 24 }
            + foldedBlob.count
    }

    // MARK: 写入

    func add(name: String, parent: String, isDirectory: Bool,
             size: UInt64, modified: UInt64, created: UInt64) {
        let extensionName = isDirectory ? "" : Self.extensionOf(name)
        records.append(SearchRecord(
            nameIndex: internName(name),
            parentIndex: parents.intern(parent),
            extensionIndex: extensions.intern(extensionName),
            flags: isDirectory ? SearchRecord.directoryFlag : 0,
            size: size,
            modified: modified,
            created: created
        ))
        csr = nil
    }

    private func internName(_ name: String) -> UInt32 {
        let identifier = names.intern(name)
        if Int(identifier) == signatures.count {
            signatures.append(NameSignature(folded: name.lowercased()))
        }
        return identifier
    }

    static func extensionOf(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        let ext = name[name.index(after: dot)...].lowercased()
        return ext.count <= 12 ? ext : ""
    }

    // MARK: 改

    /// 把指定父目录（以及指定前缀的整个子树）下的旧记录标记为删除
    @discardableResult
    func markDeleted(parentSlots: Set<UInt32>, subtreePrefixes: [String]) -> Int {
        var removed = 0
        for (index, record) in records.enumerated() where !record.isDeleted {
            var hit = parentSlots.contains(record.parentIndex)
            if !hit, !subtreePrefixes.isEmpty {
                let parent = parents.string(record.parentIndex)
                hit = subtreePrefixes.contains { parent == $0 || parent.hasPrefix($0 + "/") }
            }
            if hit {
                records[index].flags |= SearchRecord.deletedFlag
                removed += 1
            }
        }
        if removed > 0 { csr = nil }
        return removed
    }

    /// 墓碑超过 20% 时重排，回收槽位
    func compactIfNeeded() {
        guard records.count > 50_000 else { return }
        let deleted = records.reduce(0) { $0 + ($1.isDeleted ? 1 : 0) }
        guard deleted * 5 > records.count else { return }
        var kept: [SearchRecord] = []
        kept.reserveCapacity(records.count - deleted)
        for record in records where !record.isDeleted { kept.append(record) }
        records = kept
        csr = nil
    }

    func invalidateCSR() { csr = nil }

    // MARK: 读

    private func ensureCSR() -> CSRTable {
        if let csr { return csr }
        let table = CSRTable.build(records: records, nameCount: names.count)
        csr = table
        return table
    }

    func search(_ raw: String, limit: Int) -> [SearchHit] {
        let query = SearchQuery(raw: raw)
        guard query.isActive else { return [] }

        ensureFoldedBlob()
        let table = ensureCSR()
        // 候选上限要留够余量：带 in: 过滤时，最好的那批名字可能全在范围外，
        // 桶被截断就会漏结果（limit 200 时 cap = 1600）
        let cap = max(limit * 8, 512)

        var extensionFilter = query.extensions
        if !query.types.isEmpty {
            for type in query.types { extensionFilter.formUnion(type.extensions) }
        }
        let filterByExtension = !extensionFilter.isEmpty

        // 只剩目录/位置条件（没有名字或扩展名可用）以及路径片段查询：逐条记录扫，够了就停
        if query.wholePath || (query.include.isEmpty && !filterByExtension) {
            var hits: [SearchHit] = []
            hits.reserveCapacity(cap)
            for record in records where !record.isDeleted {
                if let hit = makeHit(record, name: names.string(record.nameIndex), tier: 0, query: query) {
                    hits.append(hit)
                    if hits.count >= cap { break }
                }
            }
            return Array(hits.sorted(by: Self.rankBefore).prefix(limit))
        }

        // 1) 名字层：签名预筛 + 字节子串。唯一名字只有记录数的三分之一，
        //    而且整轮循环没有字符串分配，宽泛查询也不会卡。
        var buckets: [[Int]] = [[], [], [], []]   // 1000 / 800 / 600 / 0
        let required = query.signature
        let needles = query.include.map { Array($0.utf8) }
        let excluded = query.exclude.map { Array($0.utf8) }

        foldedBlob.withUnsafeBufferPointer { bytes in
            foldedOffsets.withUnsafeBufferPointer { offsets in
                for slot in 0..<names.count {
                    if !signatures[slot].isSuperset(of: required) { continue }
                    let start = Int(offsets[slot])
                    let end = Int(offsets[slot + 1])
                    if excluded.contains(where: { contains(bytes, start, end, $0) }) { continue }
                    if filterByExtension, !matchesExtension(bytes, start, end, extensionFilter) { continue }

                    var tier = 0
                    var matched = true
                    for needle in needles {
                        guard let position = find(bytes, start, end, needle) else {
                            matched = false
                            break
                        }
                        if position == start {
                            tier = max(tier, end - start == needle.count ? 1000 : 800)
                        } else {
                            tier = max(tier, 600)
                        }
                    }
                    if !matched { continue }

                    let bucket = tier == 1000 ? 0 : (tier == 800 ? 1 : (tier == 600 ? 2 : 3))
                    if buckets[bucket].count < cap { buckets[bucket].append(slot) }
                }
            }
        }

        // 2) 按等级从好到差展开记录：同名文件（index.html 之类）可能挂几十条
        var hits: [SearchHit] = []
        hits.reserveCapacity(limit)
        let tiers = [1000, 800, 600, 0]
        for (index, bucket) in buckets.enumerated() {
            let ordered = bucket.sorted { nameByteLength($0) < nameByteLength($1) }
            for slot in ordered {
                let name = names.strings[slot]
                for ordinal in table.slice(for: UInt32(slot)) {
                    let record = records[Int(ordinal)]
                    if let hit = makeHit(record, name: name, tier: tiers[index], query: query) {
                        hits.append(hit)
                        if hits.count >= limit { break }
                    }
                }
                if hits.count >= limit { break }
            }
            if hits.count >= limit { break }
        }
        return Array(hits.sorted(by: Self.rankBefore).prefix(limit))
    }

    /// 记录级过滤 + 拼路径。只有进最终结果的那几百条才会走到这里。
    private func makeHit(_ record: SearchRecord, name: String, tier: Int, query: SearchQuery) -> SearchHit? {
        if record.isDeleted { return nil }
        if query.directoriesOnly, !record.isDirectory { return nil }
        if !query.exclude.isEmpty {
            // 名字分支已在字节缓冲里筛过，这里兜住「只给排除词」这类查询
            let lowered = name.lowercased()
            if query.exclude.contains(where: { lowered.contains($0) }) { return nil }
        }

        let ext = extensions.string(record.extensionIndex)
        if !query.extensions.isEmpty, !query.extensions.contains(ext) { return nil }
        if !query.types.isEmpty {
            guard let type = SearchFileType.match(extension: ext, isDirectory: record.isDirectory),
                  query.types.contains(type)
            else { return nil }
        }

        let parent = parents.string(record.parentIndex)
        let path = parent.hasSuffix("/") ? parent + name : parent + "/" + name

        if !query.scopes.isEmpty {
            let lowered = path.lowercased()
            let matched = query.scopes.contains { scope in
                scope.hasPrefix("/") ? lowered.hasPrefix(scope) : lowered.contains("/" + scope + "/")
            }
            if !matched { return nil }
        }

        var score = tier
        if query.wholePath {
            for term in query.include {
                if path.range(of: term, options: [.caseInsensitive, .literal]) != nil {
                    score = max(score, 400)
                } else {
                    return nil
                }
            }
        }

        return SearchHit(
            path: path,
            name: name,
            isDirectory: record.isDirectory,
            size: record.size,
            modified: record.modified > 0 ? Date(timeIntervalSince1970: TimeInterval(record.modified)) : nil,
            tier: score
        )
    }

    static func rankBefore(_ left: SearchHit, _ right: SearchHit) -> Bool {
        if left.tier != right.tier { return left.tier > right.tier }
        if left.name.count != right.name.count { return left.name.count < right.name.count }
        return left.path < right.path
    }

    // MARK: 名字缓冲

    private func nameByteLength(_ slot: Int) -> Int {
        Int(foldedOffsets[slot + 1] - foldedOffsets[slot])
    }

    /// 把所有唯一名字的小写 UTF-8 拼成一块连续内存，搜索时直接在上面做字节扫描。
    /// 建一次约 0.1 秒（80 万文件 / 29 万唯一名字），之后每次查询都是纯内存读。
    private func ensureFoldedBlob() {
        guard foldedOffsets.count != names.count + 1 else { return }
        var blob: [UInt8] = []
        blob.reserveCapacity(names.count * 18)
        var offsets = [UInt32](repeating: 0, count: names.count + 1)
        for (slot, name) in names.strings.enumerated() {
            offsets[slot] = UInt32(blob.count)
            if name.utf8.contains(where: { $0 >= 65 && $0 <= 90 }) {
                blob.append(contentsOf: name.lowercased().utf8)
            } else {
                blob.append(contentsOf: name.utf8)
            }
        }
        offsets[names.count] = UInt32(blob.count)
        foldedBlob = blob
        foldedOffsets = offsets
    }

    /// 名字是否以某个受筛扩展名结尾（ext:pdf / type:code 直接在字节缓冲上判，不查记录）
    private func matchesExtension(_ bytes: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int,
                                   _ extensions: Set<String>) -> Bool {
        for ext in extensions {
            let need = ext.utf8.count
            guard end - start > need, bytes[end - need - 1] == UInt8(ascii: ".") else { continue }
            var offset = 0
            var same = true
            for byte in ext.utf8 {
                if bytes[end - need + offset] != byte {
                    same = false
                    break
                }
                offset += 1
            }
            if same { return true }
        }
        return false
    }

    private func contains(_ bytes: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, _ needle: [UInt8]) -> Bool {
        find(bytes, start, end, needle) != nil
    }

    private func find(_ bytes: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, _ needle: [UInt8]) -> Int? {
        let length = needle.count
        guard length > 0 else { return start }
        guard end - start >= length else { return nil }
        let last = end - length
        let first = needle[0]
        var index = start
        while index <= last {
            if bytes[index] == first {
                var offset = 1
                while offset < length, bytes[index + offset] == needle[offset] { offset += 1 }
                if offset == length { return index }
            }
            index += 1
        }
        return nil
    }

    func slot(forParent parent: String) -> UInt32? {
        parents.strings.firstIndex(of: parent).map(UInt32.init)
    }
}


// MARK: - 缓存重建入口

extension StringPool {
    /// 从缓存里读回来的字符串表（重建哈希表，增量写入才能继续用）
    init(restoring strings: [String]) {
        self.strings = strings
        self.lookup = [:]
        self.lookup.reserveCapacity(strings.count)
        for (slot, value) in strings.enumerated() {
            if lookup[value] == nil { lookup[value] = UInt32(slot) }
        }
    }
}

extension SearchIndex {
    static func restore(records: [SearchRecord],
                        names: [String],
                        parents: [String],
                        extensions: [String],
                        signatures: [NameSignature]) -> SearchIndex {
        let index = SearchIndex()
        index.records = records
        index.names = StringPool(restoring: names)
        index.parents = StringPool(restoring: parents)
        index.extensions = StringPool(restoring: extensions)
        index.signatures = signatures
        index.invalidateCSR()
        return index
    }
}


// MARK: - 增量对账

extension SearchIndex {
    /// 这些目录下现存的「父路径 → 名字集合」（一次遍历，供增量刷新做差集）。
    /// 父目录先换成槽位号再比：80 万条记录逐条构造 String 要 66ms，换成整数比较只要几毫秒。
    func liveNames(inParents parentsSet: Set<String>) -> [String: Set<String>] {
        guard !parentsSet.isEmpty else { return [:] }
        var slots: [UInt32: String] = [:]
        for parent in parentsSet {
            guard let slot = slot(forParent: parent) else { continue }
            slots[slot] = parent
        }
        guard !slots.isEmpty else { return [:] }

        var result: [String: Set<String>] = [:]
        for record in records where !record.isDeleted {
            guard let parent = slots[record.parentIndex] else { continue }
            result[parent, default: []].insert(names.string(record.nameIndex))
        }
        return result
    }

    /// 一次性删除：指定目录下的指定名字，以及指定前缀的整个子树
    @discardableResult
    func removeRecords(entries: [String: Set<String>], subtreePrefixes: [String] = []) -> Int {
        guard !entries.isEmpty || !subtreePrefixes.isEmpty else { return 0 }

        // 目录名、文件名都先换成槽位号，逐条记录只做整数比较
        var namedBySlot: [UInt32: Set<UInt32>] = [:]
        for (parent, value) in entries {
            guard let parentSlot = slot(forParent: parent) else { continue }
            var nameSlots: Set<UInt32> = []
            for name in value {
                if let slot = names.slot(of: name) { nameSlots.insert(slot) }
            }
            namedBySlot[parentSlot] = nameSlots
        }
        let hasSubtree = !subtreePrefixes.isEmpty

        var removed = 0
        for (index, record) in records.enumerated() where !record.isDeleted {
            var hit = false
            if let namesByParent = namedBySlot[record.parentIndex],
               namesByParent.contains(record.nameIndex) {
                hit = true
            }
            if !hit, hasSubtree {
                let parent = parents.string(record.parentIndex)
                hit = subtreePrefixes.contains { parent == $0 || parent.hasPrefix($0 + "/") }
            }
            if hit {
                records[index].flags |= SearchRecord.deletedFlag
                removed += 1
            }
        }
        if removed > 0 { csr = nil }
        return removed
    }
}

