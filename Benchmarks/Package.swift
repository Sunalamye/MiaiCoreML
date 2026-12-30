// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Benchmarks",
    platforms: [.macOS("14.4")],
    dependencies: [.package(name: "MiaiCoreML", path: "..")],
    targets: [
        .target(name: "Footprint"),
        .executableTarget(name: "MiaiBench", dependencies: [
            "Footprint",
            .product(name: "MiaiCoreML", package: "MiaiCoreML"),
            .product(name: "MiaiReplay", package: "MiaiCoreML")
        ])
    ]
)
