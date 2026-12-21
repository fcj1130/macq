import AppKit
import SwiftUI

// 魔法搜索探针：只看这个工具。
// 覆盖 1) 扫盘与名字去重 2) 签名预筛不漏 3) 排序 4) 缓存往返 5) 增量刷新 6) 浮窗渲染

MainActor.assumeIsolated {
    let root = URL(fileURLWithPath: "/tmp/macq-probe-search").resolvingSymlinksInPath()
    let manager = FileManager.default
    try? manager.removeItem(at: root)

    let files: [(String, String)] = [
        ("alpha", "report.pdf"),
        ("alpha", "report.txt"),
        ("beta", "alpha-note.md"),
        ("beta", "MyReport.PDF"),
        ("gamma/deep", "alpha_helpers.swift"),
        ("gamma", "empty.txt"),
        ("gamma/deep", "report.pdf"),
    ]
    for (directory, name) in files {
        let dir = root.appendingPathComponent(directory, isDirectory: true)
        try? manager.createDirectory(at: dir, withIntermediateDirectories: true)
        manager.createFile(atPath: dir.appendingPathComponent(name).path, contents: Data("x".utf8))
    }

    // 1) 扫盘
    let index = SearchIndex()
    let options = SearchScanOptions(roots: [root])
    let scanned = SearchScanner.scan(options, into: index)
    check(scanned == 11, "扫到 11 条（7 文件 + 4 目录），实际 \(scanned)")
    check(index.recordCount == 11, "索引记录数 11，实际 \(index.recordCount)")
    check(index.nameCount < index.recordCount, "名字池去重生效：唯一名字 \(index.nameCount) < 记录 \(index.recordCount)")

    // 2) 搜索基本功能
    let hits = index.search("report", limit: 20)
    check(hits.contains { $0.name == "report.pdf" }, "子串搜索命中 report.pdf")
    check(hits.first?.name == "report.pdf", "完全同名排第一，实际 \(hits.first?.name ?? "-")")
    check(index.search("REPORT", limit: 20).count == hits.count, "大小写不敏感")

    let pdf = index.search("ext:pdf", limit: 20)
    check(pdf.count == 3, "ext:pdf 命中 3 个，实际 \(pdf.count)")
    check(index.search("type:code", limit: 20).contains { $0.name == "alpha_helpers.swift" }, "type:code 命中 .swift")
    let directories = index.search("alpha/", limit: 20)
    check(directories.count == 1 && directories[0].isDirectory, "结尾斜杠只出目录，实际 \(directories.map(\.name))")
    let excluded = index.search("!report", limit: 20)
    check(!excluded.contains { $0.name.lowercased().contains("report") }, "排除词 !report 生效")
    let scoped = index.search("in:beta", limit: 20)
    check(!scoped.isEmpty && scoped.allSatisfy { $0.path.lowercased().contains("/beta/") }, "in:beta 限定目录，实际 \(scoped.count) 条")

    // 3) 签名预筛不漏（对每个名字取随机子串，命中就必须通过签名）
    var leaks = 0
    var checked = 0
    for name in index.names.strings {
        let scalars = Array(name)
        guard scalars.count >= 3 else { continue }
        for _ in 0..<6 {
            let start = Int.random(in: 0..<(scalars.count - 1))
            let length = Int.random(in: 1...(scalars.count - start))
            let piece = String(scalars[start..<(start + length)]).lowercased()
            checked += 1
            if name.lowercased().contains(piece) {
                let signature = NameSignature(folded: name.lowercased())
                if !signature.isSuperset(of: NameSignature(folded: piece)) { leaks += 1 }
            }
        }
    }
    check(leaks == 0, "签名预筛无漏判（试了 \(checked) 个子串）")

    // 4) 缓存往返
    let cacheURL = root.appendingPathComponent("index.bin")
    do {
        try SearchIndexCache.save(index, to: cacheURL)
        let loaded = SearchIndexCache.load(from: cacheURL)
        check(loaded != nil, "缓存能读回来")
        check(loaded?.recordCount == index.recordCount, "缓存记录数一致")
        let again = loaded?.search("report", limit: 20) ?? []
        check(again.map(\.path) == hits.map(\.path), "缓存读回后搜索结果一致")
    } catch {
        check(false, "缓存写入失败：\(error)")
    }

    // 5) 增量刷新
    let store = SearchStore()
    store.install(index)
    let added = root.appendingPathComponent("gamma/fresh-find-me.txt")
    manager.createFile(atPath: added.path, contents: Data("y".utf8))
    _ = store.apply([added.path])
    check(store.search("fresh-find-me", limit: 10).count == 1, "新增文件被增量收录")

    try? manager.removeItem(at: added)
    _ = store.apply([added.path])
    check(store.search("fresh-find-me", limit: 10).isEmpty, "删除文件被增量剔除")

    // 5b) 增量必须守全量扫描的排除规则和隐藏文件规则
    let hidden = root.appendingPathComponent("gamma/.hidden-probe.txt")
    manager.createFile(atPath: hidden.path, contents: Data("z".utf8))
    _ = store.apply([hidden.path], skipHidden: true)
    check(store.search("hidden-probe", limit: 10).isEmpty, "隐藏文件被增量跳过")
    try? manager.removeItem(at: hidden)

    let libraryFile = root.appendingPathComponent("Library/should-not-index.txt")
    try? manager.createDirectory(at: libraryFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    manager.createFile(atPath: libraryFile.path, contents: Data("x".utf8))
    _ = store.apply([libraryFile.path], excluded: [root.appendingPathComponent("Library").path])
    check(store.search("should-not-index", limit: 10).isEmpty, "被排除目录的变更不入索引")
    try? manager.removeItem(at: root.appendingPathComponent("Library"))

    // 5c) 删除后统计要跟着掉（否则界面上文件数永远只增不减）
    let before = store.stats.records
    let doomed = root.appendingPathComponent("gamma/doomed-probe.txt")
    manager.createFile(atPath: doomed.path, contents: Data("d".utf8))
    _ = store.apply([doomed.path])
    let afterAdd = store.stats.records
    try? manager.removeItem(at: doomed)
    _ = store.apply([doomed.path])
    check(afterAdd == before + 1 && store.stats.records == before,
          "增量增删后统计一致（\(before) → \(afterAdd) → \(store.stats.records)）")

    // 5d) 重命名目录：目录本身和里面原有的文件都不能丢，且二次变动父目录不能重复灌入子树
    let fromDirectory = root.appendingPathComponent("gamma", isDirectory: true)
    let toDirectory = root.appendingPathComponent("gamma-renamed", isDirectory: true)
    try? manager.moveItem(at: fromDirectory, to: toDirectory)
    _ = store.apply([fromDirectory.path, toDirectory.path], roots: [root.path], skipHidden: true)
    let renamedHits = store.search("alpha_helpers", limit: 10)
    check(renamedHits.contains { $0.path.contains("gamma-renamed") },
          "重命名目录后子树文件仍在索引中（当前 \(renamedHits.count) 条）")
    check(!renamedHits.contains { $0.path.contains("/gamma/") }, "旧路径记录已清理")
    let renamedFolderHits = store.search("gamma-renamed/", limit: 10)
    check(renamedFolderHits.count == 1 && renamedFolderHits[0].isDirectory,
          "重命名后的目录自身也被收录（\(renamedFolderHits.count) 条）")
    let countAfterRename = store.stats.records
    let sibling = root.appendingPathComponent("sibling.txt")
    manager.createFile(atPath: sibling.path, contents: Data("s".utf8))
    _ = store.apply([sibling.path], roots: [root.path], skipHidden: true)
    check(store.stats.records == countAfterRename + 1,
          "父目录再次变动时不会重复扫入已存在子目录（\(countAfterRename) → \(store.stats.records)）")

    // 5e) 增量过滤隐藏祖先目录（.git/...）和 .app 包内部文件
    let gitObj = root.appendingPathComponent("alpha/.git/objects/ab/deadbeef")
    try? manager.createDirectory(at: gitObj.deletingLastPathComponent(), withIntermediateDirectories: true)
    manager.createFile(atPath: gitObj.path, contents: Data("g".utf8))
    _ = store.apply([gitObj.path], roots: [root.path], skipHidden: true)
    check(store.search("deadbeef", limit: 10).isEmpty, "隐藏祖先目录 .git 内的文件不被增量收录")

    let appBundle = root.appendingPathComponent("Sample.app", isDirectory: true)
    let appPlist = appBundle.appendingPathComponent("Contents/Info.plist")
    try? manager.createDirectory(at: appPlist.deletingLastPathComponent(), withIntermediateDirectories: true)
    manager.createFile(atPath: appPlist.path, contents: Data("p".utf8))
    _ = store.apply([appBundle.path, appPlist.path], roots: [root.path], skipHidden: true)
    check(store.search("Sample.app", limit: 10).count == 1, ".app 包自身被收录")
    check(store.search("Info.plist", limit: 10).isEmpty, ".app 包内部文件不被增量收录")

    // 5f) 否定语法（!ext / !in / !type）、type 并集、in 路径边界、非 ASCII 大写字母
    let nonASCII = root.appendingPathComponent("alpha/Café.pdf")
    manager.createFile(atPath: nonASCII.path, contents: Data("c".utf8))
    let backupDir = root.appendingPathComponent("alpha-backup", isDirectory: true)
    try? manager.createDirectory(at: backupDir, withIntermediateDirectories: true)
    let backupFile = backupDir.appendingPathComponent("report.pdf")
    manager.createFile(atPath: backupFile.path, contents: Data("b".utf8))
    _ = store.apply([nonASCII.path, backupDir.path, backupFile.path], roots: [root.path], skipHidden: true)

    check(store.search("café", limit: 10).contains { $0.name == "Café.pdf" },
          "非 ASCII 大写字母（Café.pdf）小写查询可命中")
    let noPDF = store.search("report !ext:pdf", limit: 20)
    check(!noPDF.isEmpty && noPDF.allSatisfy { !$0.name.lowercased().hasSuffix(".pdf") },
          "!ext:pdf 正确排除 PDF（剩余 \(noPDF.map(\.name))）")
    let noAlpha = store.search("report !in:alpha", limit: 20)
    check(noAlpha.allSatisfy { !$0.path.lowercased().contains("/alpha/") },
          "!in:alpha 正确排除 alpha 目录")
    let inAlphaExact = store.search("report in:\(root.appendingPathComponent("alpha").path)", limit: 20)
    check(inAlphaExact.allSatisfy { !$0.path.contains("alpha-backup") } && !inAlphaExact.isEmpty,
          "in: 绝对路径按 / 边界匹配，不误命中 alpha-backup")
    let docOrFolder = store.search("type:doc,folder", limit: 50)
    check(docOrFolder.contains { $0.isDirectory } && docOrFolder.contains { !$0.isDirectory },
          "type:doc,folder 支持并集（同时包含文档与文件夹）")
    let noFolder = store.search("alpha !type:folder", limit: 20)
    check(!noFolder.isEmpty && noFolder.allSatisfy { !$0.isDirectory },
          "!type:folder 正确排除目录")

    // 5g) 缓存 v2：eventId 与 includeLibrary 配置一致性 + 越界槽位防崩溃
    let v2CacheURL = root.appendingPathComponent("index-v2-test.bin")
    do {
        try SearchIndexCache.save(store.snapshot(), to: v2CacheURL, includeLibrary: true, eventId: 987_654)
        let matchedSnap = SearchIndexCache.loadSnapshot(from: v2CacheURL, expectedIncludeLibrary: true)
        let mismatchedSnap = SearchIndexCache.loadSnapshot(from: v2CacheURL, expectedIncludeLibrary: false)
        check(matchedSnap?.eventId == 987_654, "缓存 v2 原子还原 eventId（\(matchedSnap?.eventId ?? 0)）")
        check(mismatchedSnap == nil, "includeLibrary 配置不匹配时拒绝加载旧缓存")

        // 构造含越界 nameIndex 的损坏快照，验证 loadSnapshot 安全拒绝
        let badRecord = SearchRecord(nameIndex: 999_999, parentIndex: 0, extensionIndex: 0,
                                     flags: 0, size: 0, modified: 0, created: 0)
        let corruptSnap = SearchIndexSnapshot(records: [badRecord], names: ["a.txt"], parents: ["/tmp"], extensions: ["txt"])
        let corruptURL = root.appendingPathComponent("index-v2-corrupt.bin")
        try SearchIndexCache.save(corruptSnap, to: corruptURL, includeLibrary: false, eventId: 1)
        check(SearchIndexCache.loadSnapshot(from: corruptURL) == nil, "越界槽位的损坏缓存被安全拒绝")
    } catch {
        check(false, "缓存 v2 写入失败：\(error)")
    }

    // 5g-2) 同批次与跨批次嵌套新建目录不产生重复记录
    let nestedDir = root.appendingPathComponent("nested-same-batch", isDirectory: true)
    let nestedFile = nestedDir.appendingPathComponent("sub/nested-unique.txt")
    try? manager.createDirectory(at: nestedFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    manager.createFile(atPath: nestedFile.path, contents: Data("n".utf8))
    _ = store.apply([nestedDir.path, nestedFile.path], roots: [root.path], skipHidden: true)
    check(store.search("nested-unique.txt", limit: 10).count == 1,
          "同批次同时上报父目录与深层子文件不产生重复记录（实际 \(store.search("nested-unique.txt", limit: 10).count) 条）")

    let crossDir = root.appendingPathComponent("nested-cross-batch", isDirectory: true)
    let crossFile = crossDir.appendingPathComponent("sub/cross-unique.txt")
    try? manager.createDirectory(at: crossFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    manager.createFile(atPath: crossFile.path, contents: Data("x".utf8))
    _ = store.apply([crossFile.path], roots: [root.path], skipHidden: true)
    _ = store.apply([crossDir.path], roots: [root.path], skipHidden: true)
    check(store.search("cross-unique.txt", limit: 10).count == 1,
          "跨批次先子文件后父目录不产生重复记录（实际 \(store.search("cross-unique.txt", limit: 10).count) 条）")

    // 5g-3) FSEvents 上报根目录本身时，绝不越界扫描其父目录（防每 20 秒死循环重建）
    let countBeforeRootEvent = store.stats.records
    let rootEventResult = store.apply([root.path], roots: [root.path], skipHidden: true)
    check(rootEventResult == 0 && store.stats.records == countBeforeRootEvent,
          "上报根目录本身不越界扫描父目录，也不误触发重建（返回 \(rootEventResult)，条数 \(countBeforeRootEvent) → \(store.stats.records)）")

    // 5g-4) 类型筛选芯片：应用(.app/.dmg/.exe) / 文本文档 / Excel / PDF / 文件夹（不含 .app）
    let excelFile = root.appendingPathComponent("alpha/budget-2026.xlsx")
    let pptFile = root.appendingPathComponent("alpha/roadmap.pptx")
    let dmgFile = root.appendingPathComponent("alpha/Installer.dmg")
    let exeFile = root.appendingPathComponent("alpha/ToolSetup.exe")
    manager.createFile(atPath: excelFile.path, contents: Data("x".utf8))
    manager.createFile(atPath: pptFile.path, contents: Data("p".utf8))
    manager.createFile(atPath: dmgFile.path, contents: Data("d".utf8))
    manager.createFile(atPath: exeFile.path, contents: Data("e".utf8))
    _ = store.apply([excelFile.path, pptFile.path, dmgFile.path, exeFile.path], roots: [root.path], skipHidden: true)

    let appFilterHits = store.search("", filter: .app, limit: 20)
    let appNames = Set(appFilterHits.map(\.name))
    check(appNames == ["Sample.app", "Installer.dmg", "ToolSetup.exe"],
          "空关键词 + 应用筛选精准命中 .app/.dmg/.exe（\(appFilterHits.map(\.name))）")
    check(!store.search("", filter: .archive, limit: 20).contains { $0.name == "Installer.dmg" },
          ".dmg 归入应用后不再混入压缩包筛选")
    let folderFilterHits = store.search("", filter: .folder, limit: 50)
    check(!folderFilterHits.isEmpty && folderFilterHits.allSatisfy { !$0.name.hasSuffix(".app") },
          "文件夹筛选排除 .app 应用包（共 \(folderFilterHits.count) 个目录）")
    let excelFilterHits = store.search("", filter: .excel, limit: 20)
    check(excelFilterHits.count == 1 && excelFilterHits[0].name == "budget-2026.xlsx",
          "Excel 筛选精准命中 .xlsx（\(excelFilterHits.map(\.name))）")
    let excelWithKeyword = store.search("2026", filter: .excel, limit: 20)
    check(excelWithKeyword.count == 1 && excelWithKeyword[0].name == "budget-2026.xlsx",
          "关键词 + Excel 筛选组合生效")
    let textFilterHits = store.search("", filter: .text, limit: 50)
    check(textFilterHits.contains { $0.name == "report.txt" } && !textFilterHits.contains { $0.name == "report.pdf" },
          "文本文档筛选命中 txt/md 且不混入 pdf")
    let pdfFilterHits = store.search("", filter: .pdf, limit: 20)
    check(!pdfFilterHits.isEmpty && pdfFilterHits.allSatisfy { $0.name.lowercased().hasSuffix(".pdf") },
          "PDF 筛选只出 .pdf 文件（\(pdfFilterHits.count) 条）")
    let pptFilterHits = store.search("", filter: .ppt, limit: 20)
    check(pptFilterHits.count == 1 && pptFilterHits[0].name == "roadmap.pptx",
          "PPT 筛选精准命中 .pptx")
    check(store.search("type:excel", limit: 20).contains { $0.name == "budget-2026.xlsx" },
          "type:excel 文本语法同步可用")
    check(store.search("type:app", limit: 20).contains { $0.name == "Sample.app" },
          "type:app 文本语法同步可用")

    // 5h) in: 过滤在大库中不被范围外名字桶截断漏结果
    let bigIndex = SearchIndex()
    for i in 0..<2500 {
        bigIndex.add(name: "noise-item-\(i).pdf", parent: "/tmp/noise", isDirectory: false, size: 1, modified: 0, created: 0)
    }
    bigIndex.add(name: "noise-item-target.pdf", parent: "/tmp/wanted-dir", isDirectory: false, size: 1, modified: 0, created: 0)
    bigIndex.prepareForSearch()
    let scopedBig = bigIndex.search("noise-item in:wanted-dir", limit: 10)
    check(scopedBig.count == 1 && scopedBig[0].name == "noise-item-target.pdf",
          "范围外 2500 条同名模式不截断 in:wanted-dir 目标结果（实际 \(scopedBig.count) 条）")

    // 5i) 分批应用：一次几百个目录不该退化成整体重建
    let manyPaths = (0..<120).map { root.appendingPathComponent("bulk/file-\($0).txt").path }
    let bulkResult = store.applyBatched(manyPaths, roots: [root.path], excluded: [], skipHidden: true)
    check(bulkResult >= 0, "大批量变更走增量而非重建（返回 \(bulkResult)）")

    // 6) 浮窗渲染
    let suite = UserDefaults(suiteName: "com.mymy.macq.probe")!
    let tool = MagicSearch(settings: ToolSettings(tool: "magicSearchProbe", schema: 1, defaults: suite))
    let state = SearchPaletteState()
    state.query = "report"
    state.results = index.search("report", limit: 20)
    state.elapsed = 0.4

    let palette = host(SearchPaletteView(state: state, search: tool,
                                         onQueryChange: { _ in }, onActivate: { _ in },
                                         onReveal: { _ in }, onCopyPath: { _ in }),
                       width: 760, height: 520)
    let texts = ocr(render(palette)!, "搜索浮窗").joined(separator: " ")
    check(texts.contains("report"), "结果列表渲染出文件名")
    check(texts.contains("结果"), "底栏显示结果数量")
    check(texts.contains("重建索引"), "弹框渲染出手动「重建索引」按钮")
    check(texts.contains("全部") && texts.contains("应用") && texts.contains("Excel"),
          "弹框渲染出类型筛选条（全部 / 应用 / Excel）")

    // 6b) 切换搜索结果后（如改词或切类型芯片），列表必须刷新为新结果而不是复用旧行
    state.query = "Installer"
    state.filter = .app
    state.results = store.search("Installer", filter: .app, limit: 20)
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    let updatedTexts = ocr(render(palette)!, "搜索浮窗切换结果").joined(separator: " ")
    check(updatedTexts.contains("Installer.dmg") && !updatedTexts.contains("MyReport"),
          "切换查询与类型后列表立即刷新为新结果（不残留旧行）")

    // 7) 保留的旧结果里，文件可能已经被删掉
    let window = SearchPaletteWindow(search: tool)
    window.activate(SearchHit(path: root.appendingPathComponent("gone.txt").path,
                              name: "gone.txt", isDirectory: false,
                              size: 0, modified: nil, tier: 0), reveal: false)
    check(window.state.toast != nil, "打开已不存在的文件时给出提示")

    try? manager.removeItem(at: root)
}
