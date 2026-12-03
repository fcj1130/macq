import Foundation
import CryptoKit
import Observation
import OSLog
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
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: data,
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func load() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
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

    static var hasKey: Bool { load() != nil }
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
    private(set) var isUnlocked = false
    private(set) var hasVault = false
    /// 最近一次失败的说明（解锁失败等），界面直接展示
    private(set) var lastError: String?

    let root: URL
    let vaultURL: URL

    private let logger = Logger(subsystem: "com.mymy.macq", category: "vault")
    private var key: SymmetricKey?
    private var iterations = VaultCrypto.defaultIterations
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
        try write(document, key: derived, salt: salt)
        self.key = derived
        groups = document.groups
        entries = []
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
    func unlockWithCachedKey() throws {
        guard let file = Self.readFile(vaultURL) else {
            hasVault = false
            throw VaultError.corrupt
        }
        guard let data = VaultKeychain.load(), data.count == 32 else {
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
        saveTask?.cancel()
        saveTask = nil
        key = nil
        groups = []
        entries = []
        isUnlocked = false
        logger.info("vault 已锁定")
    }

    /// 改主密码：先用旧口令解一次验证，再换盐换密钥重写整个文件
    func changeMaster(from old: String, to new: String) throws {
        guard let file = Self.readFile(vaultURL) else { throw VaultError.corrupt }
        let (data, _) = try VaultCrypto.open(file, master: old)
        let document = try decode(data)
        let salt = VaultCrypto.randomSalt()
        let derived = try VaultCrypto.deriveKey(from: new, salt: salt, iterations: iterations)
        try write(document, key: derived, salt: salt)
        key = derived
        // 旧密钥缓存立刻失效
        VaultKeychain.remove()
        logger.info("主密码已更换，旧密钥缓存已清除")
    }

    private func apply(_ document: PasswordVaultDocument, key: SymmetricKey, file: VaultFile) {
        self.key = key
        iterations = max(file.iterations, VaultCrypto.minIterations)
        groups = document.groups
        entries = document.entries
        isUnlocked = true
        hasVault = true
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

    func update(_ entry: PasswordEntry) {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        var updated = entry
        updated.normalizeTags()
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

    var rootGroups: [PasswordGroup] { groups.filter { $0.parentID == nil } }

    func children(of parent: UUID?) -> [PasswordGroup] {
        groups.filter { $0.parentID == parent }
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

    @discardableResult
    func addGroup(name: String, parent: UUID?) -> UUID {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var group = PasswordGroup(parentID: parent, name: trimmed.isEmpty ? AppLanguage.localized("新分组") : trimmed)
        group.icon = "folder"
        groups.append(group)
        scheduleSave()
        return group.id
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

    /// 删除分组：子分组上提到父级，记录并入父分组——不删数据，避免误操作丢密码
    func deleteGroup(_ id: UUID) {
        guard let group = groups.first(where: { $0.id == id }) else { return }
        let moveTo = group.parentID ?? defaultGroupID
        for index in groups.indices where groups[index].parentID == id {
            groups[index].parentID = moveTo
        }
        for index in entries.indices where entries[index].groupID == id {
            entries[index].groupID = moveTo
        }
        groups.removeAll { $0.id == id }
        // 顶层全删光时补一个默认分组，保证永远有地方放记录
        if groups.isEmpty {
            groups = [PasswordGroup(parentID: nil, name: AppLanguage.localized("默认"))]
        }
        scheduleSave()
    }

    /// 把分组挪到另一个分组下（nil = 顶层），会拒绝挪到自己或自己的子孙下面
    func moveGroup(_ id: UUID, to parent: UUID?) {
        guard id != parent, let index = groups.firstIndex(where: { $0.id == id }) else { return }
        if let parent, isDescendant(parent, of: id) { return }
        groups[index].parentID = parent
        scheduleSave()
    }

    private func isDescendant(_ candidate: UUID, of ancestor: UUID) -> Bool {
        var cursor: UUID? = candidate
        var guardCount = 0
        while let id = cursor, guardCount < 32 {
            if id == ancestor { return true }
            cursor = groups.first { $0.id == id }?.parentID
            guardCount += 1
        }
        return false
    }

    /// 某分组下的记录；含子分组时递归收集
    func entries(in groupID: UUID?, includeSubgroups: Bool = true) -> [PasswordEntry] {
        guard let groupID else {
            return entries.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
        var wanted: Set<UUID> = [groupID]
        if includeSubgroups {
            var changed = true
            while changed {
                changed = false
                for group in groups where group.parentID != nil {
                    if let parent = group.parentID, wanted.contains(parent), !wanted.contains(group.id) {
                        wanted.insert(group.id)
                        changed = true
                    }
                }
            }
        }
        return entries
            .filter { wanted.contains($0.groupID) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// 关键字搜索（标题/用户名/URL/备注/标签），可在某分组范围内收窄
    func query(_ text: String, groupID: UUID? = nil, includeSubgroups: Bool = true) -> [PasswordEntry] {
        let keyword = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = entries(in: groupID, includeSubgroups: includeSubgroups)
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
        guard let key else { return }
        let document = PasswordVaultDocument(version: 1, groups: groups, entries: entries)
        do {
            try write(document, key: key, salt: nil)
        } catch {
            logger.error("写入 vault 失败：\(error.localizedDescription)")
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
        let effectiveSalt = salt ?? Self.readFile(vaultURL).flatMap { Data(base64Encoded: $0.salt) } ?? VaultCrypto.randomSalt()
        let plain = try JSONEncoder().encode(document)
        let file = try VaultCrypto.seal(plain, key: key, salt: effectiveSalt, iterations: iterations)
        let data = try JSONEncoder().encode(file)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try data.write(to: vaultURL, options: .atomic)
        hasVault = true
    }
}
