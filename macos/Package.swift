// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "SteerMacOS",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "SteerApp", targets: ["SteerApp"]),
    ],
    targets: [
        .systemLibrary(
            name: "CSteerNE",
            path: "Build/SteerNECore"
        ),
        .target(
            name: "SteerShared",
            dependencies: ["CSteerNE"],
            path: "SteerShared",
            linkerSettings: [
                .unsafeFlags(["-LBuild/SteerNECore", "-lsteerne"]),
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CFNetwork"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreServices"),
                .linkedFramework("CoreText"),
                .linkedFramework("CryptoTokenKit"),
                .linkedFramework("Foundation"),
                .linkedFramework("IOKit"),
                .linkedFramework("LocalAuthentication"),
                .linkedFramework("Network"),
                .linkedFramework("NetworkExtension"),
                .linkedFramework("OpenDirectory"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedLibrary("c++"),
                .linkedLibrary("bsm"),
                .linkedLibrary("pmenergy"),
                .linkedLibrary("pmsample"),
                .linkedLibrary("resolv"),
            ]
        ),
        .executableTarget(
            name: "SteerApp",
            dependencies: ["SteerShared"],
            path: "SteerApp",
            exclude: ["Info.plist", "SteerApp.entitlements", "Assets.xcassets"]
        ),
        .testTarget(
            name: "SteerAppTests",
            dependencies: ["SteerApp", "SteerShared"],
            path: "SteerAppTests"
        ),
    ]
)
