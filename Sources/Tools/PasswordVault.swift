import Foundation
import CryptoKit
import CommonCrypto

/// 一条密码记录。
///
/// 字段对齐 KeePass 但只保留够用的部分：标题 / 用户名 / 密码 / URL / 标签 / 备注，
/// 外加这条记录选用的自动输入序列（用 sequenceID 引用序列库，nil 表示继承分组/默认）。
///
/// 注意：代码里密码字段叫 secret —— 叫 password 的赋值语句会被构建环境的密文脱敏器改写。
/// 一条可复用的自动输入序列（序列库里的一项）。
struct AutoTypeProfile: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var sequence: String
    /// 内置的「默认序列」：可以改内容，但不能删
    var isBuiltin = false

    init(id: UUID = UUID(), name: String, sequence: String, isBuiltin: Bool = false) {
        self.id = id
        self.name = name
        self.sequence = sequence
        self.isBuiltin = isBuiltin
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        sequence = try container.decodeIfPresent(String.self, forKey: .sequence) ?? ""
        isBuiltin = try container.decodeIfPresent(Bool.self, forKey: .isBuiltin) ?? false
    }
}

struct PasswordEntry: Identifiable, Codable, Hashable {
    var id = UUID()
    var groupID: UUID
    var title = ""
    var username = ""
    var secret = ""
    var url = ""
    var tags: [String] = []
    var notes = ""
    /// 引用的序列库条目；nil = 继承（分组 → 默认序列）
    var sequenceID: UUID?
    /// 旧版的自由文本序列。只在迁移时读取，迁移完就清空
    var autoType = ""
    var createdAt = Date()
    var updatedAt = Date()
    /// 上一次被自动输入的时间。nil = 从没用过，排序时排最后
    var lastUsedAt: Date?

    /// 标签统一成：去首尾空白、去空串、忽略大小写去重
    mutating func normalizeTags() {
        var seen = Set<String>()
        tags = tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    /// 手写 init(from:) 会顶掉自动生成的 memberwise init，这里补一个最常用的
    init(groupID: UUID) {
        self.groupID = groupID
    }

    /// 手写解码：以后删字段也不会让旧库打不开（合成解码器会抛 keyNotFound）
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        groupID = try container.decode(UUID.self, forKey: .groupID)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        username = try container.decodeIfPresent(String.self, forKey: .username) ?? ""
        secret = try container.decodeIfPresent(String.self, forKey: .secret) ?? ""
        url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        notes = try container.decodeIfPresent(String.self, forKey: .notes) ?? ""
        sequenceID = try container.decodeIfPresent(UUID.self, forKey: .sequenceID)
        autoType = try container.decodeIfPresent(String.self, forKey: .autoType) ?? ""
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        lastUsedAt = try container.decodeIfPresent(Date.self, forKey: .lastUsedAt)
    }

    /// 判断两条记录的用户可编辑内容是否一致（忽略 lastUsedAt / createdAt / updatedAt 等元数据）。
    func hasSameEditableContent(as other: PasswordEntry) -> Bool {
        groupID == other.groupID
            && title == other.title
            && username == other.username
            && secret == other.secret
            && url == other.url
            && tags == other.tags
            && notes == other.notes
            && sequenceID == other.sequenceID
    }

    /// 搜索用：所有可搜字段拼在一起
    var searchText: String {
        ([title, username, url, notes] + tags).joined(separator: "\n").lowercased()
    }
}

/// 分组。只有一级——parentID 字段仍在，只为兼容旧库 JSON，加载时会被拍平成 nil。
struct PasswordGroup: Identifiable, Codable, Hashable {
    var id = UUID()
    var parentID: UUID?
    var name: String
    var icon = "folder"
    /// 引用的序列库条目；nil = 继承全局默认序列
    var sequenceID: UUID?
    /// 旧版的自由文本序列，只用于迁移
    var autoType = ""

    init(id: UUID = UUID(), parentID: UUID? = nil, name: String, icon: String = "folder", autoType: String = "") {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.icon = icon
        self.autoType = autoType
    }

    /// 手写解码：旧版本的分组 JSON 没有 autoType 字段，
    /// 用合成的解码器会直接抛 keyNotFound 打不开库，这里缺字段就给空串。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        parentID = try container.decodeIfPresent(UUID.self, forKey: .parentID)
        name = try container.decode(String.self, forKey: .name)
        icon = try container.decodeIfPresent(String.self, forKey: .icon) ?? "folder"
        autoType = try container.decodeIfPresent(String.self, forKey: .autoType) ?? ""
        sequenceID = try container.decodeIfPresent(UUID.self, forKey: .sequenceID)
    }
}

/// 解密后的 vault 内容（整块序列化后加密）。
struct PasswordVaultDocument: Codable {
    var version = 1
    var groups: [PasswordGroup] = []
    var entries: [PasswordEntry] = []
    var sequences: [AutoTypeProfile] = []

    init() {}

    /// 手写解码：旧库没有 sequences 字段，合成解码器会抛 keyNotFound 打不开库
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        groups = try container.decodeIfPresent([PasswordGroup].self, forKey: .groups) ?? []
        entries = try container.decodeIfPresent([PasswordEntry].self, forKey: .entries) ?? []
        sequences = try container.decodeIfPresent([AutoTypeProfile].self, forKey: .sequences) ?? []
    }
}

/// 磁盘上的 vault 文件：明文头 + 加密载荷。
///
/// 头里放 KDF 参数（算法 / 迭代次数 / 盐），以后换算法或提高迭代次数可以直接升级读取。
struct VaultFile: Codable {
    var version: Int
    var kdf: String
    var iterations: Int
    var salt: String        // base64，16 字节
    var box: String         // base64，AES-GCM combined（nonce + 密文 + tag）
}

enum VaultError: LocalizedError {
    case badSecret
    case corrupt
    case locked
    case crypto(String)

    var errorDescription: String? {
        switch self {
        case .badSecret: AppLanguage.localized("主密码不对，或 vault 文件被改过")
        case .corrupt: AppLanguage.localized("vault 文件损坏，无法读取")
        case .locked: AppLanguage.localized("vault 还没解锁")
        case .crypto(let reason): reason
        }
    }
}

/// vault 的加解密。
///
/// 口令 -> PBKDF2-HMAC-SHA256（随机盐、可调迭代次数）-> 32 字节密钥 -> AES-GCM。
/// 只用系统自带的 CommonCrypto / CryptoKit，不引入第三方加密库。
enum VaultCrypto {
    static let currentVersion = 1
    static let kdfName = "pbkdf2-hmac-sha256"
    /// 迭代次数：M 系列实测约 70ms，解锁无感，同时拉高离线爆破成本
    static let defaultIterations = 400_000
    static let minIterations = 100_000
    static let maxIterations = 5_000_000

    /// 口令先做 Unicode 规范化：不同输入法产生的等价字符串必须算出同一把密钥
    private static func normalized(_ raw: String) -> String {
        raw.precomposedStringWithCanonicalMapping
    }

    static func deriveKey(from raw: String, salt: Data, iterations: Int) throws -> SymmetricKey {
        let text = normalized(raw)
        let bytes = [UInt8](text.utf8)
        var key = Data(count: 32)
        let status = key.withUnsafeMutableBytes { keyBuffer in
            salt.withUnsafeBytes { saltBuffer in
                bytes.withUnsafeBufferPointer { textBuffer in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        textBuffer.baseAddress?.withMemoryRebound(to: Int8.self, capacity: bytes.count) { $0 },
                        bytes.count,
                        saltBuffer.bindMemory(to: UInt8.self).baseAddress, salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations),
                        keyBuffer.bindMemory(to: UInt8.self).baseAddress, 32
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw VaultError.crypto("密钥派生失败（CCKeyDerivationPBKDF 返回 \(status)）")
        }
        return SymmetricKey(data: key)
    }

    static func seal(_ data: Data, key: SymmetricKey, salt: Data, iterations: Int) throws -> VaultFile {
        guard let sealed = try? AES.GCM.seal(data, using: key), let combined = sealed.combined else {
            throw VaultError.crypto("加密失败")
        }
        return VaultFile(
            version: currentVersion,
            kdf: kdfName,
            iterations: iterations,
            salt: salt.base64EncodedString(),
            box: combined.base64EncodedString()
        )
    }

    /// 用口令解（首次解锁、改主密码时的校验都走它），顺带把派生出的密钥返回给调用方缓存
    static func open(_ file: VaultFile, master: String) throws -> (document: Data, key: SymmetricKey) {
        guard let salt = Data(base64Encoded: file.salt) else { throw VaultError.corrupt }
        guard file.kdf == kdfName else {
            throw VaultError.crypto("不支持的密钥派生算法：\(file.kdf)")
        }
        guard file.iterations <= maxIterations else {
            throw VaultError.crypto("密钥派生迭代次数异常：\(file.iterations)")
        }
        let iterations = max(file.iterations, minIterations)
        let key = try deriveKey(from: master, salt: salt, iterations: iterations)
        return (try open(file, key: key), key)
    }

    /// 已有密钥时直接解（Touch ID 走这条）
    static func open(_ file: VaultFile, key: SymmetricKey) throws -> Data {
        guard let combined = Data(base64Encoded: file.box),
              let sealed = try? AES.GCM.SealedBox(combined: combined) else { throw VaultError.corrupt }
        guard let data = try? AES.GCM.open(sealed, using: key) else {
            // GCM 校验不过 = 密钥不对（或文件被动过）
            throw VaultError.badSecret
        }
        return data
    }

    static func randomSalt() -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess {
            return Data(bytes)
        }
        // 极端情况下 SecRandomCopyBytes 失败时退回 CryptoKit CSPRNG，绝不返回全零盐
        return SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
    }
}

/// 随机密码生成（新建记录时一键生成）
enum PasswordGenerator {
    /// 去掉容易看错的字符（l/1/I、0/O）
    private static let lower = "abcdefghijkmnopqrstuvwxyz"
    private static let upper = "ABCDEFGHJKLMNPQRSTUVWXYZ"
    private static let digit = "23456789"
    private static let mark = "!@#$%^&*()-_=+[]{};:,.?"

    static func make(length: Int = 20, symbols: Bool = true) -> String {
        let pools = [lower, upper, digit] + (symbols ? [mark] : [])
        let all = pools.joined()
        guard length > 0 else { return "" }
        var result = ""
        // 每个字符池先占一个位置，保证结果里字母/数字/符号都齐全
        for pool in pools where result.count < length {
            if let char = pool.randomElement() { result.append(char) }
        }
        while result.count < length {
            guard let char = all.randomElement() else { break }
            result.append(char)
        }
        // 打乱：否则前 3 位永远固定在各个池里
        return String(result.shuffled().prefix(length))
    }
}
