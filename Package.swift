// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "pdf-seal",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "SealCore", path: "Sources/SealCore"),
        .executableTarget(
            name: "PDFSeal",
            dependencies: ["SealCore"],
            path: "Sources/PDFSeal",
            // 转黑白用的 Quartz 滤镜。声明后 SwiftPM 不再报「unhandled files」，
            // `swift run` 也能拿到；打包时 make_app.sh 仍会把它拷进 App 的 Contents/Resources，
            // 供 Bundle.main.url(forResource:) 命中。
            resources: [.copy("Resources/Gray Tone.qfilter")]
        ),
        .executableTarget(
            name: "SealTool",
            dependencies: ["SealCore"],
            path: "Sources/SealTool"
        ),
        // 核心算法回归测试（分组页序 / 旋转页尺寸 / 骑缝切分 / 导出页数守恒）
        .testTarget(
            name: "SealCoreTests",
            dependencies: ["SealCore"],
            path: "Tests/SealCoreTests"
        )
    ]
)
