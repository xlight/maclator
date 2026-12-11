// swift-tools-version: 5.9
// Maclator 安装器：宿主原生的 AppKit 单窗口应用（design D1）。
//
// 只做界面与编排：真正的搬运、判定、注册逻辑都在 scripts/installer-tool.sh 里，
// Swift 侧只是调它并展示结果（design D7：薄壳 + 可测的 shell 工具）。
import PackageDescription

let package = Package(
    name: "MaclatorInstaller",
    platforms: [.macOS(.v12)],
    products: [
        .executable(name: "MaclatorInstaller", targets: ["MaclatorInstaller"]),
    ],
    targets: [
        .executableTarget(
            name: "MaclatorInstaller",
            path: "Sources"
        ),
    ]
)
