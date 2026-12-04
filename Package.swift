// swift-tools-version:6.0
import PackageDescription
import Foundation

/// The fan helper carries its Info.plist and launchd plist inside the binary (SMJobBless reads them there).
let fanHelperPlists = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Resources/FanHelper").path

let package = Package(
    name: "Tuck",
    platforms: [.macOS("15.2")],
    targets: [
        .target(
            name: "FanHelperShared",
            path: "Sources/FanHelperShared",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "TuckFanHelper",
            dependencies: ["FanHelperShared"],
            path: "Sources/TuckFanHelper",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("IOKit"),
                .unsafeFlags([
                    "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", "\(fanHelperPlists)/Info.plist",
                    "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__launchd_plist", "-Xlinker", "\(fanHelperPlists)/Launchd.plist",
                ]),
            ]
        ),
        .executableTarget(
            name: "Tuck",
            dependencies: ["FanHelperShared"],
            path: "Sources/Tuck",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("Security"),
            ]
        ),
        .testTarget(
            name: "TuckTests",
            dependencies: ["Tuck"],
            path: "Tests/TuckTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
