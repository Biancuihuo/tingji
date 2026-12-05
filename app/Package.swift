// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Tingji",
    platforms: [.macOS(.v15)],
    dependencies: [
        // 录音豆驱动：引用开源项目 OpenBean 的 OpenBeanKit（蓝牙同步、解密、安全删除），不含本地 SenseVoice
        .package(url: "https://github.com/imraywang/openbean.git", revision: "3ea4eef8bd925aba7017f03fb5fd29a460745741"),
    ],
    targets: [
        .executableTarget(
            name: "Tingji",
            dependencies: [.product(name: "OpenBeanKit", package: "openbean")],
            path: "Sources/Tingji",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
