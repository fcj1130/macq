import AppKit
import SwiftUI

/// 魔法密码的临时浮层界面：锁定时输入主密码，解锁后从候选里挑一条。
struct PasswordPickerView: View {
    let tool: MagicPassword
    @Bindable var state: VaultPickerState

    private enum Field: Hashable { case master, search }
    @FocusState private var focus: Field?

    private func L(_ text: String) -> String { AppLanguage.localized(text) }

    var body: some View {
        VStack(spacing: 0) {
            switch state.phase {
            case .unlock: unlockBody
            case .choose: chooseBody
            }
            Divider()
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { focusCurrentField() }
        .onChange(of: state.presentation) { focusCurrentField() }
        .onChange(of: state.phase) { focusCurrentField() }
    }

    private func focusCurrentField() {
        focus = state.phase == .unlock ? .master : .search
    }

    // MARK: - 锁定态

    private var unlockBody: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.fill")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.secondary)
            Text(tool.store.hasVault ? L("魔法密码已锁定") : L("还没有密码库"))
                .font(.system(size: 14, weight: .semibold))

            if tool.store.hasVault {
                SecureField(L("主密码"), text: $state.master)
                    .textFieldStyle(.roundedBorder)
                    .focused($focus, equals: .master)
                    .frame(width: 240)
                    .onSubmit { tool.pickerSubmit() }

                HStack(spacing: 10) {
                    Button(L("解锁")) { tool.pickerSubmit() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(state.master.isEmpty || state.busy)
                    if tool.biometricEnabled && tool.biometricAvailable && VaultKeychain.hasKey {
                        Button {
                            tool.pickerUnlockWithBiometrics()
                        } label: {
                            Label(L("Touch ID"), systemImage: "touchid")
                        }
                        .disabled(state.busy)
                    }
                }
            } else {
                Text(L("到主窗口的「魔法密码」里设置主密码"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Button(L("打开主窗口")) { AppShell.shared.showMainWindow() }
            }

            if let error = state.error {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
        }
        .padding(.vertical, 26)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 候选列表

    private var chooseBody: some View {
        VStack(spacing: 0) {
            if let target = tool.pendingTarget, !target.windowTitle.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "macwindow")
                    Text(target.windowTitle)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 8)
            }

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField(L("搜索标题 / 用户名 / 网址 / 标签"), text: $state.query)
                    .textFieldStyle(.plain)
                    .focused($focus, equals: .search)
                    .onSubmit { chooseSelected() }
                if !state.query.isEmpty {
                    Button {
                        state.query = ""
                        state.selected = 0
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            Divider()

            entryList
        }
        .onChange(of: state.query) { state.selected = 0 }
    }

    private var entries: [PasswordEntry] { state.visibleEntries(tool) }

    private var entryList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    if entries.isEmpty {
                        Text(L("没有匹配的记录"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 30)
                    }
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        row(entry, index: index)
                            .id(entry.id)
                    }
                }
                .padding(6)
            }
            .onChange(of: state.selected) {
                guard entries.indices.contains(state.selected) else { return }
                withAnimation(.easeOut(duration: 0.12)) {
                    proxy.scrollTo(entries[state.selected].id, anchor: .center)
                }
            }
        }
    }

    private func row(_ entry: PasswordEntry, index: Int) -> some View {
        let selected = state.selected == index
        return HStack(spacing: 8) {
            Image(systemName: "key.fill")
                .font(.system(size: 11))
                .foregroundStyle(selected ? .white : .secondary)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.title)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Text(entry.username.isEmpty ? L("（无用户名）") : entry.username)
                    .font(.system(size: 11))
                    .foregroundStyle(selected ? .white.opacity(0.85) : .secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 1) {
                Text(tool.store.path(of: entry.groupID))
                    .font(.system(size: 10))
                    .foregroundStyle(selected ? Color.white.opacity(0.7) : Color.secondary.opacity(0.55))
                    .lineLimit(1)
                Text(relativeUsed(entry.lastUsedAt))
                    .font(.system(size: 9))
                    .foregroundStyle(selected ? Color.white.opacity(0.6) : Color.secondary.opacity(0.45))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(selected ? Color.accentColor : Color.clear)
        )
        .foregroundStyle(selected ? Color.white : Color.primary)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { tool.choose(entry) }
        .onTapGesture {
            // 用 id 反查下标：列表可能刚被搜索过滤过，闭包里的 index 未必是最新的
            if let position = entries.firstIndex(where: { $0.id == entry.id }) {
                state.selected = position
            }
        }
    }

    private func relativeUsed(_ date: Date?) -> String {
        guard let date else { return L("没用过") }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = .current
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    private func chooseSelected() {
        guard entries.indices.contains(state.selected) else { return }
        tool.choose(entries[state.selected])
    }

    // MARK: - 底栏

    private var footer: some View {
        HStack(spacing: 10) {
            Text(L("↑↓ 选择 · ⏎ 输入 · esc 收起 · 双击直接输入"))
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Spacer()
            Button(L("打开主窗口")) { AppShell.shared.showMainWindow() }
                .buttonStyle(.link)
                .font(.system(size: 10))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }
}
