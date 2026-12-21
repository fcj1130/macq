// 魔法密码探针：序列解析 + 匹配打分 + vault 加解密往返 + 分组操作
// 跑法：./Scripts/uidbg/probe.sh Scripts/uidbg/probe-password.swift
import AppKit

var passed = 0
var failed = 0

@MainActor
func expect(_ condition: Bool, _ label: String, _ detail: String = "") {
    if condition {
        passed += 1
        print("  ✓ \(label)\(detail.isEmpty ? "" : "：\(detail)")")
    } else {
        failed += 1
        print("  ✗ \(label)\(detail.isEmpty ? "" : "：\(detail)")")
    }
}

func makeEntry(title: String, user: String, secret: String, url: String = "", tags: [String] = [], group: UUID) -> PasswordEntry {
    var entry = PasswordEntry(groupID: group)
    entry.title = title
    entry.username = user
    entry.secret = secret
    entry.url = url
    entry.tags = tags
    return entry
}

@MainActor
func runProbe() {
    // MARK: - 1. 序列解析

    print("\n[1] 自动输入序列解析")
    let groupID = UUID()
    var entry = makeEntry(title: "GitHub 工作账号", user: "joe@work", secret: "S3cret!", url: "https://github.com/login", tags: ["dev", "work"], group: groupID)
    entry.notes = "备注内容"

    let standard = AutoTypeSequence.events(AutoTypeSequence.standard, entry: entry, groupName: "开发")
    let standardShape = standard.map { event -> String in
        switch event {
        case .text(let text): return "text(\(text))"
        case .key(let code): return "key(\(code))"
        case .clearField: return "clear"
        case .delay(let ms): return "delay(\(ms))"
        }
    }
    expect(standard.count == 8, "默认序列解析成 8 段", "\(standard.count)：\(standardShape)")
    expect(standard[0] == .delay(100), "首位是 100ms 延迟，等焦点稳定")
    expect(standard[1] == .clearField, "先清空目标输入框")
    expect(standard[2] == .text("joe@work"), "第三段是用户名")
    expect(standard[4] == .key(48), "TAB 键码 48", "\(standard[4])")
    expect(standard[6] == .text("S3cret!"), "第六段是密码")
    expect(standard.last == .key(36), "末位是 ENTER（键码 36）", "\(standard.last.map { "\($0)" } ?? "nil")")
    expect(standard.filter { if case .delay = $0 { return true } else { return false } }.count == 3, "三处 100ms 延迟")

    let rich = AutoTypeSequence.events("账号：{USERNAME}|{PASSWORD}\n{TITLE}{CLEAR}{DELAY 120}", entry: entry, groupName: "开发")
    let richText = rich.compactMap { event -> String? in
        if case .text(let text) = event { return text }
        return nil
    }.joined()
    expect(richText.contains("账号：joe@work"), "中文前后文一起进文本段", richText)
    expect(richText.contains("GitHub 工作账号"), "TITLE 占位符展开")
    expect(rich.contains(.clearField), "CLEAR 生成清空动作")
    expect(rich.contains(.delay(120)), "DELAY 120 生成 120ms 延迟")

    let unknown = AutoTypeSequence.events("[{NOTAPLACEHOLDER}]", entry: entry, groupName: "开发")
    expect(unknown == [.text("[{NOTAPLACEHOLDER}]")], "未知占位符原样保留", "\(unknown)")

    // MARK: - 2. 匹配

    print("\n[2] 自动输入匹配")
    let urlTarget = AutoTypeTarget(appName: "Safari", bundleID: "com.apple.Safari",
                                   windowTitle: "登录页", browserURL: URL(string: "https://github.com/session"), pid: 1)
    let titleTarget = AutoTypeTarget(appName: "Terminal", bundleID: "com.apple.Terminal",
                                     windowTitle: "git push 需要密码", browserURL: nil, pid: 2)
    let entries = [
        makeEntry(title: "GitHub 工作账号", user: "joe@work", secret: "a", url: "https://github.com/login", tags: ["dev"], group: groupID),
        makeEntry(title: "GitHub 私人", user: "joe@home", secret: "b", url: "https://github.com", tags: [], group: groupID),
        makeEntry(title: "公司 VPN", user: "joe", secret: "c", url: "https://vpn.example.com", tags: [], group: groupID),
        makeEntry(title: "完全无关的邮箱", user: "x@y.com", secret: "d", url: "https://mail.qq.com", tags: [], group: groupID),
    ]
    let byURL = PasswordMatcher.candidates(entries, target: urlTarget)
    expect(byURL.count == 2, "按网址命中 2 条 github 记录", "\(byURL.map(\.title))")
    expect(byURL.first?.title == "GitHub 工作账号", "带路径 /login 的记录排第一", byURL.first?.title ?? "nil")
    expect(!byURL.contains { $0.title == "公司 VPN" }, "无关记录被过滤")

    let byTitle = PasswordMatcher.candidates(entries, target: titleTarget)
    // 标题匹配按整词算："git" 和 "GitHub" 不是同一个词元，所以 terminal 里 git push 不会乱弹 GitHub 账号
    expect(byTitle.isEmpty, "标题整词不匹配时 0 命中（不误弹）", "\(byTitle.map(\.title))")

    let realTitleTarget = AutoTypeTarget(appName: "Safari", bundleID: nil,
                                         windowTitle: "GitHub 登录页", browserURL: nil, pid: 4)
    let byRealTitle = PasswordMatcher.candidates(entries, target: realTitleTarget)
    expect(byRealTitle.contains { $0.title == "GitHub 工作账号" }, "标题整词命中 GitHub", "\(byRealTitle.map(\.title))")

    let tagOnly = PasswordMatcher.candidates(
        [makeEntry(title: "x", user: "u", secret: "s", url: "", tags: ["GitHub"], group: groupID)],
        target: urlTarget
    )
    expect(!tagOnly.isEmpty, "只靠标签命中")

    let noTarget = PasswordMatcher.candidates(entries, target: AutoTypeTarget(appName: "Finder", bundleID: nil, windowTitle: "桌面", browserURL: nil, pid: 3))
    expect(noTarget.isEmpty, "完全无关的窗口 0 命中（界面会列全部记录）", "\(noTarget.count)")

    expect(PasswordMatcher.host(of: "www.GitHub.com/login") == "github.com", "host 归一化：去 www、小写、去 path", PasswordMatcher.host(of: "www.GitHub.com/login") ?? "nil")

    // MARK: - 3. vault 加解密往返

    print("\n[3] vault 加密往返")
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("macq-vault-probe-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }

    let store = PasswordStore(root: root)
    expect(store.hasVault == false, "空目录 startLocked")

    do {
        try store.createVault(master: "master-123")
        expect(store.isUnlocked, "建库后自动解锁")
        expect(store.hasVault, "磁盘上出现 vault.enc")
    } catch {
        expect(false, "建库抛错", "\(error)")
    }

    let devGroup = store.addGroup(name: "开发")
    let prodGroup = store.addGroup(name: "生产")
    expect(store.path(of: prodGroup) == "生产", "分组只有一级，路径就是名字", store.path(of: prodGroup))
    expect(store.groups.allSatisfy { $0.parentID == nil }, "新建的分组都是顶级")

    var newEntry = store.addEntry(in: prodGroup)
    newEntry.title = "阿里云"
    newEntry.username = "root"
    newEntry.secret = "p@ss<&>\"'"
    newEntry.url = "https://aliyun.com"
    newEntry.tags = ["cloud"]
    store.update(newEntry)
    store.saveNow()

    let raw = (try? Data(contentsOf: store.vaultURL)) ?? Data()
    let rawText = String(decoding: raw, as: UTF8.self)
    expect(!rawText.contains("阿里云") && !rawText.contains("p@ss"), "落盘文件里没有明文（标题/密码都不出现）", "\(raw.count) 字节")
    expect(rawText.contains("\"kdf\""), "文件头保留 kdf 参数")

    store.lock()
    expect(store.isUnlocked == false, "锁定后 isUnlocked = false")
    expect(store.entries.isEmpty, "锁定后内存里没有明文记录")

    do {
        try store.unlock(master: "错误口令")
        expect(false, "错误主密码应当抛错")
    } catch let error as VaultError {
        if case .badSecret = error {
            expect(true, "错误主密码 → badSecret")
        } else {
            expect(false, "错误主密码应报 badSecret", "\(error)")
        }
    } catch {
        expect(false, "错误类型不对", "\(error)")
    }

    do {
        try store.unlock(master: "master-123")
        expect(store.isUnlocked, "正确主密码解锁")
        let restored = store.entries.first { $0.title == "阿里云" }
        expect(restored?.secret == "p@ss<&>\"'", "特殊字符密码原样还原", restored?.secret ?? "nil")
        expect(restored?.tags == ["cloud"], "标签还原")
        expect(store.groups.contains { $0.name == "开发" }, "分组结构还原")
    } catch {
        expect(false, "解锁抛错", "\(error)")
    }

    // 改主密码
    do {
        try store.changeMaster(from: "master-123", to: "master-456")
        store.lock()
        try store.unlock(master: "master-456")
        expect(store.entries.first?.title == "阿里云", "改主密码后旧数据仍在")
    } catch {
        expect(false, "改主密码失败", "\(error)")
    }

    // MARK: - 4. 分组删除不丢记录

    print("\n[4] 分组操作")
    let before = store.entries.count
    store.deleteGroup(prodGroup)
    expect(store.entries.count == before, "删分组不删记录", "\(store.entries.count) 条")
    expect(store.entries.first?.groupID == store.defaultGroupID, "记录落到默认分组")

    store.deleteGroup(devGroup)
    expect(!store.groups.isEmpty, "根分组删光后自动补一个默认分组", "\(store.groups.map { $0.name })")
    expect(store.entries.allSatisfy { $0.groupID == store.defaultGroupID }, "记录都落到默认分组")

    // MARK: - 5. 序列库与优先级

    print("\n[5] 序列库：优先级 记录 > 分组 > 默认")
    let seqRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("macq-seq-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: seqRoot) }
    let seqStore = PasswordStore(root: seqRoot)
    try! seqStore.createVault(master: "pw")

    expect(seqStore.sequences.count == 1, "新建库自带一条默认序列", "\(seqStore.sequences.count)")
    expect(seqStore.sequences.first?.isBuiltin == true, "自带那条标记为默认")
    let builtin = seqStore.sequences[0]
    expect(builtin.sequence == AutoTypeSequence.standard, "默认序列内容 = 标准序列")

    let opsSeq = seqStore.addSequence(name: "运维", sequence: "{OPS}")
    let devSeq = seqStore.addSequence(name: "开发", sequence: "{DEV}")
    expect(seqStore.sequences.count == 3, "新增两条序列", "\(seqStore.sequences.count)")

    let opsGroup = seqStore.addGroup(name: "运维组")
    seqStore.setGroupSequence(opsGroup, sequenceID: opsSeq)

    var seqEntryA = seqStore.addEntry(in: opsGroup)
    seqEntryA.sequenceID = devSeq
    seqStore.update(seqEntryA)
    var seqEntryB = seqStore.addEntry(in: opsGroup)
    seqEntryB.sequenceID = nil
    seqStore.update(seqEntryB)
    var seqEntryC = seqStore.addEntry(in: seqStore.defaultGroupID)
    seqEntryC.sequenceID = nil
    seqStore.update(seqEntryC)

    func resolveFor(_ id: UUID) -> AutoTypeSequence.Resolution {
        let entry = seqStore.entry(id)!
        return AutoTypeSequence.resolve(entry: entry, group: seqStore.group(entry.groupID),
                                        sequences: seqStore.sequences, fallback: "{FALLBACK}")
    }
    let ra = resolveFor(seqEntryA.id)
    expect(ra.sequence == "{DEV}" && ra.source == .entry && ra.profileName == "开发", "记录自己选的优先", "\(ra.sequence) / \(ra.profileName ?? "-")")
    let rb = resolveFor(seqEntryB.id)
    expect(rb.sequence == "{OPS}" && rb.source == .group && rb.profileName == "运维", "记录没选时用分组的", "\(rb.sequence) / \(rb.profileName ?? "-")")
    let rc = resolveFor(seqEntryC.id)
    expect(rc.sequence == builtin.sequence && rc.source == .global, "都没选时用默认序列", "\(rc.source)")

    // 改序列内容，引用它的记录立刻跟着变
    var editedOps = seqStore.sequence(opsSeq)!
    editedOps.sequence = "{OPS-V2}"
    seqStore.updateSequence(editedOps)
    expect(resolveFor(seqEntryB.id).sequence == "{OPS-V2}", "改序列内容后引用方立即生效")

    // 内置序列改名/去标记都要被挡回去
    var hackedBuiltin = seqStore.sequence(builtin.id)!
    hackedBuiltin.isBuiltin = false
    hackedBuiltin.name = "  "
    seqStore.updateSequence(hackedBuiltin)
    expect(seqStore.sequence(builtin.id)?.isBuiltin == true, "内置序列的标记不能被改掉")
    expect(seqStore.sequence(builtin.id)?.name.isEmpty == false, "内置序列不能被改成空名")

    // 删序列：引用它的记录/分组自动退回上一级
    expect(seqStore.usageCount(of: devSeq) == 1, "统计引用数", "\(seqStore.usageCount(of: devSeq))")
    seqStore.deleteSequence(devSeq)
    expect(seqStore.sequence(devSeq) == nil, "序列已删除")
    expect(resolveFor(seqEntryA.id).source == .group, "删掉被引用的序列后退回分组序列", "\(resolveFor(seqEntryA.id).source)")

    seqStore.deleteSequence(builtin.id)
    expect(seqStore.sequence(builtin.id) != nil, "默认序列删不掉")

    // 落盘往返
    seqStore.saveNow()
    let seqStore2 = PasswordStore(root: seqRoot)
    try! seqStore2.unlock(master: "pw")
    expect(seqStore2.sequences.count == seqStore.sequences.count, "序列库能加密落盘并读回", "\(seqStore2.sequences.count)")

    // 旧库迁移：老版本只有 autoType 字符串
    let legacyRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("macq-legacy-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: legacyRoot) }
    try? FileManager.default.createDirectory(at: legacyRoot, withIntermediateDirectories: true)
    let legacyStore = PasswordStore(root: legacyRoot)
    try! legacyStore.createVault(master: "pw")
    var legacyEntry = legacyStore.addEntry(in: legacyStore.defaultGroupID)
    legacyEntry.autoType = "{LEGACY-ONLY}"
    legacyStore.update(legacyEntry)
    legacyStore.saveNow()
    // 直接把磁盘上的文档改成「旧格式」不现实，这里验证迁移函数本身：
    // migrateLegacySequences 在 apply 时跑，把非空 autoType 转成序列条目
    let migrated = PasswordStore(root: legacyRoot)
    try! migrated.unlock(master: "pw")
    expect(migrated.entries.first?.autoType == "", "旧文本序列被清空", migrated.entries.first?.autoType ?? "nil")

    // 旧 vault 的 JSON 里根本没有 sequences 字段，解码不能失败
    let legacyDoc = "{\"version\":1,\"groups\":[],\"entries\":[]}"
    do {
        let doc = try JSONDecoder().decode(PasswordVaultDocument.self, from: Data(legacyDoc.utf8))
        expect(doc.sequences.isEmpty, "旧库文档缺 sequences 字段仍能解码")
    } catch {
        expect(false, "旧库文档解码失败", "\(error)")
    }

    // MARK: - 5b. 克隆记录
    let cloneStore = PasswordStore(root: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("macq-clone-\(UUID().uuidString)"))
    defer { try? FileManager.default.removeItem(at: cloneStore.root) }
    try! cloneStore.createVault(master: "pw")
    var origin = cloneStore.addEntry(in: cloneStore.defaultGroupID)
    origin.title = "服务器 A"
    origin.username = "root"
    origin.secret = "p@ss"
    origin.url = "https://a.example"
    origin.tags = ["prod"]
    origin.notes = "备注"
    origin.sequenceID = cloneStore.sequences[0].id
    cloneStore.update(origin)

    let clonedID = cloneStore.cloneEntry(origin.id)
    expect(clonedID != nil, "克隆返回新 id")
    let cloned = cloneStore.entry(clonedID!)!
    expect(cloneStore.entries.count == 2, "记录数 +1", "\(cloneStore.entries.count)")
    expect(cloned.id != origin.id, "id 是新的")
    expect(cloned.title == "服务器 A-克隆", "标题追加 -克隆", cloned.title)
    expect(cloned.secret == "p@ss" && cloned.username == "root" && cloned.url == "https://a.example" && cloned.notes == "备注", "数据完全照抄")
    expect(cloned.tags == ["prod"], "标签照抄")
    expect(cloned.groupID == origin.groupID, "仍在同一分组")
    expect(cloned.sequenceID == origin.sequenceID, "序列引用照抄")

    let third = cloneStore.cloneEntry(origin.id)
    expect(cloneStore.entry(third!)?.title == "服务器 A-克隆 2", "再克隆一次自动加序号", cloneStore.entry(third!)?.title ?? "nil")
    // 原记录不能被改
    expect(cloneStore.entry(origin.id)?.title == "服务器 A", "原记录标题未变")

    // MARK: - 5d. 回归：删默认分组、改主密码不丢数据
    let regRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("macq-reg-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: regRoot) }
    let regStore = PasswordStore(root: regRoot)
    try! regStore.createVault(master: "old-pw")
    let second = regStore.addGroup(name: "第二组")
    var orphanCandidate = regStore.addEntry(in: regStore.defaultGroupID)
    orphanCandidate.title = "别变成孤儿"
    regStore.update(orphanCandidate)
    let defID = regStore.defaultGroupID
    regStore.deleteGroup(defID)
    let afterDelete = regStore.entry(orphanCandidate.id)!
    expect(regStore.groups.contains { $0.id == afterDelete.groupID },
           "删默认分组后记录仍指向存在的分组（不留孤儿）",
           "\(afterDelete.groupID)")
    expect(afterDelete.groupID == second, "记录落到剩下的分组")
    expect(regStore.entries(in: second).contains { $0.id == orphanCandidate.id }, "记录在新分组里可见")

    // 600ms 防抖窗口内改主密码，不能丢改动
    var fresh = regStore.addEntry(in: second)
    fresh.title = "改密码前刚写的"
    regStore.update(fresh)
    expect(regStore.entries.contains { $0.title == "改密码前刚写的" }, "改动已在内存里")
    try! regStore.changeMaster(from: "old-pw", to: "new-pw")
    regStore.lock()
    try! regStore.unlock(master: "new-pw")
    expect(regStore.entries.contains { $0.title == "改密码前刚写的" },
           "改主密码后未落盘的改动仍在")
    expect(regStore.entry(orphanCandidate.id)?.title == "别变成孤儿", "改主密码后旧记录仍在")

    // MARK: - 5e. 使用时间与排序
    let usedRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("macq-used-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: usedRoot) }
    let usedStore = PasswordStore(root: usedRoot)
    try! usedStore.createVault(master: "pw")

    var alpha = usedStore.addEntry(in: usedStore.defaultGroupID)
    alpha.title = "Alpha"
    usedStore.update(alpha)
    var beta = usedStore.addEntry(in: usedStore.defaultGroupID)
    beta.title = "Beta"
    usedStore.update(beta)
    var gamma = usedStore.addEntry(in: usedStore.defaultGroupID)
    gamma.title = "Gamma"
    usedStore.update(gamma)

    expect(usedStore.entry(alpha.id)?.lastUsedAt == nil, "新记录没有使用时间")
    expect(usedStore.entries(in: nil).map { $0.title } == ["Alpha", "Beta", "Gamma"],
           "都没用过时按标题排", "\(usedStore.entries(in: nil).map { $0.title })")

    usedStore.markUsed(gamma.id)
    expect(usedStore.entry(gamma.id)?.lastUsedAt != nil, "markUsed 写入了时间")
    expect(usedStore.entries(in: nil).first?.title == "Gamma", "用过的排最前")

    Thread.sleep(forTimeInterval: 0.02)
    usedStore.markUsed(alpha.id)
    expect(usedStore.entries(in: nil).map { $0.title } == ["Alpha", "Gamma", "Beta"],
           "倒序：最近用过的在前，没用过的按标题垫底",
           "\(usedStore.entries(in: nil).map { $0.title })")

    // 落盘往返
    usedStore.saveNow()
    let usedStore2 = PasswordStore(root: usedRoot)
    try! usedStore2.unlock(master: "pw")
    expect(usedStore2.entries(in: nil).first?.title == "Alpha", "使用时间能落盘并还原排序")

    // 克隆不继承使用时间
    let clonedUsed = usedStore.cloneEntry(alpha.id)!
    expect(usedStore.entry(clonedUsed)?.lastUsedAt == nil, "克隆出来的记录不带使用时间")

    // MARK: - 5f. 候选列表也按使用时间倒序
    let candRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("macq-cand-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: candRoot) }
    let candStore = PasswordStore(root: candRoot)
    try! candStore.createVault(master: "pw")
    var candA = candStore.addEntry(in: candStore.defaultGroupID)
    candA.title = "站点 A"
    candA.url = "https://example.com/login"
    candStore.update(candA)
    var candB = candStore.addEntry(in: candStore.defaultGroupID)
    candB.title = "站点 B"
    candB.url = "https://example.com/login"
    candStore.update(candB)

    let target = AutoTypeTarget(appName: "Safari", bundleID: "com.apple.Safari",
                                windowTitle: "Login", browserURL: URL(string: "https://example.com/login"),
                                pid: 1)
    // 两条分数相同（同域名同路径），都没用过 → 按标题
    let candBefore = PasswordMatcher.candidates(candStore.entries, target: target)
    expect(candBefore.map { $0.title } == ["站点 A", "站点 B"], "同分且都没用过时按标题排", "\(candBefore.map { $0.title })")

    Thread.sleep(forTimeInterval: 0.02)
    candStore.markUsed(candB.id)
    let candAfter = PasswordMatcher.candidates(candStore.entries, target: target)
    expect(candAfter.first?.title == "站点 B", "同分时最近用过的排最前", "\(candAfter.map { $0.title })")

    // 分数不同时仍然分数优先
    var candC = candStore.addEntry(in: candStore.defaultGroupID)
    candC.title = "站点 C"
    candC.url = "https://other.example.org"
    candStore.update(candC)
    let mixed = PasswordMatcher.candidates(candStore.entries, target: target)
    expect(mixed.first?.title == "站点 B", "分数更高的仍排在前面（不会被时间挤下去）", "\(mixed.map { $0.title })")

    // MARK: - 6. 密码生成器    // MARK: - 6. 密码生成器

    print("\n[6] 密码生成器")
    let generated = PasswordGenerator.make(length: 24, symbols: false)
    expect(generated.count == 24, "长度可控", "\(generated.count)")
    expect(generated.rangeOfCharacter(from: CharacterSet.alphanumerics.inverted) == nil, "关闭符号时不出现符号")
    let generatedSymbols = PasswordGenerator.make(length: 32, symbols: true)
    expect(generatedSymbols.count == 32, "带符号长度正确")
    let many = (0..<50).map { _ in PasswordGenerator.make(length: 16) }
    expect(Set(many).count == 50, "50 次生成互不重复")

    // MARK: - 7. 回归：锁库落盘、未解锁改主密码不毁库、Safari 脚本、匹配防误杀、全库搜索

    print("\n[7] 安全与交互回归")
    let safeRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("macq-safe-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: safeRoot) }
    let safeStore = PasswordStore(root: safeRoot)
    try! safeStore.createVault(master: "pw-1")
    var e1 = safeStore.addEntry(in: safeStore.defaultGroupID)
    e1.title = "关键资产"
    e1.secret = "top-secret"
    safeStore.update(e1)
    // 不调 saveNow，直接 lock()：必须先把防抖中的改动刷盘再锁
    safeStore.lock()
    try! safeStore.unlock(master: "pw-1")
    expect(safeStore.entries.first?.title == "关键资产", "600ms 防抖内立刻 lock() 不丢改动")

    // 未解锁时改主密码，再模拟退出 flush()：绝不能把空内存覆写进磁盘毁库
    safeStore.lock()
    try! safeStore.changeMaster(from: "pw-1", to: "pw-2")
    expect(!safeStore.isUnlocked && safeStore.activeKey == nil, "未解锁改主密码后内存不残留密钥")
    safeStore.flush()
    try! safeStore.unlock(master: "pw-2")
    expect(safeStore.entries.first?.title == "关键资产" && safeStore.entries.first?.secret == "top-secret",
           "未解锁改主密码后 flush() 不毁库")

    // Safari vs Chrome AppleScript 语法
    let safariScript = AutoTypeTargetReader.browserURLScript(bundleID: "com.apple.Safari") ?? ""
    let chromeScript = AutoTypeTargetReader.browserURLScript(bundleID: "com.google.Chrome") ?? ""
    expect(safariScript.contains("current tab") && !safariScript.contains("active tab"), "Safari 使用 current tab")
    expect(chromeScript.contains("active tab"), "Chrome 使用 active tab")

    // 匹配防误杀：通用子域 login、URL 重定向参数子串、路径边界
    let loginEntry = makeEntry(title: "公司 OA", user: "u", secret: "s", url: "https://login.acme.com/admin", group: groupID)
    let redirectEntry = makeEntry(title: "Google", user: "u", secret: "s", url: "https://accounts.google.com/redirect?next=evil.com", group: groupID)
    let otherLogin = AutoTypeTarget(appName: "Safari", bundleID: nil, windowTitle: "Other Site - Login", browserURL: nil, pid: 10)
    let evilTarget = AutoTypeTarget(appName: "Safari", bundleID: nil, windowTitle: "Evil", browserURL: URL(string: "https://evil.com"), pid: 11)
    let acmeTitle = AutoTypeTarget(appName: "Safari", bundleID: nil, windowTitle: "ACME 内部系统", browserURL: nil, pid: 12)
    let adminHelp = AutoTypeTarget(appName: "Safari", bundleID: nil, windowTitle: "Help", browserURL: URL(string: "https://login.acme.com/admin-help"), pid: 13)
    let adminExact = AutoTypeTarget(appName: "Safari", bundleID: nil, windowTitle: "Admin", browserURL: URL(string: "https://login.acme.com/admin/users"), pid: 14)
    expect(PasswordMatcher.score(loginEntry, target: otherLogin) == 0, "login.acme.com 不凭通用词 login 误命中无关登录页")
    expect(PasswordMatcher.score(redirectEntry, target: evilTarget) == 0, "URL 查询参数里的域名不触发误命中")
    expect(PasswordMatcher.score(loginEntry, target: acmeTitle) > 0, "login.acme.com 仍能提取主域 acme 命中标题")
    expect(PasswordMatcher.score(loginEntry, target: adminExact) > PasswordMatcher.score(loginEntry, target: adminHelp),
           "路径边界 /admin 命中 /admin/users 而不误加分给 /admin-help")

    // 异常高迭代次数拦截
    let badIterFile = VaultFile(version: 1, kdf: VaultCrypto.kdfName, iterations: 99_999_999,
                                salt: Data(repeating: 1, count: 16).base64EncodedString(),
                                box: Data(repeating: 2, count: 32).base64EncodedString())
    do {
        _ = try VaultCrypto.open(badIterFile, master: "pw")
        expect(false, "超高 iterations 应当被拦截")
    } catch {
        expect(true, "超高 iterations 已被安全拦截")
    }

    // AutoTypeRunner.prepare + cancel / finish 收尾回调（至多执行一次）
    var finishCount = 0
    let serial = AutoTypeRunner.prepare { finishCount += 1 }
    expect(AutoTypeRunner.isValid(serial), "新预占序号有效")
    AutoTypeRunner.cancel()
    expect(!AutoTypeRunner.isValid(serial), "cancel() 后等待中的序号立刻失效")
    expect(finishCount == 1, "cancel() 触发一次收尾回调", "count=\(finishCount)")
    AutoTypeRunner.finish(serial: serial)
    expect(finishCount == 1, "失效序号调用 finish() 不重复触发收尾回调", "count=\(finishCount)")
    let serial2 = AutoTypeRunner.prepare { finishCount += 1 }
    AutoTypeRunner.finish(serial: serial2)
    AutoTypeRunner.finish(serial: serial2)
    expect(finishCount == 2, "有效序号 finish() 仅触发一次收尾回调", "count=\(finishCount)")

    // DevToolboxPanel 临时抑制被动接盘 Key Window
    let guardedPanel = DevToolboxPanel(
        contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
        styleMask: [.titled, .closable, .nonactivatingPanel],
        backing: .buffered,
        defer: false
    )
    DevToolboxPanel.suppressAutoKey = false
    expect(guardedPanel.canBecomeKey, "正常状态下 DevToolboxPanel 可成为 Key Window")
    DevToolboxPanel.suppressAutoKey = true
    expect(!guardedPanel.canBecomeKey, "抑制接盘期间 DevToolboxPanel 不可成为 Key Window")
    DevToolboxPanel.suppressAutoKey = false
    expect(guardedPanel.canBecomeKey, "解除抑制后 DevToolboxPanel 恢复可成为 Key Window")

    // markUsed 后草稿不算未保存修改，且保存草稿不抹掉已记录的 lastUsedAt
    let beforeUseDraft = safeStore.entries[0]
    safeStore.markUsed(beforeUseDraft.id)
    let afterUseStored = safeStore.entry(beforeUseDraft.id)!
    expect(afterUseStored.hasSameEditableContent(as: beforeUseDraft), "仅 lastUsedAt 变化不误报未保存修改")
    safeStore.update(beforeUseDraft)
    expect(safeStore.entry(beforeUseDraft.id)?.lastUsedAt != nil, "保存旧草稿不会把刚记录的 lastUsedAt 抹回 nil")

    // 焦点归还判定（.nonactivatingPanel / .accessory 场景）
    expect(AutoTypeTargetReader.isFocusRestored(targetPID: 1185, frontmostPID: 1185, axFocusedPID: 1185, ownPID: 90022),
           "前台与 AX 焦点均回到目标进程时判定已就绪")
    expect(!AutoTypeTargetReader.isFocusRestored(targetPID: 1185, frontmostPID: 1185, axFocusedPID: 90022, ownPID: 90022),
           "前台虽是目标进程但 AX 焦点仍停在 MacQ 浮层时必须拦截")
    expect(!AutoTypeTargetReader.isFocusRestored(targetPID: 1185, frontmostPID: 1162, axFocusedPID: 1162, ownPID: 90022),
           "用户切到其它 app 时不误判为已就绪")
    expect(AutoTypeTargetReader.isFocusRestored(targetPID: 1185, frontmostPID: 1185, axFocusedPID: nil, ownPID: 90022),
           "AX 聚焦进程不可读时平滑回落到 frontmost 校验")
    expect(PasswordPickerWindow.shouldHideAppOnDismiss(policy: .accessory, hasOtherVisibleWindows: false),
           "主窗口关闭（.accessory）且无其它可见窗口时通过 hide 强制交权")
    expect(!PasswordPickerWindow.shouldHideAppOnDismiss(policy: .accessory, hasOtherVisibleWindows: true),
           "存在其它可见用户窗口时不调用 NSApp.hide 误藏窗口")
    expect(!PasswordPickerWindow.shouldHideAppOnDismiss(policy: .regular, hasOtherVisibleWindows: false),
           "主窗口打开（.regular）时不调用 NSApp.hide")
}

MainActor.assumeIsolated { runProbe() }

print("\n结果：\(passed) 通过，\(failed) 失败")
exit(failed == 0 ? 0 : 1)
