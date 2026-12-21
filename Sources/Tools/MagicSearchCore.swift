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
    case app, text, excel, pdf, ppt, image, code, media, archive, folder

    var id: String { rawValue }

    var title: String {
        switch self {
        case .app: return AppLanguage.localized("应用")
        case .text: return AppLanguage.localized("文本文档")
        case .excel: return AppLanguage.localized("Excel")
        case .pdf: return AppLanguage.localized("PDF")
        case .ppt: return AppLanguage.localized("PPT")
        case .image: return AppLanguage.localized("图片")
        case .code: return AppLanguage.localized("代码")
        case .media: return AppLanguage.localized("影音")
        case .archive: return AppLanguage.localized("压缩包")
        case .folder: return AppLanguage.localized("文件夹")
        }
    }

    var systemImage: String {
        switch self {
        case .app: return "app.fill"
        case .text: return "doc.text"
        case .excel: return "tablecells"
        case .pdf: return "doc.richtext"
        case .ppt: return "rectangle.stack"
        case .image: return "photo"
        case .code: return "chevron.left.forwardslash.chevron.right"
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
        fill(.app, "dmg exe")
        fill(.text, "txt md markdown rtf doc docx pages log epub")
        fill(.excel, "xls xlsx xlsm xlsb csv tsv numbers")
        fill(.pdf, "pdf")
        fill(.ppt, "ppt pptx key")
        fill(.code, "swift m mm h hpp c cc cpp cs rs go py rb php java kt kts scala js jsx ts tsx vue svelte json yaml yml toml ini conf xml sql sh zsh bash fish lua pl r dart ex exs erl hs clj")
        fill(.image, "png jpg jpeg gif bmp tiff tif heic heif webp svg ico raw dng psd ai sketch fig")
        fill(.media, "mp3 m4a aac wav flac aiff ogg mp4 mov m4v avi mkv wmv flv webm")
        fill(.archive, "zip rar 7z tar gz bz2 xz zst iso pkg tgz")
        return map
    }()

    private static let extensionsByType: [SearchFileType: Set<String>] = {
        var result: [SearchFileType: Set<String>] = [.app: ["app"]]
        for (ext, type) in table { result[type, default: []].insert(ext) }
        return result
    }()

    /// 这一类包含哪些扩展名（搜索时直接在名字后缀上比对，不必逐条记录查表）
    var extensions: Set<String> { Self.extensionsByType[self] ?? [] }

    /// 解析 `type:` 关键字（兼容旧的 `doc`、`dir` 以及常用别名）
    static func resolveAlias(_ raw: Substring) -> [SearchFileType] {
        switch raw {
        case "doc", "docs", "document":
            return [.text, .excel, .pdf, .ppt]
        case "txt", "text", "word":
            return [.text]
        case "xls", "xlsx", "sheet", "excel":
            return [.excel]
        case "pdf":
            return [.pdf]
        case "ppt", "pptx", "slide", "slides":
            return [.ppt]
        case "app", "application", "apps":
            return [.app]
        case "folder", "dir", "directory":
            return [.folder]
        default:
            if let type = SearchFileType(rawValue: String(raw)) {
                return [type]
            }
            return []
        }
    }

    static func isAppBundle(_ name: String) -> Bool {
        guard name.utf8.count > 4 else { return false }
        let suffix = name.suffix(4)
        return suffix.caseInsensitiveCompare(".app") == .orderedSame
    }

    static func match(name: String, extension ext: String, isDirectory: Bool) -> SearchFileType? {
        if isDirectory { return isAppBundle(name) ? .app : .folder }
        return table[ext]
    }
}

// MARK: - 查询

struct SearchQuery {
    var include: [String] = []
    /// 仅匹配文件名的排除词（不含 /）
    var exclude: [String] = []
    /// 含 / 的排除词：在完整路径上匹配
    var excludePaths: [String] = []
    var extensions: Set<String> = []
    var excludedExtensions: Set<String> = []
    var types: Set<SearchFileType> = []
    var excludedTypes: Set<SearchFileType> = []
    var scopes: [String] = []
    var excludedScopes: [String] = []
    var directoriesOnly = false
    var excludeDirectories = false
    /// 界面芯片选中的类型筛选（与输入框里的 type: 各自独立且取交集，避免改输入框）
    var filter: SearchFileType?
    /// 有词元带 / 时，除了名字还要匹配完整路径
    var wholePath = false
    var signature = NameSignature()
    var raw = ""

    var isActive: Bool {
        !include.isEmpty || !exclude.isEmpty || !excludePaths.isEmpty
            || !extensions.isEmpty || !excludedExtensions.isEmpty
            || !types.isEmpty || !excludedTypes.isEmpty
            || !scopes.isEmpty || !excludedScopes.isEmpty
            || directoriesOnly || excludeDirectories || filter != nil
    }

    init(raw: String, filter: SearchFileType? = nil) {
        self.raw = raw
        self.filter = filter
        var terms: [String] = []

        for rawWord in raw.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
            var word = String(rawWord)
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
                    guard !ext.isEmpty else { continue }
                    if negated {
                        excludedExtensions.insert(ext)
                    } else {
                        extensions.insert(ext)
                    }
                }
                continue
            }
            if folded.hasPrefix("type:") {
                for item in folded.dropFirst(5).split(separator: ",") {
                    let resolved = SearchFileType.resolveAlias(item)
                    guard !resolved.isEmpty else { continue }
                    if negated {
                        for type in resolved {
                            if type == .folder { excludeDirectories = true }
                            excludedTypes.insert(type)
                        }
                    } else {
                        for type in resolved { types.insert(type) }
                    }
                }
                continue
            }
            if folded.hasPrefix("in:") {
                var scope = String(word.dropFirst(3))
                if scope.hasPrefix("~") {
                    scope = (scope as NSString).expandingTildeInPath
                }
                if scope.hasPrefix("/") {
                    scope = Self.resolveScopePath(scope)
                }
                scope = SearchIndex.fold(scope)
                while scope.count > 1, scope.hasSuffix("/") { scope.removeLast() }
                if !scope.isEmpty {
                    if negated {
                        excludedScopes.append(scope)
                    } else {
                        scopes.append(scope)
                    }
                }
                continue
            }

            let foldedTerm = SearchIndex.fold(word)
            if negated {
                if foldedTerm.contains("/") {
                    excludePaths.append(foldedTerm)
                } else {
                    exclude.append(foldedTerm)
                }
            } else {
                terms.append(foldedTerm)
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

    /// 对绝对路径的 `in:` 范围解析 macOS 顶层符号链接（如 /tmp → /private/tmp），对齐索引路径。
    private static func resolveScopePath(_ path: String) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        if realpath(path, &buffer) != nil {
            return String(cString: buffer)
        }
        // 路径本身可能不存在（或用户输入小写），尝试解析顶层常见符号链接
        for prefix in ["/tmp", "/var", "/etc"] {
            if path == prefix || path.hasPrefix(prefix + "/") {
                return "/private" + path
            }
        }
        return path
    }

    /// 带路径边界的范围匹配：in:~/Downloads 不会误命中 ~/Downloads-backup
    static func matchesScope(_ loweredPath: String, scope: String) -> Bool {
        if scope == "/" { return loweredPath.hasPrefix("/") }
        if scope.hasPrefix("/") {
            return loweredPath == scope || loweredPath.hasPrefix(scope + "/")
        }
        return loweredPath.contains("/" + scope + "/") || loweredPath.hasSuffix("/" + scope)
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
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: modified)
        return String(format: "%04d-%02d-%02d %02d:%02d",
                      c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
    }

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

    /// 统一大小写与 Unicode NFC 折叠：
    /// macOS 文件系统返回的重音/韩文等文件名可能是 NFD 分解形式，而键盘输入为 NFC；
    /// 仅在含非 ASCII 字节时做 NFC 规范化，纯 ASCII 走快路径，零额外开销。
    static func fold(_ text: String) -> String {
        var hasUpperASCII = false
        var hasNonASCII = false
        for byte in text.utf8 {
            if byte >= 0x80 {
                hasNonASCII = true
                break
            }
            if byte >= 65 && byte <= 90 {
                hasUpperASCII = true
            }
        }
        if hasNonASCII {
            return text.precomposedStringWithCanonicalMapping.lowercased()
        }
        return hasUpperASCII ? text.lowercased() : text
    }

    private func internName(_ name: String) -> UInt32 {
        let identifier = names.intern(name)
        if Int(identifier) == signatures.count {
            signatures.append(NameSignature(folded: Self.fold(name)))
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

    /// 在后台线程预先构建搜索所需的字节缓冲与倒排表，避免首次搜索时持锁卡顿。
    func prepareForSearch() {
        ensureFoldedBlob()
        _ = ensureCSR()
    }

    // MARK: 读

    private func ensureCSR() -> CSRTable {
        if let csr { return csr }
        let table = CSRTable.build(records: records, nameCount: names.count)
        csr = table
        return table
    }

    /// 预筛父目录池：O(parents) 一次性算好每个 parentSlot 是否命中 `in:` / `!in:`，
    /// 展开记录时 O(1) 整数查表，不用对每条候选记录拼路径字符串再 lowercased()。
    private struct ParentScopeFilter {
        let hasIncludeScopes: Bool
        let includedParents: [Bool]
        let excludedParents: [Bool]
    }

    private func buildParentScopeFilter(scopes: [String], excludedScopes: [String]) -> ParentScopeFilter? {
        guard !scopes.isEmpty || !excludedScopes.isEmpty else { return nil }
        let count = parents.count
        var included = [Bool](repeating: false, count: scopes.isEmpty ? 0 : count)
        var excluded = [Bool](repeating: false, count: excludedScopes.isEmpty ? 0 : count)
        for (slot, parent) in parents.strings.enumerated() {
            let lowered = Self.fold(parent)
            if !excludedScopes.isEmpty,
               excludedScopes.contains(where: { SearchQuery.matchesScope(lowered, scope: $0) }) {
                excluded[slot] = true
            }
            if !scopes.isEmpty,
               scopes.contains(where: { SearchQuery.matchesScope(lowered, scope: $0) }) {
                included[slot] = true
            }
        }
        return ParentScopeFilter(
            hasIncludeScopes: !scopes.isEmpty,
            includedParents: included,
            excludedParents: excluded
        )
    }

    func search(_ raw: String, filter: SearchFileType? = nil, limit: Int) -> [SearchHit] {
        let query = SearchQuery(raw: raw, filter: filter)
        guard query.isActive else { return [] }

        ensureFoldedBlob()
        let table = ensureCSR()
        let scopeFilter = buildParentScopeFilter(scopes: query.scopes, excludedScopes: query.excludedScopes)

        // 仅在不包含 .folder 并集时，才可在名字层直接按扩展名（含 .app）预筛
        let includesFolderType = query.types.contains(.folder) || query.filter == .folder
        var extensionFilter = query.extensions
        if !query.types.isEmpty, !includesFolderType {
            for type in query.types { extensionFilter.formUnion(type.extensions) }
        }
        if let filter = query.filter, filter != .folder {
            if extensionFilter.isEmpty {
                extensionFilter = filter.extensions
            } else {
                extensionFilter.formIntersection(filter.extensions)
                // 芯片筛选与显式 ext:/type: 扩展名无交集时可直接短路返回空
                if extensionFilter.isEmpty { return [] }
            }
        }
        let filterByExtension = !extensionFilter.isEmpty && !includesFolderType

        // 只剩目录/位置/排除条件（没有名字或扩展名可用于名字层预筛）以及路径片段查询：逐条记录扫
        if query.wholePath || (query.include.isEmpty && !filterByExtension) {
            let scanCap = query.wholePath ? max(limit * 16, 4096) : max(limit * 8, 512)
            var hits: [SearchHit] = []
            hits.reserveCapacity(min(scanCap, 4096))
            for record in records where !record.isDeleted {
                if let hit = makeHit(record, name: names.string(record.nameIndex), tier: 0,
                                     query: query, scopeFilter: scopeFilter) {
                    hits.append(hit)
                    if hits.count >= scanCap { break }
                }
            }
            return Array(hits.sorted(by: Self.rankBefore).prefix(limit))
        }

        // 1) 名字层：签名预筛 + 字节子串。唯一名字只有记录数的三分之一，
        //    且整轮循环零字符串分配。有记录级附加过滤（in:/!in:/目录/排除类型/芯片）时不提前截断名字桶，
        //    防止范围外的重名/无关文件名把桶塞满导致目标目录的结果被漏掉。
        let hasExtraRecordFilter = scopeFilter != nil
            || query.directoriesOnly
            || query.excludeDirectories
            || !query.excludedTypes.isEmpty
            || !query.excludedExtensions.isEmpty
            || !query.excludePaths.isEmpty
            || includesFolderType
            || query.filter != nil
        let bucketCap = hasExtraRecordFilter ? Int.max : max(limit * 16, 4096)

        var buckets: [[Int]] = [[], [], [], []]   // 1000 / 800 / 600 / 0
        let required = query.signature
        let needles = query.include.map { Array($0.utf8) }
        let excluded = query.exclude.map { Array($0.utf8) }
        let extensionNeedles: [[UInt8]] = filterByExtension ? extensionFilter.map { Array($0.utf8) } : []

        foldedBlob.withUnsafeBufferPointer { bytes in
            foldedOffsets.withUnsafeBufferPointer { offsets in
                for slot in 0..<names.count {
                    if !signatures[slot].isSuperset(of: required) { continue }
                    let start = Int(offsets[slot])
                    let end = Int(offsets[slot + 1])
                    if excluded.contains(where: { contains(bytes, start, end, $0) }) { continue }
                    if filterByExtension, !matchesExtension(bytes, start, end, extensionNeedles) { continue }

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
                    if buckets[bucket].count < bucketCap { buckets[bucket].append(slot) }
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
                    if let hit = makeHit(record, name: name, tier: tiers[index],
                                         query: query, scopeFilter: scopeFilter) {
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
    private func makeHit(_ record: SearchRecord,
                         name: String,
                         tier: Int,
                         query: SearchQuery,
                         scopeFilter: ParentScopeFilter?) -> SearchHit? {
        if record.isDeleted { return nil }
        if query.directoriesOnly, !record.isDirectory { return nil }
        if query.excludeDirectories, record.isDirectory, !SearchFileType.isAppBundle(name) { return nil }

        let parentSlot = Int(record.parentIndex)
        if let scopeFilter {
            // 父目录本身就在排除范围内 → 子项直接 O(1) 淘汰
            if !scopeFilter.excludedParents.isEmpty,
               parentSlot < scopeFilter.excludedParents.count,
               scopeFilter.excludedParents[parentSlot] {
                return nil
            }
            // in:scope 表示「在该目录里面」：仅匹配父目录在 scope 内的子项，O(1) 淘汰范围外记录
            if scopeFilter.hasIncludeScopes,
               parentSlot < scopeFilter.includedParents.count,
               !scopeFilter.includedParents[parentSlot] {
                return nil
            }
        }

        if !query.exclude.isEmpty {
            // 名字分支已在字节缓冲里筛过，这里兜住「只给排除词」这类查询
            let lowered = Self.fold(name)
            if query.exclude.contains(where: { lowered.contains($0) }) { return nil }
        }

        let ext = extensions.string(record.extensionIndex)
        if !query.extensions.isEmpty {
            let effectiveExt = (record.isDirectory && SearchFileType.isAppBundle(name)) ? "app" : ext
            if !query.extensions.contains(effectiveExt) { return nil }
        }
        if !query.excludedExtensions.isEmpty {
            let effectiveExt = (record.isDirectory && SearchFileType.isAppBundle(name)) ? "app" : ext
            if query.excludedExtensions.contains(effectiveExt) { return nil }
        }

        let matchedType = SearchFileType.match(name: name, extension: ext, isDirectory: record.isDirectory)
        if let filter = query.filter {
            guard matchedType == filter else { return nil }
        }
        if !query.types.isEmpty {
            guard let matchedType, query.types.contains(matchedType) else { return nil }
        }
        if !query.excludedTypes.isEmpty, let matchedType, query.excludedTypes.contains(matchedType) {
            return nil
        }

        let parent = parents.string(record.parentIndex)
        let path = parent.hasSuffix("/") ? parent + name : parent + "/" + name

        let needsLoweredPath = !query.excludePaths.isEmpty
            || (!query.excludedScopes.isEmpty && record.isDirectory)
        if needsLoweredPath {
            let lowered = Self.fold(path)
            if !query.excludedScopes.isEmpty,
               query.excludedScopes.contains(where: { SearchQuery.matchesScope(lowered, scope: $0) }) {
                return nil
            }
            if !query.excludePaths.isEmpty,
               query.excludePaths.contains(where: { lowered.contains($0) }) {
                return nil
            }
        }

        var score = tier
        if query.wholePath {
            let loweredPath = Self.fold(path)
            let loweredName = Self.fold(name)
            for term in query.include {
                if loweredPath.contains(term) {
                    let lastSegment = term.split(separator: "/").last.map(String.init) ?? term
                    score = max(score, loweredName.contains(lastSegment) ? 600 : 400)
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
    /// 增量新增唯一名字时只追加末尾新项（不再整块重建）；含非 ASCII 字节时同样走 lowercased()，
    /// 避免 Café / Übung 等非 ASCII 大写字母与 NameSignature 不一致导致搜不到。
    private func ensureFoldedBlob() {
        let targetOffsets = names.count + 1
        guard foldedOffsets.count != targetOffsets else { return }

        if foldedOffsets.isEmpty || foldedOffsets.count > targetOffsets {
            foldedBlob.removeAll(keepingCapacity: true)
            foldedOffsets.removeAll(keepingCapacity: true)
            foldedBlob.reserveCapacity(names.count * 18)
            foldedOffsets.reserveCapacity(targetOffsets)
            foldedOffsets.append(0)
        }

        let startSlot = foldedOffsets.count - 1
        if startSlot < names.count {
            for slot in startSlot..<names.count {
                let folded = Self.fold(names.strings[slot])
                foldedBlob.append(contentsOf: folded.utf8)
                foldedOffsets.append(UInt32(foldedBlob.count))
            }
        }
    }

    /// 名字是否以某个受筛扩展名结尾（ext:pdf / type:code 直接在字节缓冲上判，预转为字节数组零分配）
    private func matchesExtension(_ bytes: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int,
                                   _ extensions: [[UInt8]]) -> Bool {
        let len = end - start
        guard len > 1 else { return false }
        let lastByte = bytes[end - 1]
        for ext in extensions {
            let need = ext.count
            guard need > 0,
                  len > need,
                  lastByte == ext[need - 1],
                  bytes[end - need - 1] == UInt8(ascii: ".")
            else { continue }
            var same = true
            let base = end - need
            for offset in 0..<(need - 1) {
                if bytes[base + offset] != ext[offset] {
                    same = false
                    break
                }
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
        parents.slot(of: parent)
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

