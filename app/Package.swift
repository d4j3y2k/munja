// swift-tools-version: 6.0
import PackageDescription

// Munja is the app; `munja-cli` is the `munja` command agents use to save and
// find notes; MunjaCore is what they share (where notes live, naming, tags,
// writing). run.sh builds them in release mode, wraps the app in Munja.app,
// signs it and relaunches it; ../scripts/package.sh builds the release zip.
// Debug control hooks are compiled in only when run.sh --dev passes
// -DMUNJA_CONTROL; a packaged build never has them.
let package = Package(
    name: "Munja",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "MunjaCore", path: "Sources/MunjaCore"),
        .executableTarget(
            name: "munja-cli",
            dependencies: ["MunjaCore"],
            path: "Sources/munja-cli"
        ),
        .executableTarget(
            name: "Munja",
            dependencies: ["MunjaCore"],
            path: "Sources/Munja",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("QuartzCore"),
            ]
        ),
        // `swift test`: the usage readers' parsing and helper processes (ported
        // from Spleen's tests), and ⌘U's offscreen renders (see UsageRenderTests).
        .testTarget(name: "MunjaTests", dependencies: ["Munja"], path: "Tests/MunjaTests"),
    ],
    swiftLanguageModes: [.v5]
)
