import Foundation

/// 权重下载源。sha256 兜底校验，所以换镜像不会拿到错文件。
enum SpeechDownloadSource: String, CaseIterable, Identifiable {
    /// hf-mirror.com：国内直连快，路径规则与官方一致
    case china
    /// 官方 huggingface.co，失败再退 blob.handy.computer
    case official

    var id: String { rawValue }

    var title: String {
        switch self {
        case .china: AppLanguage.localized("国内镜像（hf-mirror）")
        case .official: AppLanguage.localized("官方（huggingface.co）")
        }
    }

    static let chinaBase = "https://hf-mirror.com"
}
