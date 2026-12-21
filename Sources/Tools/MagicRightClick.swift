import AppKit
import Foundation
import Observation
import os

/// 魔法右键：往访达右键菜单里加项（复制路径 / 进入终端）。
///
/// 菜单由 **Finder 扩展**（独立沙箱进程）画。扩展读不到主程序的 UserDefaults，
/// 所以配置由主程序写成 JSON（见 `RightClickSharedConfig`），扩展直接读文件——
/// 好处是 MacQ 退出后最后一次配置照样生效。
@MainActor
@Observable
final class MagicRightClick: ToggleableTool {
    static let shared = MagicRightClick()

    /// Finder 扩展在系统里的注册状态
    enum ExtensionStatus: Equatable {
        case unknown(String)
        case notEmbedded
        case notRegistered
        case disabled
        case enabled

        var title: String {
            switch self {
            case .unknown(let detail): return detail
            case .notEmbedded: return "构建产物里没有扩展"
            case .notRegistered: return "未注册"
            case .disabled: return "已注册，未启用"
            case .enabled: return "已启用"
            }
        }

        var isUsable: Bool { self == .enabled }
    }

    var enabled: Bool {
        didSet {
            persist()
            if enabled, !oldValue {
                registerExtension()
            }
        }
    }
    var copyPath: Bool { didSet { persist() } }
    var openTerminal: Bool { didSet { persist() } }
    var newFile: Bool { didSet { persist() } }
    var terminalBundleID: String { didSet { persist() } }

    /// 本次启动生成的随机 token，写入共享配置供扩展发 `macq://` 请求时附带校验
    let urlToken = UUID().uuidString

    private(set) var installedTerminals: [TerminalApp.Installed] = []
    private(set) var extensionStatus: ExtensionStatus = .unknown("尚未检测")
    private(set) var syncedPaths: [String] = []
    private(set) var isBusy = false

    private let settings: ToolSettings
    private let logger = Logger(subsystem: "com.mymy.macq", category: "rightclick")
    private var refreshTask: Task<Void, Never>?

    init() {
        let settings = ToolSettings(tool: "magicRightClick")
        enabled = settings.bool("enabled", false)
        copyPath = settings.bool("copyPath", true)
        openTerminal = settings.bool("openTerminal", true)
        newFile = settings.bool("newFile", true)
        terminalBundleID = settings.string("terminal", TerminalApp.systemBundleID)
        self.settings = settings
        installedTerminals = TerminalApp.installed()
        sync()
        logger.notice("启动 已启用=\(self.enabled, privacy: .public) 复制路径=\(self.copyPath, privacy: .public) 进入终端=\(self.openTerminal, privacy: .public) 新建文件=\(self.newFile, privacy: .public) 终端=\(self.terminalBundleID, privacy: .public)")

        // 重新编译后系统会丢掉扩展的启用状态：用户实测「重启 MacQ 后右键菜单不出现，进去点一次
        // 『注册并启用』才出现」。实测 `pluginkit -m` 此时仍显示 `+`（已启用），所以这个标志不可信；
        // 实测只跑 `pluginkit -a`（登记）不够，要 `-e use`（启用）才会让系统重新加载扩展。
        // 所以启用状态下每次启动都自动登记启用一次，省得每次都要手点按钮。
        // 注：右键菜单本身只能真机验收——合成鼠标右键不会触发访达的菜单（实测弹不出任何菜单）。
        if enabled {
            logger.notice("启动时自动重新登记扩展")
            registerExtension()
        }
    }

    // MARK: - 设置页数据

    /// 终端下拉项：已安装的 + 当前选中项（可能已卸载，用占位行显示）
    var terminalOptions: [TerminalApp.Installed] {
        var options = installedTerminals
        if !options.contains(where: { $0.id == terminalBundleID }) {
            let label = String(format: AppLanguage.localized("%@（已卸载）"), terminalBundleID)
            options.append(TerminalApp.Installed(id: terminalBundleID, name: label, url: nil))
        }
        return options
    }

    /// 设置页底部那行体检结果
    var diagnostic: String {
        let items = RightClickItem.allCases.filter(isOn).map { AppLanguage.localized($0.title) }
        let itemsText = items.isEmpty ? AppLanguage.localized("无") : items.joined(separator: " / ")
        let terminal = installedTerminals.first { $0.id == terminalBundleID }.map { AppLanguage.localized($0.name) }
            ?? AppLanguage.localized("终端（回退）")
        return String(
            format: AppLanguage.localized("菜单项：%@ · 终端：%@ · 配置已写入 %d 处"),
            itemsText,
            terminal,
            syncedPaths.count
        )
    }

    private func isOn(_ item: RightClickItem) -> Bool {
        switch item {
        case .copyPath: return copyPath
        case .openTerminal: return openTerminal
        case .newFile: return newFile
        }
    }

    // MARK: - 操作

    /// 重新探测终端列表与扩展状态（`pluginkit` 在后台执行，避免阻塞主线程）
    func refresh() {
        installedTerminals = TerminalApp.installed()
        guard let appex = Self.bundledExtension, FileManager.default.fileExists(atPath: appex.path) else {
            extensionStatus = .notEmbedded
            logger.notice("扩展状态=\(self.extensionStatus.title, privacy: .public) 路径=无")
            return
        }
        guard !isBusy else { return }
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            let status = await Task.detached(priority: .userInitiated) {
                Self.queryExtensionStatus(appexPath: appex)
            }.value
            guard let self, !Task.isCancelled, !self.isBusy else { return }
            self.extensionStatus = status
            self.logger.notice("扩展状态=\(status.title, privacy: .public) 路径=\(appex.path, privacy: .public)")
        }
    }

    /// 把扩展注册进系统并启用（等价于 `pluginkit -a` + `pluginkit -e use`，后台执行防卡顿）
    func registerExtension() {
        guard let appex = Self.bundledExtension, FileManager.default.fileExists(atPath: appex.path) else {
            extensionStatus = .notEmbedded
            logger.error("注册失败：构建产物里没有 \(RightClickSharedConfig.extensionName, privacy: .public)")
            return
        }
        guard !isBusy else { return }
        refreshTask?.cancel()
        refreshTask = nil
        isBusy = true
        installedTerminals = TerminalApp.installed()
        Task { [weak self] in
            let (addStatus, useStatus, status) = await Task.detached(priority: .userInitiated) {
                let add = runPluginkit(["-a", appex.path])
                let use = runPluginkit(["-e", "use", "-i", RightClickSharedConfig.extensionBundleID])
                let queried = Self.queryExtensionStatus(appexPath: appex)
                return (add?.status ?? -1, use?.status ?? -1, queried)
            }.value
            guard let self else { return }
            self.isBusy = false
            self.extensionStatus = status
            if addStatus == 0 && useStatus == 0 {
                self.logger.notice("已注册并启用扩展 \(appex.path, privacy: .public) 状态=\(status.title, privacy: .public)")
            } else {
                self.logger.error("注册扩展命令返回异常 add=\(addStatus, privacy: .public) use=\(useStatus, privacy: .public) 状态=\(status.title, privacy: .public)")
            }
        }
    }

    func openExtensionSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    /// 把当前开关、本地化标题与本次启动 token 同步给 Finder 扩展
    func sync(languageRaw: String? = nil) {
        let itemTitles = Dictionary(
            uniqueKeysWithValues: RightClickItem.allCases.map {
                ($0.rawValue, AppLanguage.localized($0.title, languageRaw: languageRaw))
            }
        )
        let config = RightClickSharedConfig(
            enabled: enabled,
            items: [
                RightClickItem.copyPath.rawValue: copyPath,
                RightClickItem.openTerminal.rawValue: openTerminal,
                RightClickItem.newFile.rawValue: newFile,
            ],
            newFileBaseName: AppLanguage.localized("未命名", languageRaw: languageRaw),
            itemTitles: itemTitles,
            urlToken: urlToken
        )
        syncedPaths = config.write().map { [$0.path] } ?? []
        logger.notice("同步配置 已启用=\(config.enabled, privacy: .public) 写到=\(self.syncedPaths.joined(separator: " | "), privacy: .public)")
    }

    private func persist() {
        settings.set(enabled, "enabled")
        settings.set(copyPath, "copyPath")
        settings.set(openTerminal, "openTerminal")
        settings.set(newFile, "newFile")
        settings.set(terminalBundleID, "terminal")
        sync()
    }

    // MARK: - Finder 扩展

    /// 构建产物里的扩展（MacQ.app/Contents/PlugIns/…appex）
    nonisolated static var bundledExtension: URL? {
        Bundle.main.builtInPlugInsURL?.appending(path: RightClickSharedConfig.extensionName)
    }

    /// 按行解析 `pluginkit -m` 输出（多份副本或多行汇总时只要存在已启用的 `+` 行即视为已启用）
    nonisolated static func parsePluginkitStatus(_ output: String) -> ExtensionStatus {
        let lines = output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.contains(RightClickSharedConfig.extensionBundleID) }
        if lines.isEmpty { return .notRegistered }
        return lines.contains(where: { $0.hasPrefix("+") }) ? .enabled : .disabled
    }

    /// 查 `pluginkit`：输出行首 `+` 表示已启用，`-` 或空格表示已注册但关闭。
    /// `appexPath` 仅用于探针（`Bundle.main` 在探针进程里不是 app 包）。
    nonisolated static func queryExtensionStatus(appexPath: URL? = nil) -> ExtensionStatus {
        guard let appex = appexPath ?? bundledExtension,
              FileManager.default.fileExists(atPath: appex.path)
        else { return .notEmbedded }
        guard let result = runPluginkit(["-m", "-p", "com.apple.FinderSync", "-i", RightClickSharedConfig.extensionBundleID]),
              result.status == 0
        else { return .unknown("无法查询扩展状态") }
        return parsePluginkitStatus(result.output)
    }
}

/// 跑 `pluginkit`（短命令）：只在后台或探针中同步调用，失败返回 nil
@discardableResult
private func runPluginkit(_ arguments: [String]) -> (status: Int32, output: String)? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
    process.arguments = arguments
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
    } catch {
        return nil
    }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}
