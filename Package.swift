// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LidKeep",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "LidKeep", targets: ["LidKeep"]),
        .executable(name: "LidKeepEngine", targets: ["LidKeepEngine"]),
        .executable(name: "LidKeepRecovery", targets: ["LidKeepRecovery"]),
        .executable(name: "LidKeepValidation", targets: ["LidKeepValidation"]),
    ],
    dependencies: [
        .package(url: "https://github.com/sindresorhus/KeyboardShortcuts", exact: "3.1.0")
    ],
    targets: [
        .binaryTarget(
            name: "Sparkle",
            url:
                "https://github.com/sparkle-project/Sparkle/releases/download/2.10.1/Sparkle-for-Swift-Package-Manager.zip",
            checksum: "4c2e48a3e50ebcc2c88a58a4c7264a1a99c3c31857ce754357afb9cdb323022a"),
        .target(name: "LidKeepCore"),
        .target(
            name: "LidKeepSystem", dependencies: ["LidKeepCore"],
            resources: [
                .embedInCode("../../Resources/LaunchDaemons/com.ysun.lidkeep.engine.plist"),
                .embedInCode("../../Resources/LaunchDaemons/com.ysun.lidkeep.recovery.plist"),
            ], linkerSettings: [.linkedLibrary("bsm")]),
        .target(
            name: "LidKeepFeature",
            dependencies: [
                "LidKeepCore", "LidKeepSystem", .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts"),
                "Sparkle",
            ], path: "Sources/LidKeepApp", resources: [.process("Resources")]),
        .executableTarget(
            name: "LidKeep", dependencies: ["LidKeepFeature"], path: "Sources/LidKeepLauncher",
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
        .target(
            name: "LidKeepEngineService", dependencies: ["LidKeepCore", "LidKeepSystem"], path: "Sources/LidKeepEngine"),
        .target(
            name: "LidKeepRecoveryService", dependencies: ["LidKeepCore", "LidKeepSystem"],
            path: "Sources/LidKeepRecovery"),
        .executableTarget(
            name: "LidKeepEngine", dependencies: ["LidKeepEngineService", "LidKeepSystem"],
            path: "Sources/LidKeepEngineLauncher"),
        .executableTarget(
            name: "LidKeepRecovery", dependencies: ["LidKeepRecoveryService", "LidKeepSystem"],
            path: "Sources/LidKeepRecoveryLauncher"),
        .executableTarget(name: "LidKeepValidation", dependencies: ["LidKeepCore", "LidKeepSystem"]),
        .testTarget(
            name: "LidKeepCoreTests",
            dependencies: ["LidKeepCore", "LidKeepSystem", "LidKeepEngineService", "LidKeepRecoveryService"]),
        .testTarget(
            name: "LidKeepAppTests",
            dependencies: [
                "LidKeepFeature", "LidKeepCore", "LidKeepSystem",
                .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts"),
            ]),
    ],
    swiftLanguageModes: [.v6]
)
