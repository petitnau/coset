// swift-tools-version: 5.9
import PackageDescription

#if os(Linux) || os(Windows)
let dependencies: [Package.Dependency] = [
    .package(url: "https://github.com/apple/swift-crypto.git", exact: "4.5.2")
]
#if os(Windows)
let tools: [Product] = []
let launcher: [Target] = [
    .target(name: "CWindowsTeX",
            cxxSettings: [.define("_WIN32_WINNT", to: "0x0A00"), .define("UNICODE"), .define("_UNICODE")],
            linkerSettings: [.linkedLibrary("userenv"), .linkedLibrary("advapi32"), .linkedLibrary("ole32"),
                             .linkedLibrary("shell32"), .linkedLibrary("uuid")])
]
let native: Target.Dependency = "CWindowsTeX"
#else
let tools: [Product] = [.executable(name: "coset-tex-run", targets: ["TeXRunner"])]
let launcher: [Target] = [
    .target(name: "CTeXProcess"),
    .executableTarget(name: "TeXRunner", linkerSettings: [.linkedLibrary("seccomp")])
]
let native: Target.Dependency = "CTeXProcess"
#endif
let targets: [Target] = launcher + [
    .systemLibrary(name: "zlib", pkgConfig: "zlib"),
    .target(name: "CosetTypeset", dependencies: [
        native, "zlib", .product(name: "Crypto", package: "swift-crypto")
    ], exclude: ["Typeset.sb", "Pages.sb"]),
    // Render comparisons use Core Graphics on macOS and the host's PDF callbacks on the Qt desktops.
    .testTarget(name: "CosetTypesetTests", dependencies: ["CosetTypeset"],
                exclude: ["CompilerTests.swift", "InvalidationTests.swift", "PageTests.swift"]),
]
#else
let dependencies: [Package.Dependency] = []
let tools: [Product] = [.executable(name: "coset-bench", targets: ["TypesetBench"])]
let targets: [Target] = [
    .target(name: "CosetTypeset", resources: [.copy("Typeset.sb"), .copy("Pages.sb")]),
    .executableTarget(name: "TypesetBench", dependencies: ["CosetTypeset"]),
    .testTarget(name: "CosetTypesetTests", dependencies: ["CosetTypeset"]),
]
#endif

let package = Package(
    name: "CosetTypeset",
    platforms: [.macOS(.v14)],
    products: [.library(name: "CosetTypeset", targets: ["CosetTypeset"])] + tools,
    dependencies: dependencies,
    targets: targets,
    cxxLanguageStandard: .cxx20
)
