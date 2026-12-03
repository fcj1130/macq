// swift-tools-version: 5.9
import PackageDescription

// transcribe.cpp 官方 Swift 绑定的本地副本（MIT，见 LICENSE）。
//
// 原生推理部分用官方 release 发布的 xcframework：里面是合并好的静态 libtranscribe
// （arm64 切片带内嵌 Metal 着色器）＋ C 头文件与 module map，所以 `import CTranscribe`
// 就能拿到完整 C 接口，上面的 TranscribeCpp target 是官方写好的 Swift 包装。
//
// 二进制不进仓库：SwiftPM 首次解析时按 url + checksum 下载，之后走本地缓存。
// 想升级版本，改 url 里的 tag 与 checksum（release 资产页有 zip 的 sha256）。
let package = Package(
    name: "TranscribeCpp",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "TranscribeCpp", targets: ["TranscribeCpp"]),
    ],
    targets: [
        .binaryTarget(
            name: "CTranscribe",
            url: "https://github.com/handy-computer/transcribe.cpp/releases/download/v0.5.2/TranscribeCpp.xcframework.zip",
            checksum: "7ce0c29c923bcd7e3b081d2f884e425c14aabc222fb27a530dead28e8e675615"
        ),
        .target(
            name: "TranscribeCpp",
            dependencies: ["CTranscribe"],
            linkerSettings: [
                .linkedLibrary("c++"),
                .linkedLibrary("z"),
                .linkedFramework("Accelerate"),
                .linkedFramework("Foundation"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
            ]
        ),
    ]
)
