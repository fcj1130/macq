import Foundation

/// 识别结果的文字整理：繁体转简体、去掉中文之间多余的空格、标点前后空格。
///
/// Whisper 系模型对中文常输出繁体（训练数据的锅），这里统一转简体，
/// 和 Talvio 的 managers/transcription/chinese_script.rs 对齐。
enum SpeechScript {
    /// 是否需要做繁→简（只看有没有 CJK 字符，纯英文不处理）
    static func normalize(_ text: String, toSimplified: Bool) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { return result }

        if toSimplified, containsCJK(result) {
            result = simplified(result)
        }

        result = collapseSpacesAroundCJK(result)
        result = fixSpacesBeforePunctuation(result)
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 繁体转简体
    static func simplified(_ text: String) -> String {
        let mutable = NSMutableString(string: text) as CFMutableString
        // Hant-Hans：繁体 → 简体（ICU 内置转换表）
        CFStringTransform(mutable, nil, "Hant-Hans" as CFString, false)
        return mutable as String
    }

    static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value)
        }
    }

    private static let cjkSpaceRegex = try? NSRegularExpression(
        pattern: "([\\p{Han}\\p{Hiragana}\\p{Katakana}])\\s+([\\p{Han}\\p{Hiragana}\\p{Katakana}])"
    )

    private static let punctuationRules: [(NSRegularExpression, String)] = {
        let specs: [(String, String)] = [
            ("\\s+([,.!?;:])", "$1"),
            ("\\s+([，。！？；：、）】」』])", "$1"),
            ("([，。！？；：、（【「『])\\s+", "$1"),
        ]
        return specs.compactMap { pattern, template in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, template)
        }
    }()

    /// 中文之间不该有空格（"你好 世界" → "你好世界"），中英之间保留一个
    static func collapseSpacesAroundCJK(_ text: String) -> String {
        guard let regex = cjkSpaceRegex else { return text }
        var result = text
        while regex.firstMatch(in: result, range: NSRange(result.startIndex..., in: result)) != nil {
            result = regex.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: "$1$2"
            )
        }
        return result
    }

    /// 英文句点/逗号前不留空格，中文标点前后的空格去掉
    static func fixSpacesBeforePunctuation(_ text: String) -> String {
        var result = text
        for (regex, template) in punctuationRules {
            result = regex.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: template
            )
        }
        return result
    }
}
