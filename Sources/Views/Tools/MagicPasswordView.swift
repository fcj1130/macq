import AppKit
import SwiftUI

/// 魔法密码主界面：库浏览（分组 / 记录 / 详情）+ 设置。
struct MagicPasswordView: View {
    let tool: MagicPassword
    @AppStorage(AppLanguage.storageKey) private var languageRaw = AppLanguage.systemLanguage.rawValue

    private enum Page: String, CaseIterable, Identifiable {
        case vault, sequences, settings
        var id: String { rawValue }
    }

    private enum SheetKind: String, Identifiable {
        case create, change
        var id: String { rawValue }
    }

    @State private var page: Page = .vault
    @State private var selectedGroup: UUID?
    @State private var selection: UUID?
    @State private var draft: PasswordEntry?
    @State private var tagsText = ""
    @State private var search = ""
    @State private var reveal = false
    @State private var sheet: SheetKind?
    @State private var sheetError: String?
    @State private var masterA = ""
    @State private var masterB = ""
    @State private var masterOld = ""
    @State private var newGroupName = ""
    @State private var showNewGroup = false
    @State private var renameTarget: UUID?
    @State private var renameText = ""
    @State private var confirmDeleteEntry = false
    /// 点骰子后先弹框确认，这里存着「确认后就写进去」的新密码
    @State private var pendingSecret = ""
    @State private var confirmDeleteGroup = false
    /// 草稿是否有未保存改动（缓存成状态，避免依赖实时读取 store 的时机）
    @State private var unsaved = false
    /// 有未保存修改时想做的动作，等弹框选完再执行
    @State private var pendingExit: (() -> Void)?
    @State private var showUnsavedAlert = false
    /// 复制 / 无目标退化复制时的短暂操作反馈
    @State private var actionNotice: String?

    private func tr(_ key: String) -> String { AppLanguage.localized(key, languageRaw: languageRaw) }

    var body: some View {
        @Bindable var tool = tool
        VStack(spacing: 0) {
            header
            Divider()
            switch page {
            case .vault: vaultPage
            case .sequences: sequencesPage
            case .settings: settingsPage
            }
        }
        .sheet(item: $sheet) { kind in masterSheet(kind) }
        .alert(tr("新建分组"), isPresented: $showNewGroup) {
            TextField(tr("分组名称"), text: $newGroupName)
            Button(tr("取消"), role: .cancel) { newGroupName = "" }
            Button(tr("创建")) {
                let id = tool.store.addGroup(name: newGroupName)
                newGroupName = ""
                selectedGroup = id
            }
        }
        .alert(tr("重命名分组"), isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )) {
            TextField(tr("分组名称"), text: $renameText)
            Button(tr("取消"), role: .cancel) { renameTarget = nil }
            Button(tr("保存")) {
                if let target = renameTarget { tool.store.renameGroup(target, to: renameText) }
                renameTarget = nil
            }
        }
        .alert(tr("删除分组"), isPresented: $confirmDeleteGroup) {
            Button(tr("取消"), role: .cancel) {}
            Button(tr("删除"), role: .destructive) {
                if let deleted = selectedGroup, deleted != tool.store.defaultGroupID {
                    tool.store.deleteGroup(deleted)
                    self.selectedGroup = nil
                    if draft?.groupID == deleted {
                        draft?.groupID = tool.store.defaultGroupID
                        refreshUnsaved()
                    }
                }
            }
        } message: {
            Text(tr("分组下的记录不会删除，会并入默认分组。"))
        }
        .alert(tr("生成随机密码"), isPresented: Binding(
            get: { !pendingSecret.isEmpty },
            set: { if !$0 { pendingSecret = "" } }
        )) {
            Button(tr("取消"), role: .cancel) { pendingSecret = "" }
            Button(tr("替换密码")) {
                draft?.secret = pendingSecret
                pendingSecret = ""
            }
        } message: {
            Text(String(format: tr("将把当前密码替换为：%@"), pendingSecret))
        }
        .alert(tr("删除这条记录"), isPresented: $confirmDeleteEntry) {
            Button(tr("取消"), role: .cancel) {}
            Button(tr("删除"), role: .destructive) {
                if let selection {
                    tool.store.delete([selection])
                    clearSelection()
                }
            }
        } message: {
            Text(tr("删除后无法恢复。"))
        }
        .alert(tr("有未保存的修改"), isPresented: $showUnsavedAlert) {
            Button(tr("保存")) {
                saveDraft()
                runPendingExit()
            }
            Button(tr("不保存"), role: .destructive) { runPendingExit() }
            Button(tr("取消"), role: .cancel) {
                // 取消就留在原地，草稿原样保留
                pendingExit = nil
            }
        } message: {
            Text(tr("这条记录的修改还没保存，继续会丢掉。"))
        }
        .onChange(of: selection) { _, _ in loadDraft() }
        // 注意：draft 的改动**不**自动写库，必须点「保存」才落库（见 saveDraft）
        .onChange(of: draft) { _, _ in refreshUnsaved() }
        .onChange(of: tagsText) { _, new in
            guard var current = draft else { return }
            let tags = new
                .split(whereSeparator: { $0 == "," || $0 == "，" })
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard current.tags != tags else { return }
            current.tags = tags
            draft = current
        }
        .onChange(of: tool.store.isUnlocked) { _, unlocked in
            // 解锁后不自动选中记录；锁定时彻底清空 UI 里的草稿、搜索词与未完弹框。
            clearSelection()
            if !unlocked {
                pendingSecret = ""
                search = ""
                reveal = false
                masterA = ""
                masterB = ""
                masterOld = ""
                confirmDeleteEntry = false
                confirmDeleteGroup = false
                showUnsavedAlert = false
                pendingExit = nil
                actionNotice = nil
            }
        }
    }

    /// 取消选中：详情栏收起，回到两栏形态
    private func clearSelection() {
        selection = nil
        draft = nil
        tagsText = ""
    }

    // MARK: - 显式保存

    /// 草稿与库里那份不一致才算有改动
    private var hasUnsavedChanges: Bool { unsaved }

    private func refreshUnsaved() {
        guard let draft, let stored = tool.store.entry(draft.id) else {
            unsaved = false
            return
        }
        unsaved = !stored.hasSameEditableContent(as: draft)
    }

    private func saveDraft() {
        guard let draft else { return }
        tool.store.update(draft)
        tool.store.saveNow()
        // 回读库里的值：update 会补 updatedAt、规范化标签，同时回刷 tagsText 保持显示一致
        if let saved = tool.store.entry(draft.id) {
            self.draft = saved
            self.tagsText = saved.tags.joined(separator: ", ")
        } else {
            self.draft = nil
            self.tagsText = ""
        }
        refreshUnsaved()
    }

    /// 离开当前编辑（切记录 / 切分组 / 切页 / 锁库）前先拦一道
    private func confirmDiscard(_ action: @escaping () -> Void) {
        guard hasUnsavedChanges else {
            action()
            return
        }
        pendingExit = action
        showUnsavedAlert = true
    }

    private func runPendingExit() {
        let action = pendingExit
        pendingExit = nil
        action?()
    }

    private func loadDraft() {
        guard let id = selection, let entry = tool.store.entry(id) else {
            draft = nil
            tagsText = ""
            return
        }
        draft = entry
        tagsText = entry.tags.joined(separator: ", ")
        reveal = false
        refreshUnsaved()
    }

    // MARK: - 顶栏

    private var header: some View {
        HStack(spacing: 12) {
            Picker("", selection: Binding(
                get: { page },
                set: { next in confirmDiscard { page = next } }
            )) {
                Text(tr("密码库")).tag(Page.vault)
                Text(tr("自动序列")).tag(Page.sequences)
                Text(tr("设置")).tag(Page.settings)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 260)

            Spacer()

            if let actionNotice {
                Text(actionNotice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if tool.store.isUnlocked {
                Label(tr("已解锁"), systemImage: "lock.open")
                    .font(.caption)
                    .foregroundStyle(.green)
                Button(tr("立即锁定")) {
                    confirmDiscard {
                        tool.lockVault()
                        clearSelection()
                    }
                }
            } else if tool.store.hasVault {
                Label(tr("已锁定"), systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !tool.trusted {
                Label(tr("缺辅助功能权限"), systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - 库页面

    @ViewBuilder
    private var vaultPage: some View {
        VStack(spacing: 0) {
            // 保存失败必须看得见，否则用户以为存下了
            if let message = tool.store.lastError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(message)
                        .font(.system(size: 11))
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange)
            }
            Group {
                if !tool.store.hasVault {
                    createPanel
                } else if !tool.store.isUnlocked {
                    unlockPanel
                } else {
                    browser
                }
            }
        }
    }

    private var createPanel: some View {
        VStack(spacing: 14) {
            Image(systemName: "key.horizontal.fill")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.secondary)
            Text(tr("设置一个主密码"))
                .font(.system(size: 15, weight: .semibold))
            Text(tr("密码库用这个主密码派生的密钥加密保存在本机。主密码不落盘，忘了只能重建库。"))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            SecureField(tr("主密码"), text: $masterA)
                .textFieldStyle(.roundedBorder)
                .frame(width: 260)
            SecureField(tr("再次输入"), text: $masterB)
                .textFieldStyle(.roundedBorder)
                .frame(width: 260)
            strengthBar(masterA)
            Button(tr("创建密码库")) { createVault() }
                .keyboardShortcut(.defaultAction)
                .disabled(masterA.isEmpty || masterA != masterB)
            if let sheetError {
                Text(sheetError).font(.caption).foregroundStyle(.red)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private var unlockPanel: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.fill")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.secondary)
            Text(tr("输入主密码解锁"))
                .font(.system(size: 15, weight: .semibold))
            SecureField(tr("主密码"), text: $masterA)
                .textFieldStyle(.roundedBorder)
                .frame(width: 260)
                .onSubmit { unlock() }
            HStack(spacing: 10) {
                Button(tr("解锁")) { unlock() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(masterA.isEmpty)
                if tool.biometricEnabled && tool.biometricAvailable && VaultKeychain.hasKey {
                    Button {
                        Task {
                            if !(await tool.unlockWithBiometrics()) {
                                sheetError = tr("Touch ID 没通过，用主密码解锁")
                            }
                        }
                    } label: {
                        Label(tr("Touch ID"), systemImage: "touchid")
                    }
                }
            }
            if let sheetError {
                Text(sheetError).font(.caption).foregroundStyle(.red)
            }
            Text(String(format: tr("闲置 %@ 分钟后自动锁定"), tool.autoLockMinutes > 0 ? "\(tool.autoLockMinutes)" : tr("不")))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    /// 默认两栏（分组 + 记录）；选中某条记录后才插入第三栏详情。
    /// 最小宽度合计要留在详情区可用宽度之内（主窗口 880 − 侧栏 ≈ 650），
    /// 否则 HSplitView 会反过来要求更宽，把左侧导航挤出窗口。
    private var browser: some View {
        HSplitView {
            groupsColumn
                .frame(minWidth: 96, idealWidth: 128, maxWidth: 180)
            entriesColumn
                // 两栏时记录列吃掉全部剩余宽度；插入详情列后回到有上限的宽度
                .frame(minWidth: 200, idealWidth: 260, maxWidth: selection == nil ? .infinity : 340)
            if selection != nil {
                detailColumn
                    .frame(minWidth: 250, maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    // MARK: - 分组列

    private var groupsColumn: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    groupRow(id: nil, name: tr("全部记录"), icon: "tray.full", depth: 0)
                    // 分组只有一级，直接平铺
                    ForEach(flatGroups) { group in
                        groupRow(id: group.id, name: group.name, icon: group.icon, depth: 0)
                    }
                }
                .padding(6)
            }
            Divider()
            HStack(spacing: 6) {
                Button {
                    newGroupName = ""
                    showNewGroup = true
                } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .buttonStyle(.borderless)
                .help(tr("新建分组"))
                if let selectedGroup, selectedGroup != tool.store.defaultGroupID {
                    Button {
                        renameText = tool.store.groups.first { $0.id == selectedGroup }?.name ?? ""
                        renameTarget = selectedGroup
                    } label: {
                        Image(systemName: "pencil")
                    }
                    .buttonStyle(.borderless)
                    .help(tr("重命名分组"))
                    Button {
                        confirmDeleteGroup = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help(tr("删除分组"))
                }
                Spacer()
            }
            .padding(6)
        }
    }

    private func groupRow(id: UUID?, name: String, icon: String, depth: Int) -> some View {
        let selected = selectedGroup == id
        let count = tool.store.entries(in: id).count
        let currentSequence = id.flatMap { tool.store.group($0) }?.sequenceID
        let hasSequence = currentSequence != nil
        return HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 11))
                .foregroundStyle(selected ? .white : .secondary)
            Text(name)
                .font(.system(size: 12))
                .lineLimit(1)
            // 这个分组自带输入序列时给个小标记，鼠标停上去能看到是哪条
            if hasSequence {
                Image(systemName: "text.badge.checkmark")
                    .font(.system(size: 9))
                    .foregroundStyle(selected ? Color.white.opacity(0.85) : Color.accentColor)
                    .help(tool.store.sequence(currentSequence)?.name ?? "")
            }
            Spacer(minLength: 2)
            Text("\(count)")
                .font(.system(size: 10))
                .foregroundStyle(selected ? Color.white.opacity(0.8) : Color.secondary.opacity(0.55))
        }
        .padding(.leading, CGFloat(depth) * 12 + 6)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 5).fill(selected ? Color.accentColor : Color.clear))
        .foregroundStyle(selected ? Color.white : Color.primary)
        .contentShape(Rectangle())
        .onTapGesture {
            confirmDiscard {
                selectedGroup = id
                clearSelection()
            }
        }
        .contextMenu {
            if let id {
                Menu(tr("输入序列")) {
                    // 用 Toggle 而不是 Button+Label：macOS 的系统菜单只承认 Toggle 的勾选状态，
                    // Button 的图标会被丢掉，看起来就像"没有选中项"。
                    Toggle(isOn: Binding(
                        get: { currentSequence == nil },
                        set: { on in if on { tool.store.setGroupSequence(id, sequenceID: nil) } }
                    )) {
                        Text(tr("继承（默认序列）"))
                    }
                    Divider()
                    ForEach(tool.store.sequences) { profile in
                        Toggle(isOn: Binding(
                            get: { currentSequence == profile.id },
                            set: { on in if on { tool.store.setGroupSequence(id, sequenceID: profile.id) } }
                        )) {
                            Text(profile.name)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 记录列

    private var entriesColumn: some View {
        let list = tool.store.query(search, groupID: selectedGroup)
        return VStack(spacing: 0) {
            // 顶部常驻一行：当前分组用的是哪条序列，不用去右键菜单里猜
            if let group = selectedGroup.flatMap({ tool.store.group($0) }) {
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                    Text(group.name)
                        .font(.system(size: 10, weight: .medium))
                        .lineLimit(1)
                    Text("·").font(.system(size: 10)).foregroundStyle(.tertiary)
                    Image(systemName: "text.badge.checkmark")
                        .font(.system(size: 9))
                        .foregroundStyle(tool.store.sequence(group.sequenceID) == nil ? Color.secondary : Color.accentColor)
                    Text(tool.store.sequence(group.sequenceID)?.name ?? tr("继承默认序列"))
                        .font(.system(size: 10))
                        .foregroundStyle(tool.store.sequence(group.sequenceID) == nil ? Color.secondary : Color.accentColor)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.06))
                Divider()
            }
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).font(.system(size: 11))
                TextField(tr("搜索"), text: $search)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            Divider()
            ZStack(alignment: .top) {
                // 点列表空白处取消选中，详情栏随之收回
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { confirmDiscard { clearSelection() } }
                ScrollView {
                    LazyVStack(spacing: 2) {
                        if list.isEmpty {
                            Text(tr("还没有记录"))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 24)
                        }
                        ForEach(list) { entry in
                            entryRow(entry, selected: entry.id == selection)
                        }
                    }
                    .padding(6)
                }
            }
            Divider()
            HStack(spacing: 6) {
                Button {
                    confirmDiscard {
                        let group = selectedGroup ?? tool.store.defaultGroupID
                        let entry = tool.store.addEntry(in: group)
                        page = .vault
                        search = ""
                        selection = entry.id
                        loadDraft()
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .help(tr("新建记录"))
                if selection != nil {
                    Button { confirmDeleteEntry = true } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help(tr("删除记录"))
                }
                Spacer()
                Text("\(list.count)")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            .padding(6)
        }
    }

    private func entryRow(_ entry: PasswordEntry, selected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(entry.title)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
            Text(entry.username.isEmpty ? tr("（无用户名）") : entry.username)
                .font(.system(size: 10))
                .foregroundStyle(selected ? .white.opacity(0.85) : .secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 5).fill(selected ? Color.accentColor : Color.clear))
        .foregroundStyle(selected ? Color.white : Color.primary)
        .contentShape(Rectangle())
        .onTapGesture {
            confirmDiscard {
                selection = entry.id
                loadDraft()
            }
        }
        .contextMenu {
            Button(tr("输入到前台 app")) {
                if !tool.choose(entry) {
                    showNotice(tr("当前无目标窗口，已复制密码"))
                }
            }
            Button(tr("复制密码")) { copySecret(entry.secret) }
            Button(tr("复制用户名")) { copyPlain(entry.username) }
            Divider()
            Button(tr("克隆这条记录")) {
                confirmDiscard {
                    guard let newID = tool.store.cloneEntry(entry.id) else { return }
                    selection = newID
                    loadDraft()
                }
            }
        }
    }

    /// 「3 分钟前」这种相对时间；没用过就显示「还没用过」
    private func relativeUsed(_ date: Date?) -> String {
        guard let date else { return tr("还没自动输入过") }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = .current
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    private func copyPlain(_ text: String) {
        guard !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        tool.noteActivity()
        showNotice(tr("已复制 ✓"))
    }

    private func copySecret(_ text: String) {
        guard !text.isEmpty else { return }
        tool.copySecret(text)
        showNotice(tr("已复制密码 ✓"))
    }

    private func showNotice(_ text: String) {
        actionNotice = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if actionNotice == text { actionNotice = nil }
        }
    }

    // MARK: - 详情列

    @ViewBuilder
    private var detailColumn: some View {
        if let entry = draft {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(entry.title.isEmpty ? tr("未命名") : entry.title)
                            .font(.system(size: 14, weight: .semibold))
                        Spacer()
                    }
                    HStack(spacing: 4) {
                        Image(systemName: "clock")
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                        Text(relativeUsed(tool.store.entry(entry.id)?.lastUsedAt ?? entry.lastUsedAt))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    HStack {
                        Button {
                            if !tool.choose(entry) {
                                showNotice(tr("当前无目标窗口，已复制密码"))
                            }
                        } label: {
                            Label(tr("输入"), systemImage: "keyboard")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }

                    if hasUnsavedChanges {
                        HStack(spacing: 8) {
                            Image(systemName: "circle.fill")
                                .font(.system(size: 6))
                                .foregroundStyle(.orange)
                            Text(tr("有未保存的修改"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            Button(tr("还原")) { loadDraft() }
                                .controlSize(.small)
                            Button(tr("保存")) { saveDraft() }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .keyboardShortcut("s", modifiers: .command)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.12)))
                    }

                    field(tr("标题")) {
                        TextField(tr("标题"), text: binding(\.title, or: ""))
                    }
                    field(tr("用户名")) {
                        HStack(spacing: 6) {
                            TextField(tr("用户名"), text: binding(\.username, or: ""))
                            Button { copyPlain(entry.username) } label: { Image(systemName: "doc.on.doc") }
                                .buttonStyle(.borderless)
                        }
                    }
                    field(tr("密码")) {
                        HStack(spacing: 6) {
                            Group {
                                if reveal {
                                    TextField(tr("密码"), text: binding(\.secret, or: ""))
                                } else {
                                    SecureField(tr("密码"), text: binding(\.secret, or: ""))
                                }
                            }
                            .font(.system(size: 12, design: .monospaced))
                            Button { reveal.toggle() } label: {
                                Image(systemName: reveal ? "eye.slash" : "eye")
                            }
                            .buttonStyle(.borderless)
                            Button {
                                // 生成会直接覆盖现有密码，先让用户看一眼
                                pendingSecret = PasswordGenerator.make()
                            } label: {
                                Image(systemName: "dice")
                            }
                            .buttonStyle(.borderless)
                            .help(tr("生成随机密码"))
                            Button { copySecret(entry.secret) } label: { Image(systemName: "doc.on.doc") }
                                .buttonStyle(.borderless)
                        }
                    }
                    strengthBar(entry.secret)
                    field(tr("网址")) {
                        TextField("https://", text: binding(\.url, or: ""))
                    }
                    field(tr("标签")) {
                        TextField(tr("用逗号分隔"), text: $tagsText)
                    }
                    field(tr("分组")) {
                        Picker("", selection: binding(\.groupID, or: tool.store.defaultGroupID)) {
                            ForEach(flatGroups, id: \.id) { group in
                                Text(tool.store.path(of: group.id)).tag(group.id)
                            }
                        }
                        .labelsHidden()
                    }
                    field(tr("备注")) {
                        TextEditor(text: binding(\.notes, or: ""))
                            .font(.system(size: 12))
                            // 必须限高：TextEditor 的理想尺寸很大，会反过来把主窗口撑到整屏
                            .frame(minHeight: 64, maxHeight: 110)
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.secondary.opacity(0.25)))
                    }

                    // 不折叠：选序列和预览直接铺开，少一次点击
                    VStack(alignment: .leading, spacing: 6) {
                        Text(tr("自动输入序列"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Picker("", selection: binding(\.sequenceID, or: nil)) {
                            Text(tr("继承（分组序列 → 默认序列）")).tag(UUID?.none)
                            ForEach(tool.store.sequences) { profile in
                                Text(profile.name).tag(UUID?.some(profile.id))
                            }
                        }
                        .labelsHidden()
                        sequencePreview(entry)
                    }
                    .font(.system(size: 12))
                }
                .padding(14)
            }
        } else {
            // 这一栏只在有选中时才会被插入，这里基本走不到
            EmptyView()
        }
    }

    private var flatGroups: [PasswordGroup] {
        tool.store.groups.sorted { tool.store.path(of: $0.id).localizedStandardCompare(tool.store.path(of: $1.id)) == .orderedAscending }
    }

    /// 把这条记录最终会执行的序列翻译成步骤列表。
    /// 排查「输入不对」时看这里：值是不是空的、TAB 有几个、顺序对不对，一眼可见。
    @ViewBuilder
    private func sequencePreview(_ entry: PasswordEntry) -> some View {
        let resolved = AutoTypeSequence.resolve(
            entry: entry,
            group: tool.store.group(entry.groupID),
            sequences: tool.store.sequences,
            fallback: tool.defaultSequence
        )
        let steps = AutoTypeSequence.describe(
            AutoTypeSequence.events(resolved.sequence, entry: entry, groupName: tool.store.path(of: entry.groupID))
        )
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Text(tr("执行预览"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(resolved.profileName.map { "\(tr("来源"))：\(tr(resolved.source.label)) · \($0)" }
                     ?? "\(tr("来源"))：\(tr(resolved.source.label))")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(resolved.source == .entry ? Color.accentColor : Color.secondary)
            }
            if steps.isEmpty {
                Text(tr("（序列为空）"))
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
            }
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                HStack(spacing: 5) {
                    Text("\(index + 1).")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                    Text(step)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(step == tr("（空值）") ? .orange : .secondary)
                        .textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.secondary.opacity(0.08)))
    }

    /// 详情表单的绑定。
    ///
    /// 必须带兜底值：macOS 的输入框在结束编辑时（controlTextDidEndEditing）会再读一次 get，
    /// 而那一刻用户可能已经点了别处、draft 被置回 nil。之前这里是强制解包，直接 SIGTRAP 崩溃。
    private func binding<T>(_ keyPath: WritableKeyPath<PasswordEntry, T>, or fallback: T) -> Binding<T> {
        Binding(
            get: { draft?[keyPath: keyPath] ?? fallback },
            set: { draft?[keyPath: keyPath] = $0 }
        )
    }

    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
            content()
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
        }
    }

    private func strengthBar(_ text: String) -> some View {
        let (label, value, color) = strength(text)
        return VStack(alignment: .leading, spacing: 3) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.15))
                    Capsule().fill(color).frame(width: max(0, geo.size.width * value))
                }
            }
            .frame(height: 4)
            .frame(maxWidth: 260)
            if !text.isEmpty {
                Text(label).font(.caption2).foregroundStyle(color)
            }
        }
    }

    private func strength(_ text: String) -> (String, Double, Color) {
        guard !text.isEmpty else { return ("", 0, .secondary) }
        var score = 0.0
        if text.count >= 8 { score += 0.2 }
        if text.count >= 12 { score += 0.2 }
        if text.count >= 18 { score += 0.15 }
        if text.rangeOfCharacter(from: .lowercaseLetters) != nil { score += 0.1 }
        if text.rangeOfCharacter(from: .uppercaseLetters) != nil { score += 0.1 }
        if text.rangeOfCharacter(from: .decimalDigits) != nil { score += 0.1 }
        if text.rangeOfCharacter(from: CharacterSet.alphanumerics.inverted) != nil { score += 0.15 }
        let value = min(1, score)
        let label = value < 0.4 ? tr("弱") : (value < 0.75 ? tr("中") : tr("强"))
        let color: Color = value < 0.4 ? .red : (value < 0.75 ? .orange : .green)
        return (label, value, color)
    }

    // MARK: - 设置页面

    // MARK: - 自动序列页

    private var sequencesPage: some View {
        VStack(spacing: 0) {
            if !tool.store.isUnlocked {
                VStack(spacing: 10) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.secondary)
                    Text(tr("先解锁密码库才能管理自动序列"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Button(tr("回到密码库解锁")) { page = .vault }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        Text(tr("记录或分组选用这里的序列。优先级：记录选的 > 分组选的 > 默认序列。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        ForEach(tool.store.sequences) { profile in
                            sequenceCard(profile)
                        }
                    }
                    .padding(14)
                }
                Divider()
                HStack(spacing: 8) {
                    Button {
                        _ = tool.store.addSequence(name: "", sequence: "")
                    } label: {
                        Label(tr("新建序列"), systemImage: "plus")
                    }
                    .controlSize(.small)
                    Spacer()
                    Text("\(tool.store.sequences.count)")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                .padding(8)
            }
        }
    }

    @ViewBuilder
    private func sequenceCard(_ profile: AutoTypeProfile) -> some View {
        let used = tool.store.usageCount(of: profile.id)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField(tr("序列名称"), text: sequenceNameBinding(profile.id))
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                if profile.isBuiltin {
                    Text(tr("默认"))
                        .font(.system(size: 9))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                }
                Spacer()
                if used > 0 {
                    Text(String(format: tr("%@ 处引用"), "\(used)"))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                Button {
                    tool.store.deleteSequence(profile.id)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .disabled(profile.isBuiltin)
                .help(profile.isBuiltin ? tr("默认序列不能删除") : tr("删除这条序列"))
            }
            TextField(AutoTypeSequence.standard, text: sequenceTextBinding(profile.id))
                .font(.system(size: 11, design: .monospaced))
                .textFieldStyle(.roundedBorder)
            // 解析预览：确认这条序列会做什么
            let steps = AutoTypeSequence.describe(
                AutoTypeSequence.events(profile.sequence, entry: previewEntry, groupName: "")
            )
            Text(steps.joined(separator: " → "))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .textSelection(.enabled)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
    }

    /// 预览用一条临时记录，只为了把占位符展开成看得懂的文字
    private var previewEntry: PasswordEntry {
        var entry = PasswordEntry(groupID: tool.store.defaultGroupID)
        entry.username = tr("用户名")
        entry.secret = tr("密码")
        return entry
    }

    private func sequenceNameBinding(_ id: UUID) -> Binding<String> {
        Binding(
            get: { tool.store.sequence(id)?.name ?? "" },
            set: { name in
                guard var profile = tool.store.sequence(id) else { return }
                profile.name = name
                tool.store.updateSequence(profile)
            }
        )
    }

    private func sequenceTextBinding(_ id: UUID) -> Binding<String> {
        Binding(
            get: { tool.store.sequence(id)?.sequence ?? "" },
            set: { text in
                guard var profile = tool.store.sequence(id) else { return }
                profile.sequence = text
                tool.store.updateSequence(profile)
            }
        )
    }

    private var settingsPage: some View {
        @Bindable var tool = tool
        return Form {
            Section {
                Toggle(tr("启用魔法密码"), isOn: $tool.enabled)
            } footer: {
                Text(String(format: tr("启用后按 %@ 唤起：匹配到唯一记录就直接输入账号密码。"), tool.trigger.display))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(tr("唤起方式")) {
                HStack {
                    Text(tr("快捷键"))
                    Spacer()
                    Text(tool.recorder.isRecording ? tr("按下组合键或双击修饰键…") : tool.trigger.display)
                        .font(.system(.body, design: .rounded).weight(.medium))
                        .foregroundStyle(tool.recorder.isRecording ? .secondary : .primary)
                    Button(tool.recorder.isRecording ? tr("取消") : tr("录制")) {
                        if tool.recorder.isRecording {
                            tool.recorder.stop()
                        } else {
                            tool.recorder.start { trigger in tool.trigger = trigger }
                        }
                    }
                    Button(tr("重置")) { tool.resetTrigger() }
                }
                if let failure = tool.triggerFailure {
                    Text(failure).font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section {
                Text(tool.store.builtinSequence?.sequence ?? tool.defaultSequence)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(tr("在「自动序列」里编辑")) { page = .sequences }
                    .controlSize(.small)
            } header: {
                Text(tr("默认输入序列"))
            } footer: {
                Text(tr("默认序列就是序列库里的那一条。占位符：{USERNAME} {PASSWORD} {TITLE} {URL} {NOTES} {TAGS} {GROUP}；按键：{TAB} {ENTER} {SPACE} {BACKSPACE} {ESC} {CLEAR} {DELAY 200}。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(tr("安全")) {
                Picker(tr("闲置自动锁定"), selection: $tool.autoLockMinutes) {
                    ForEach(MagicPassword.lockPresets, id: \.self) { minutes in
                        Text(minutes == 0 ? tr("不自动锁定") : String(format: tr("%d 分钟"), minutes)).tag(minutes)
                    }
                }
                Toggle(tr("允许 Touch ID 解锁"), isOn: $tool.biometricEnabled)
                Button(tr("修改主密码")) {
                    masterA = ""
                    masterB = ""
                    masterOld = ""
                    sheetError = nil
                    sheet = .change
                }
                .disabled(!tool.store.hasVault)
                HStack {
                    Text(tr("密码库文件"))
                    Spacer()
                    Text(tool.store.vaultURL.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button(tr("打开")) {
                        NSWorkspace.shared.activateFileViewerSelecting([tool.store.vaultURL])
                    }
                    .controlSize(.small)
                    .disabled(!tool.store.hasVault)
                }
                if !tool.biometricAvailable {
                    Text(tr("这台机器没有可用的 Touch ID（外接键盘或无指纹传感器）。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            EmptyView()
                .permissionSection(tool)
        }
        .formStyle(.grouped)
    }

    // MARK: - 主密码弹窗

    private func masterSheet(_ kind: SheetKind) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(kind == .create ? tr("设置主密码") : tr("修改主密码"))
                .font(.system(size: 14, weight: .semibold))
            if kind == .change {
                SecureField(tr("当前主密码"), text: $masterOld)
                    .textFieldStyle(.roundedBorder)
            }
            SecureField(tr("新主密码"), text: $masterA)
                .textFieldStyle(.roundedBorder)
            SecureField(tr("再次输入新主密码"), text: $masterB)
                .textFieldStyle(.roundedBorder)
            strengthBar(masterA)
            if let sheetError {
                Text(sheetError).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(tr("取消")) { sheet = nil }
                Button(kind == .create ? tr("创建") : tr("保存")) { submitMaster(kind) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(masterA.isEmpty || masterA != masterB)
            }
        }
        .padding(20)
        .frame(width: 340)
    }

    private func submitMaster(_ kind: SheetKind) {
        sheetError = nil
        do {
            switch kind {
            case .create:
                try tool.createVault(master: masterA)
            case .change:
                try tool.changeMaster(from: masterOld, to: masterA)
            }
            masterA = ""
            masterB = ""
            masterOld = ""
            sheet = nil
        } catch {
            sheetError = error.localizedDescription
        }
    }

    private func createVault() {
        do {
            try tool.createVault(master: masterA)
            masterA = ""
            masterB = ""
            clearSelection()
        } catch {
            sheetError = error.localizedDescription
        }
    }

    private func unlock() {
        do {
            try tool.unlock(master: masterA)
            masterA = ""
            sheetError = nil
            clearSelection()
        } catch {
            sheetError = error.localizedDescription
        }
    }
}
