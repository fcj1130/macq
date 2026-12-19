import Foundation
import CryptoKit
import Observation
import OSLog
import LocalAuthentication
import Security

/// Touch ID 快速解锁用的密钥缓存。
///
/// 只存**派生后的密钥**，不存主密码；条目限本机（ThisDeviceOnly）且仅在解锁状态下可读。
/// 关掉 Touch ID 或改主密码时立刻删除。
enum VaultKeychain {
    private static let service = "com.mymy.macq.vault"
    private static let account = "derived-key"

    static func store(_ data: Data) -> Bool {
        remove()
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
        ]
        // 让系统自己把关：带上 .biometryCurrentSet 后，取这条数据必须先过指纹，
        // 若创建访问控制失败（无生物识别硬件），直接不写入钥匙串，避免降级成无指纹保护。
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil,
                                                           kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                           .biometryCurrentSet,
                                                           &error) else {
            return false
        }
        query[kSecAttrAccessControl as String] = access
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    /// 取密钥。带 context 时复用刚做过的指纹认证，不会连弹两次。
    static func load(context: LAContext? = nil) -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let context {
            query[kSecUseAuthenticationContext as String] = context
        }
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    static func remove() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// 只查条目在不在，不取数据——并显式禁用交互弹窗，防止仅渲染按钮时触发指纹认证
    static var hasKey: Bool {
        let context = LAContext()
        context.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: context,
        ]
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }
}

/// vault 存储：内存里是明文模型，磁盘上始终是加密的单个文件。
///
/// - 未解锁时内存里**没有任何记录**，所以锁屏状态下即使进程被读内存也拿不到内容
/// - 索引整体重写（0.6s 防抖），单文件方案对几百上千条完全够用
@MainActor
@Observable
final class PasswordStore {
    private(set) var groups: [PasswordGroup] = []
    private(set) var entries: [PasswordEntry] = []
    /// 序列库（自动输入序列）。至少有一条内置的「默认序列」
    private(set) var sequences: [AutoTypeProfile] = []
    private(set) var isUnlocked = false
    private(set) var hasVault = false
    /// 最近一次失败的说明（解锁失败等），界面直接展示
    private(set) var lastError: String?

    let root: URL
    let vaultURL: URL

    private let logger = Logger(subsystem: "com.mymy.macq", category: "vault")
    private var key: SymmetricKey?
    /// 仅在已解锁时暴露派生密钥，供开启 Touch ID 开关时即时写入钥匙串
    var activeKey: SymmetricKey? { isUnlocked ? key : nil }
    private var iterations = VaultCrypto.defaultIterations
    /// 当前文件用的盐。缓存起来省得每次保存都重读整个 vault 文件解析 JSON
    private var cachedSalt: Data?
    private var saveTask: Task<Void, Never>?

    init(root: URL = PasswordStore.defaultRoot()) {
        self.root = root
        vaultURL = root.appendingPathComponent("vault.enc")
        hasVault = Self.readFile(vaultURL) != nil
    }

    nonisolated static func defaultRoot() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("macq/Password", isDirectory: true)
    }

    private nonisolated static func readFile(_ url: URL) -> VaultFile? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(VaultFile.self, from: data)
    }

    // MARK: - 建库 / 解锁 / 锁定

    /// 新建 vault：口令只用来派生密钥，任何地方都不落盘
    @discardableResult
    func createVault(master: String) throws -> SymmetricKey {
        guard !hasVault else { throw VaultError.corrupt }
        let salt = VaultCrypto.randomSalt()
        let derived = try VaultCrypto.deriveKey(from: master, salt: salt, iterations: iterations)
        var document = PasswordVaultDocument()
        let defaultGroup = PasswordGroup(parentID: nil, name: AppLanguage.localized("默认"))
        document.groups = [defaultGroup]
        document.sequences = [AutoTypeProfile(name: AppLanguage.localized("默认序列"),
                                              sequence: AutoTypeSequence.standard,
                                              isBuiltin: true)]
        try write(document, key: derived, salt: salt)
        cachedSalt = salt
        self.key = derived
        groups = document.groups
        entries = []
        sequences = document.sequences
        isUnlocked = true
        hasVault = true
        lastError = nil
        logger.info("已创建 vault")
        return derived
    }

    /// 主密码解锁；返回密钥供调用方决定是否写进钥匙串（Touch ID 用）
    @discardableResult
    func unlock(master: String) throws -> SymmetricKey {
        guard let file = Self.readFile(vaultURL) else {
            hasVault = false
            throw VaultError.corrupt
        }
        do {
            let (data, derived) = try VaultCrypto.open(file, master: master)
            let document = try decode(data)
            apply(document, key: derived, file: file)
            lastError = nil
            logger.info("vault 已解锁（主密码）")
            return derived
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    /// Touch ID 解锁：直接用钥匙串里的密钥，不需要口令
    func unlockWithCachedKey(context: LAContext? = nil) throws {
        guard let file = Self.readFile(vaultURL) else {
            hasVault = false
            throw VaultError.corrupt
        }
        guard let data = VaultKeychain.load(context: context), data.count == 32 else {
            throw VaultError.crypto("钥匙串里没有可用密钥，请用主密码解锁")
        }
        do {
            let plain = try VaultCrypto.open(file, key: SymmetricKey(data: data))
            let document = try decode(plain)
            apply(document, key: SymmetricKey(data: data), file: file)
            lastError = nil
            logger.info("vault 已解锁（Touch ID）")
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    func lock() {
        // 若 600ms 防抖窗口里还有未落盘改动，锁定前先同步刷盘，避免刚改完立刻锁库丢数据。
        if saveTask != nil {
            flush()
        }
        key = nil
        cachedSalt = nil
        groups = []
        entries = []
        sequences = []
        isUnlocked = false
        logger.info("vault 已锁定")
    }

    /// 改主密码：先用旧口令解一次验证，再换盐换密钥重写整个文件；返回新派生密钥供钥匙串刷新。
    @discardableResult
    func changeMaster(from old: String, to new: String) throws -> SymmetricKey {
        guard let file = Self.readFile(vaultURL) else { throw VaultError.corrupt }
        let (data, _) = try VaultCrypto.open(file, master: old)
        var document = try decode(data)
        // 内存里的状态才是最新的。直接拿磁盘内容重写会把「600ms 防抖窗口内还没落盘的改动」全部丢掉。
        if isUnlocked {
            saveTask?.cancel()
            saveTask = nil
            document.groups = groups
            document.entries = entries
            document.sequences = sequences
        }
        let salt = VaultCrypto.randomSalt()
        let derived = try VaultCrypto.deriveKey(from: new, salt: salt, iterations: iterations)
        try write(document, key: derived, salt: salt)
        if isUnlocked {
            key = derived
        } else {
            // 未解锁时绝不能把 key / cachedSalt 留在内存，否则退出 flush 会把空模型写进磁盘毁库。
            key = nil
            cachedSalt = nil
        }
        // 旧密钥缓存立刻失效（由上层按 biometricEnabled 决定是否写入新密钥）
        VaultKeychain.remove()
        logger.info("主密码已更换，旧密钥缓存已清除")
        return derived
    }

    private func apply(_ document: PasswordVaultDocument, key: SymmetricKey, file: VaultFile) {
        self.key = key
        iterations = max(file.iterations, VaultCrypto.minIterations)
        cachedSalt = Data(base64Encoded: file.salt)
        groups = document.groups
        entries = document.entries
        sequences = document.sequences
        // 老库：把自由文本的 autoType 迁成序列库条目，再补内置默认序列
        migrateLegacySequences()
        ensureBuiltinSequence()
        // 分组只有一级，历史子分组在这里拍平
        flattenGroups()
        isUnlocked = true
        hasVault = true
    }

    /// 旧版把序列直接存字符串。迁移规则：
    /// - 同一段文本只建一条序列，名字取「自定义 N」
    /// - 记录/分组改成引用新条目，原文本清空
    private func migrateLegacySequences() {
        var byText: [String: UUID] = [:]
        func profileID(for text: String) -> UUID {
            if let existing = byText[text] { return existing }
            let name = AppLanguage.localized("自定义") + " \(sequences.count + 1)"
            var profile = AutoTypeProfile(name: name, sequence: text)
            profile.id = UUID()
            sequences.append(profile)
            byText[text] = profile.id
            return profile.id
        }
        for index in entries.indices {
            let text = entries[index].autoType.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, entries[index].sequenceID == nil else { continue }
            entries[index].sequenceID = profileID(for: entries[index].autoType)
            entries[index].autoType = ""
        }
        for index in groups.indices {
            let text = groups[index].autoType.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, groups[index].sequenceID == nil else { continue }
            groups[index].sequenceID = profileID(for: groups[index].autoType)
            groups[index].autoType = ""
        }
    }

    /// 序列库里永远要有一条「默认序列」，它是全局默认值。
    ///
    /// 注意：不能把已有条目（多半是迁移来的用户自定义序列）直接改标成默认——
    /// 那样用户的调试片段会变成所有人的默认序列。始终单独插一条标准序列。
    private func ensureBuiltinSequence() {
        if sequences.contains(where: { $0.isBuiltin }) { return }
        sequences.insert(AutoTypeProfile(name: AppLanguage.localized("默认序列"),
                                         sequence: AutoTypeSequence.standard,
                                         isBuiltin: true),
                         at: 0)
    }

    private func decode(_ data: Data) throws -> PasswordVaultDocument {
        do { return try JSONDecoder().decode(PasswordVaultDocument.self, from: data) }
        catch { throw VaultError.corrupt }
    }

    // MARK: - 记录

    /// 新建一条记录（同组内标题自动变成「新记录 N」）
    @discardableResult
    func addEntry(in groupID: UUID) -> PasswordEntry {
        let target = groups.contains { $0.id == groupID } ? groupID : defaultGroupID
        var entry = PasswordEntry(groupID: target)
        let existing = Set(entries.filter { $0.groupID == target }.map(\.title))
        var index = entries.count + 1
        var name = AppLanguage.localized("新记录")
        while existing.contains(name) {
            index += 1
            name = AppLanguage.localized("新记录") + " \(index)"
        }
        entry.title = name
        entries.append(entry)
        scheduleSave()
        return entry
    }

    /// 克隆一条记录：内容照抄，标题加「-克隆」，id 和时间戳换新。
    /// 同名的再加序号，避免列表里两条一模一样。
    @discardableResult
    func cloneEntry(_ id: UUID) -> UUID? {
        guard var copy = entries.first(where: { $0.id == id }) else { return nil }
        let base = copy.title.isEmpty ? AppLanguage.localized("未命名") : copy.title
        let suffix = AppLanguage.localized("-克隆")
        var title = base + suffix
        let existing = Set(entries.map { $0.title })
        var index = 1
        while existing.contains(title) {
            index += 1
            title = base + suffix + " " + String(index)
        }
        copy.id = UUID()
        copy.title = title
        copy.createdAt = Date()
        copy.updatedAt = Date()
        copy.lastUsedAt = nil
        entries.append(copy)
        scheduleSave()
        return copy.id
    }

    /// 自动输入成功打出去之后调用：更新使用时间，列表按它倒序排
    func markUsed(_ id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].lastUsedAt = Date()
        scheduleSave()
    }

    func update(_ entry: PasswordEntry) {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        var updated = entry
        updated.normalizeTags()
        // 保留库里最新的使用时间：防止表单草稿保存时把刚才自动输入记下的 lastUsedAt 覆盖回旧值。
        if let existingUsed = entries[index].lastUsedAt {
            if let incomingUsed = updated.lastUsedAt {
                updated.lastUsedAt = max(existingUsed, incomingUsed)
            } else {
                updated.lastUsedAt = existingUsed
            }
        }
        updated.updatedAt = Date()
        entries[index] = updated
        scheduleSave()
    }

    func delete(_ ids: Set<UUID>) {
        entries.removeAll { ids.contains($0.id) }
        scheduleSave()
    }

    func entry(_ id: UUID) -> PasswordEntry? { entries.first { $0.id == id } }

    // MARK: - 分组

    var defaultGroupID: UUID {
        if let root = groups.first(where: { $0.parentID == nil }) { return root.id }
        return UUID()   // 理论上不会走到：建库与删除分组都会保证至少一个顶层分组
    }


    /// 从顶层到该分组的名称路径，用于记录列表上的位置提示
    func path(of groupID: UUID) -> String {
        var names: [String] = []
        var cursor: UUID? = groupID
        var guardCount = 0
        while let id = cursor, guardCount < 32 {
            guard let group = groups.first(where: { $0.id == id }) else { break }
            names.insert(group.name, at: 0)
            cursor = group.parentID
            guardCount += 1
        }
        return names.joined(separator: " / ")
    }

    /// 分组只有一级。parentID 字段仍留在结构里，只为兼容旧库 JSON。
    @discardableResult
    func addGroup(name: String) -> UUID {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var group = PasswordGroup(parentID: nil, name: trimmed.isEmpty ? AppLanguage.localized("新分组") : trimmed)
        group.icon = "folder"
        groups.append(group)
        scheduleSave()
        return group.id
    }

    /// 老库可能有子分组，加载时一律拍平成一级。
    /// 重名的不动（本来就是同级的重名），和顶层重名的改用「父 / 子」全路径。
    private func flattenGroups() {
        guard groups.contains(where: { $0.parentID != nil }) else { return }
        // 先按旧层级算好完整路径，拍平后就查不到了
        var fullPath: [UUID: String] = [:]
        for group in groups { fullPath[group.id] = path(of: group.id) }
        var topLevelNames = Set(groups.filter { $0.parentID == nil }.map { $0.name })
        for index in groups.indices where groups[index].parentID != nil {
            if topLevelNames.contains(groups[index].name) {
                groups[index].name = fullPath[groups[index].id] ?? groups[index].name
            }
            groups[index].parentID = nil
            topLevelNames.insert(groups[index].name)
        }
    }

    func renameGroup(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[index].name = trimmed
        scheduleSave()
    }

    func setGroupIcon(_ id: UUID, icon: String) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[index].icon = icon
        scheduleSave()
    }

    /// 分组选用的序列（nil = 继承默认序列）
    func setGroupSequence(_ id: UUID, sequenceID: UUID?) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[index].sequenceID = sequenceID
        scheduleSave()
    }

    func group(_ id: UUID) -> PasswordGroup? { groups.first { $0.id == id } }

    // MARK: - 序列库

    func sequence(_ id: UUID?) -> AutoTypeProfile? {
        guard let id else { return nil }
        return sequences.first { $0.id == id }
    }

    var builtinSequence: AutoTypeProfile? { sequences.first { $0.isBuiltin } }

    /// 新建一条序列；名字重复时自动加序号
    @discardableResult
    func addSequence(name: String, sequence: String) -> UUID {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let existing = Set(sequences.map { $0.name })
        var finalName = trimmed.isEmpty ? AppLanguage.localized("新序列") : trimmed
        var index = sequences.count + 1
        while existing.contains(finalName) {
            index += 1
            finalName = (trimmed.isEmpty ? AppLanguage.localized("新序列") : trimmed) + " \(index)"
        }
        let profile = AutoTypeProfile(name: finalName, sequence: sequence)
        sequences.append(profile)
        scheduleSave()
        return profile.id
    }

    func updateSequence(_ profile: AutoTypeProfile) {
        guard let index = sequences.firstIndex(where: { $0.id == profile.id }) else { return }
        var updated = profile
        // 内置那条不能被改名或取消内置标记
        if sequences[index].isBuiltin {
            updated.isBuiltin = true
            if updated.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                updated.name = sequences[index].name
            }
        }
        sequences[index] = updated
        scheduleSave()
    }

    /// 删序列：引用它的记录和分组自动退回上一级（不会被删掉数据）
    func deleteSequence(_ id: UUID) {
        guard let target = sequences.first(where: { $0.id == id }), !target.isBuiltin else { return }
        sequences.removeAll { $0.id == id }
        for index in entries.indices where entries[index].sequenceID == id {
            entries[index].sequenceID = nil
        }
        for index in groups.indices where groups[index].sequenceID == id {
            groups[index].sequenceID = nil
        }
        scheduleSave()
    }

    /// 某条序列被多少记录/分组引用（删除前提示用）
    func usageCount(of id: UUID) -> Int {
        entries.filter { $0.sequenceID == id }.count + groups.filter { $0.sequenceID == id }.count
    }

    /// 删除分组：记录并入默认分组，不删数据，避免误操作丢密码
    func deleteGroup(_ id: UUID) {
        guard groups.contains(where: { $0.id == id }) else { return }
        // 落点必须在删之前算：删的正好是默认分组时，改指剩下的第一个分组。
        // 以前这里会得到 nil，记录被留在一个已经不存在的 groupID 上——
        // 数据还在，但任何分组视图都看不到它，界面上等于丢了。
        let fallback = defaultGroupID == id ? groups.first { $0.id != id }?.id : defaultGroupID
        for index in entries.indices where entries[index].groupID == id {
            if let fallback { entries[index].groupID = fallback }
        }
        groups.removeAll { $0.id == id }
        // 顶层全删光时补一个默认分组，保证永远有地方放记录
        if groups.isEmpty {
            groups = [PasswordGroup(parentID: nil, name: AppLanguage.localized("默认"))]
        }
        scheduleSave()
    }

    /// 某分组下的记录。分组只有一级，不用递归。
    /// 排序：最近用过的在前，从没用过的按标题排在后面。
    func entries(in groupID: UUID?) -> [PasswordEntry] {
        entries
            .filter { groupID == nil || $0.groupID == groupID }
            .sorted { lhs, rhs in
                let left = lhs.lastUsedAt ?? .distantPast
                let right = rhs.lastUsedAt ?? .distantPast
                if left != right { return left > right }
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
    }

    /// 关键字搜索（标题/用户名/URL/备注/标签），可在某分组范围内收窄
    func query(_ text: String, groupID: UUID? = nil) -> [PasswordEntry] {
        let keyword = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = entries(in: groupID)
        guard !keyword.isEmpty else { return base }
        return base.filter { $0.searchText.contains(keyword) }
    }

    // MARK: - 落盘

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            self.saveNow()
        }
    }

    func saveNow() {
        guard isUnlocked, let key else { return }
        var document = PasswordVaultDocument()
        document.groups = groups
        document.entries = entries
        document.sequences = sequences
        do {
            try write(document, key: key, salt: nil)
            if lastError != nil { lastError = nil }
        } catch {
            // 以前只记日志：磁盘满、没有写权限时用户以为存下了，其实没有
            lastError = AppLanguage.localized("保存失败") + "：" + error.localizedDescription
            logger.error("写入 vault 失败：\(error.localizedDescription, privacy: .public)")
        }
    }

    /// 退出前调用：把防抖里还没落盘的改动写掉
    func flush() {
        saveTask?.cancel()
        saveTask = nil
        saveNow()
    }

    /// salt 为 nil 表示沿用文件里已有的盐（只换内容不换口令）
    private func write(_ document: PasswordVaultDocument, key: SymmetricKey, salt: Data?) throws {
        let effectiveSalt = salt ?? cachedSalt ?? Self.readFile(vaultURL).flatMap { Data(base64Encoded: $0.salt) } ?? VaultCrypto.randomSalt()
        let plain = try JSONEncoder().encode(document)
        let file = try VaultCrypto.seal(plain, key: key, salt: effectiveSalt, iterations: iterations)
        let data = try JSONEncoder().encode(file)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try data.write(to: vaultURL, options: .atomic)
        cachedSalt = effectiveSalt
        hasVault = true
    }
}
