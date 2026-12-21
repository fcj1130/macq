import AppKit
import SwiftUI

// 语音转文字探针：文本整理 + 热键防误触状态机 + 目录边界 + 分片清理 + 删除状态联动 + HUD/设置页渲染
// 跑法：./Scripts/uidbg/probe.sh Scripts/uidbg/probe-speech.swift

MainActor.assumeIsolated {
    // 1) 文本整理（SpeechScript）
    let simplified = SpeechScript.normalize("  臺灣 繁體  測試 ， hello world !  ", toSimplified: true)
    check(simplified == "台湾繁体测试，hello world!",
          "繁转简 + 中文去空格 + 标点空格清理（实际 \(simplified)）")
    check(SpeechScript.normalize("你好 世界 ， 测试 ！", toSimplified: true) == "你好世界，测试！",
          "中文词间与中文标点多余空格全部清理")
    check(SpeechScript.normalize("使用 Swift 開發 Mac 應用 .", toSimplified: true) == "使用 Swift 开发 Mac 应用.",
          "中英之间保留空格、英文句点前去空格")
    check(SpeechScript.normalize("繁體字", toSimplified: false) == "繁體字",
          "关闭繁转简时保留繁体原样")

    // 2) 长按修饰键防误触状态机（200ms 延迟 + keyDown 组合键拦截 + 多修饰键拦截）
    let monitor = SpeechHoldKeyMonitor()
    var presses = 0
    var releases = 0
    monitor.onPress = { presses += 1 }
    monitor.onRelease = { releases += 1 }
    monitor.configureForProbe(.command, holdDelay: 0.08)

    // 2a) 短按单点 ⌘（30ms 松手）→ 静默忽略
    monitor.handle(flags: .maskCommand)
    RunLoop.main.run(until: Date().addingTimeInterval(0.03))
    monitor.handle(flags: [])
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    check(presses == 0 && releases == 0, "短按修饰键不误触（press=\(presses), release=\(releases)）")

    // 2b) 组合键 ⌘C（按 ⌘ → 按普通键 → 等超 80ms → 松手）→ 静默忽略
    monitor.handle(flags: .maskCommand)
    monitor.handleKeyDown()
    RunLoop.main.run(until: Date().addingTimeInterval(0.11))
    monitor.handle(flags: [])
    check(presses == 0 && releases == 0, "组合键 ⌘C 不误触录音（press=\(presses), release=\(releases)）")

    // 2c) 组合修饰键 ⌘⇧ → 静默忽略
    monitor.handle(flags: .maskCommand)
    monitor.handle(flags: [.maskCommand, .maskShift])
    RunLoop.main.run(until: Date().addingTimeInterval(0.11))
    monitor.handle(flags: [])
    check(presses == 0 && releases == 0, "组合修饰键 ⌘⇧ 不误触录音（press=\(presses), release=\(releases)）")

    // 2d) 稳定长按超过延迟 → 触发 press；松开 → 触发 release
    monitor.handle(flags: .maskCommand)
    RunLoop.main.run(until: Date().addingTimeInterval(0.11))
    check(presses == 1 && releases == 0, "按住满延迟正常触发 onPress（press=\(presses)）")
    // 录音中碰其它键不影响正常松手结束
    monitor.handleKeyDown()
    monitor.handle(flags: [])
    check(presses == 1 && releases == 1, "松开正常触发 onRelease（release=\(releases)）")

    // 3) 合成输入防自激标记
    SynthesizedInput.mark(0.08)
    check(SynthesizedInput.isActive, "SynthesizedInput.mark 后窗口生效")
    RunLoop.main.run(until: Date().addingTimeInterval(0.10))
    check(!SynthesizedInput.isActive, "SynthesizedInput 窗口过期后自动复位")

    // 4) 模型目录边界（空 files 不崩溃）
    let emptyFilesModel = SpeechModel(
        id: "test/empty",
        revision: "main",
        slug: "empty-model",
        name: "Empty Model",
        architecture: "whisper",
        family: "whisper",
        parameters: "0M",
        summary: "empty",
        license: "MIT",
        languageCount: 1,
        languages: ["zh"],
        capabilities: .init(streaming: false, translate: false, langDetect: false, timestamps: "none"),
        speedScore: 50,
        accuracyScore: 50,
        files: [],
        defaultQuant: "q5",
        recommended: false,
        recommendedRank: nil
    )
    check(emptyFilesModel.defaultFile == nil, "空 files 模型的 defaultFile 安全返回 nil 不崩溃")
    check(emptyFilesModel.speaksChinese, "中文标签识别正确")

    // 5) 下载分片清理 & 删除模型刷新状态
    let tmpDir = URL(fileURLWithPath: "/tmp/macq-probe-speech-\(UUID().uuidString)", isDirectory: true)
    let manager = FileManager.default
    try? manager.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: tmpDir) }

    let fakeFile = SpeechModel.File(filename: "fake-model.gguf", quant: "q5", sizeBytes: 1024, sha256: "00")
    let dest = tmpDir.appendingPathComponent(fakeFile.filename)
    let part = dest.appendingPathExtension("part")
    let chunk0 = URL(fileURLWithPath: part.path + ".chunk0")
    let chunk1 = URL(fileURLWithPath: part.path + ".chunk1")
    manager.createFile(atPath: dest.path, contents: Data("model".utf8))
    manager.createFile(atPath: part.path, contents: Data("part".utf8))
    manager.createFile(atPath: chunk0.path, contents: Data("c0".utf8))
    manager.createFile(atPath: chunk1.path, contents: Data("c1".utf8))

    let store = SpeechModelStore()
    store.delete(fakeFile, at: dest)
    check(!manager.fileExists(atPath: dest.path)
          && !manager.fileExists(atPath: part.path)
          && !manager.fileExists(atPath: chunk0.path)
          && !manager.fileExists(atPath: chunk1.path),
          "store.delete 彻底清理权重、.part 及全部 .chunkN 临时分片")

    // 6) 删除模型后 SpeechToText 状态联动（localFilesRevision 递增 + selectedSlug 清理）
    let sampleModel = SpeechModel(
        id: "test/demo",
        revision: "main",
        slug: "demo-whisper",
        name: "Demo Whisper",
        architecture: "whisper",
        family: "whisper",
        parameters: "74M",
        summary: "测试用模型",
        license: "MIT",
        languageCount: 99,
        languages: ["zh", "en"],
        capabilities: .init(streaming: true, translate: false, langDetect: true, timestamps: "word"),
        speedScore: 85,
        accuracyScore: 78,
        files: [SpeechModel.File(filename: "probe-temp-delete-test.gguf", quant: "q5", sizeBytes: 1024, sha256: "00")],
        defaultQuant: "q5",
        recommended: true,
        recommendedRank: 1
    )
    let suite = UserDefaults(suiteName: "com.mymy.macq.probe.speech")!
    suite.removePersistentDomain(forName: "com.mymy.macq.probe.speech")
    let tool = SpeechToText(
        settings: ToolSettings(tool: "speechProbe", schema: 1, defaults: suite),
        catalog: SpeechCatalog(models: [sampleModel], mirrors: [])
    )
    let modelPath = tool.path(for: sampleModel.files[0])
    try? manager.createDirectory(at: modelPath.deletingLastPathComponent(), withIntermediateDirectories: true)
    manager.createFile(atPath: modelPath.path, contents: Data("fake".utf8))
    defer { try? manager.removeItem(at: modelPath) }

    tool.select(sampleModel)
    let revBefore = tool.localFilesRevision
    check(tool.isDownloaded(sampleModel.files[0]), "创建临时模型后识别为已下载")
    tool.delete(sampleModel)
    check(!tool.isDownloaded(sampleModel.files[0]), "tool.delete 后立即变为未下载")
    check(tool.localFilesRevision == revBefore + 1, "tool.delete 递增 localFilesRevision 驱动界面刷新")
    check(tool.selectedSlug == nil, "删除唯一当前模型后清空 selectedSlug")

    // 7) HUD 与设置页离屏渲染
    let hudModel = SpeechHudModel()
    hudModel.mode = .listening
    hudModel.liveText = "测试实时字幕"
    let hudView = host(SpeechHudView(model: hudModel), width: 480, height: 56)
    let hudText = ocr(render(hudView)!, "语音胶囊").joined(separator: " ")
    check(hudText.contains("测试实时字幕"), "HUD 正常渲染流式实时文本")

    let settingsView = host(SpeechToTextView(tool: tool), width: 780, height: 560)
    let settingsText = ocr(render(settingsView)!, "语音设置页").joined(separator: " ")
    check(settingsText.contains("语音转文字") && settingsText.contains("Demo Whisper"),
          "设置页正常渲染标题与模型列表")
    check(!settingsText.contains("麦克风预热"), "已移除无效的「麦克风预热」开关")
}
