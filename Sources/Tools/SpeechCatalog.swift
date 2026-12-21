import Foundation

/// 语音转文字的内置模型清单。
///
/// 数据来自 Resources/model-catalog.json（结构同 Talvio 的 catalog.json，
/// 由 handy-computer 在 Hugging Face 上发布的 transcribe.cpp 模型整理而成）。
/// 清单只描述「有什么可选」，**不预置任何模型文件**：用户自己挑、自己下。
struct SpeechCatalog: Codable, Sendable {
    var models: [SpeechModel]
    /// 官方镜像，Hugging Face 拉不动时兜底
    var mirrors: [String]

    /// 从 app 包内读取；解析失败就返回空清单，界面显示「清单缺失」，不崩。
    static func loadFromBundle() -> SpeechCatalog {
        guard let url = Bundle.main.url(forResource: "model-catalog", withExtension: "json"),
              let data = try? Data(contentsOf: url) else {
            return SpeechCatalog(models: [], mirrors: [])
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard var catalog = try? decoder.decode(SpeechCatalog.self, from: data) else {
            return SpeechCatalog(models: [], mirrors: [])
        }
        // 过滤掉异常空文件列表的条目，防止界面和下载器越界
        catalog.models.removeAll { $0.files.isEmpty }
        return catalog
    }
}

/// 清单里的一个模型（同一模型的多个量化版本共用一条记录）
struct SpeechModel: Identifiable, Hashable, Codable, Sendable {
    /// Hugging Face 仓库，如 handy-computer/whisper-base-gguf
    let id: String
    /// 固定的提交号：下载地址按它拼，保证拿到的是校验过的那一版
    let revision: String
    let slug: String
    let name: String
    let architecture: String
    let family: String
    let parameters: String
    /// 一句话说明（JSON 里字段名是 description）
    let summary: String
    let license: String
    let languageCount: Int
    let languages: [String]
    let capabilities: Capabilities
    let speedScore: Int
    let accuracyScore: Int
    let files: [File]
    let defaultQuant: String
    let recommended: Bool
    let recommendedRank: Int?

    struct Capabilities: Hashable, Codable, Sendable {
        let streaming: Bool
        let translate: Bool
        let langDetect: Bool
        let timestamps: String
    }

    struct File: Hashable, Codable, Sendable {
        let filename: String
        let quant: String
        let sizeBytes: Int
        let sha256: String

        var sizeText: String {
            ByteCountFormatter.string(fromByteCount: Int64(sizeBytes), countStyle: .file)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, revision, slug, name, architecture, family, parameters
        case summary = "description"
        case license, languageCount, languages, capabilities
        case speedScore, accuracyScore, files, defaultQuant, recommended, recommendedRank
    }

    /// 默认量化版本；清单里没有对应文件时退回第一个（空列表安全返回 nil）
    var defaultFile: File? {
        files.first { $0.quant == defaultQuant } ?? files.first
    }

    /// 主下载地址：Hugging Face 固定版本直链
    /// 换成指定镜像站（hf-mirror.com 沿用官方路径规则），用来自选下载源
    func mirroredURL(for file: File, base: String) -> URL? {
        URL(string: base + "/" + id + "/resolve/" + revision + "/" + file.filename)
    }

    func downloadURL(for file: File) -> URL? {
        URL(string: "https://huggingface.co/" + id + "/resolve/" + revision + "/" + file.filename)
    }

    /// 是否支持中文（界面用来打「中文可用」标签、排序）
    var speaksChinese: Bool {
        languages.contains { $0.hasPrefix("zh") || $0 == "yue" }
    }

    var languageText: String {
        if languageCount >= 50 {
            return String(format: AppLanguage.localized("多语言（%d）"), languageCount)
        }
        return languages.prefix(3).joined(separator: " / ")
    }
}
