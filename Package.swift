// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MiaiCoreML",
    defaultLocalization: "en",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "MiaiCoreML", targets: ["MiaiCoreML"]),
        .library(name: "MiaiDownloads", targets: ["MiaiDownloads"]),
        .library(name: "MiaiReplay", targets: ["MiaiReplay"]),
        .executable(name: "miai", targets: ["MiaiTool"])
    ],
    targets: [
        .target(name: "MiaiCoreML"),
        .target(name: "MiaiDownloads", dependencies: ["MiaiCoreML"], resources: [.process("Resources")]),
        .target(name: "CMiaiProjection", cxxSettings: [.headerSearchPath("vendor")]),
        .target(name: "MiaiReplay", dependencies: ["MiaiCoreML", "CMiaiProjection"]),
        .executableTarget(name: "MiaiTool", dependencies: ["MiaiReplay", "MiaiCoreML"]),
        .testTarget(name: "MiaiCoreMLTests", dependencies: ["MiaiCoreML"]),
        .testTarget(name: "MiaiDownloadsTests", dependencies: ["MiaiDownloads", "MiaiCoreML"]),
        .testTarget(name: "MiaiReplayTests", dependencies: ["MiaiReplay", "MiaiCoreML"])
    ],
    cxxLanguageStandard: .cxx17
)
