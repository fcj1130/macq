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

    let devGroup = store.addGroup(name: "开发", parent: nil)
    let prodGroup = store.addGroup(name: "生产", parent: devGroup)
    expect(store.path(of: prodGroup) == "开发 / 生产", "分组路径拼接", store.path(of: prodGroup))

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
        expect(store.children(of: nil).contains { $0.name == "开发" }, "分组结构还原")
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
    expect(store.entries.first?.groupID == devGroup, "记录并到父分组")
    expect(store.children(of: devGroup).isEmpty, "子分组已删")

    store.deleteGroup(devGroup)
    expect(!store.groups.isEmpty, "根分组删光后自动补一个默认分组", "\(store.groups.map(\.name))")
    expect(store.entries.allSatisfy { $0.groupID == store.defaultGroupID }, "记录都落到默认分组")

    // MARK: - 5. 密码生成器

    print("\n[5] 密码生成器")
    let generated = PasswordGenerator.make(length: 24, symbols: false)
    expect(generated.count == 24, "长度可控", "\(generated.count)")
    expect(generated.rangeOfCharacter(from: CharacterSet.alphanumerics.inverted) == nil, "关闭符号时不出现符号")
    let generatedSymbols = PasswordGenerator.make(length: 32, symbols: true)
    expect(generatedSymbols.count == 32, "带符号长度正确")
    let many = (0..<50).map { _ in PasswordGenerator.make(length: 16) }
    expect(Set(many).count == 50, "50 次生成互不重复")
}

MainActor.assumeIsolated { runProbe() }

print("\n结果：\(passed) 通过，\(failed) 失败")
exit(failed == 0 ? 0 : 1)
