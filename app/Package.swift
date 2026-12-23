// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Ayah",
    defaultLocalization: "fr",
    platforms: [.macOS(.v14)],
    dependencies: [
        // Version figée : ce paquet tiers corrige Ghostty et change souvent.
        .package(url: "https://github.com/Lakr233/libghostty-spm.git", exact: "2.2.2026121401"),
    ],
    targets: [
        // En-têtes C du moteur Rust. Le code est dans core/target/release/libayah_core.a.
        .target(
            name: "ayah_coreFFI",
            path: "Sources/CAyah",
            linkerSettings: [
                .unsafeFlags(["-L../core/target/release"]),
                .linkedLibrary("ayah_core"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
            ]
        ),
        .target(
            name: "AyahCore",
            dependencies: ["ayah_coreFFI"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "Ayah",
            dependencies: [
                "AyahCore",
                .product(name: "GhosttyTerminal", package: "libghostty-spm"),
                .product(name: "GhosttyTheme", package: "libghostty-spm"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "AyahTests",
            dependencies: ["Ayah"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
