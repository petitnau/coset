// swift-tools-version: 6.1
// Builds the desktop feature library on Linux and Windows. macOS compiles the same Swift files in the app.
import Foundation
import PackageDescription

let shared = [
    "Bridge", "GuideEntry", "ProblemReport", "BuildTiming", "Account", "AccountRecovery", "Devices", "RecoveryFile",
    "RecoveryStatus", "Directory", "PasswordAccount", "PasswordSession", "LocalProjects", "PaperDelivery",
    "Git", "GitRemote", "BranchMerge", "HistoryDiff", "HistoryModels", "ExternalFileChoice", "PrivateCopy",
    "ReviewPoint", "ProjectReplacement", "ScrollMapping", "SourceEdit", "ReviewMentions", "ReviewModels",
    "ReviewOrder", "ReviewText",
    "TeXPairs", "TeXProse", "EnvironmentEdit", "TeXDeclarations", "TeXReferences", "BibTeX", "CitationIndex",
    "ReferenceIndex", "PaperOutline", "TeXPackages", "CommandCatalog", "CommandCompletion",
    "LaTeXList", "ParameterChoice", "ReferenceReport", "VimConfiguration", "VimText", "VimSurround", "VimMarks",
    "VimSession",
]
.map { "mac/Coset/\($0).swift" }

// Native Mac sources and both Qt adapters live in the same source tree.
// Keep unrelated files and build products outside the SwiftPM target.
func children(_ path: String) -> [String] {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    let names = (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(path).path)) ?? []
    return names.filter { !$0.hasPrefix(".") }.map { path.isEmpty ? $0 : path + "/" + $0 }
}
#if os(Windows)
let platformTargets: [Target] = [
    .target(name: "CosetPlatform", path: "windows/native",
            cxxSettings: [.define("_WIN32_WINNT", to: "0x0A00"), .define("UNICODE"), .define("_UNICODE")],
            linkerSettings: [.linkedLibrary("advapi32"), .linkedLibrary("crypt32"), .linkedLibrary("ole32"),
                             .linkedLibrary("shell32"), .linkedLibrary("uuid")])
]
let platformFeatures: [Target.Dependency] = ["CosetPlatform"]
let windowsSources = ["windows/swift"]
let windowsExcluded = children("windows").filter { $0 != "windows/swift" }
#else
let platformTargets: [Target] = [
    .systemLibrary(name: "CEnchant", path: "linux/enchant", pkgConfig: "enchant-2"),
    .systemLibrary(name: "CSecret", path: "linux/secret", pkgConfig: "libsecret-1"),
    .target(name: "CosetPlatform", dependencies: ["CSecret"], path: "linux/native")
]
let platformFeatures: [Target.Dependency] = ["CosetPlatform", "CEnchant"]
let windowsSources: [String] = []
let windowsExcluded = ["windows"]
#endif

let excluded =
    children("").filter { !["mac", "linux", "windows", "desktop", "Package.swift", "Package.resolved"].contains($0) }
    + children("desktop").filter { $0 != "desktop/ui" }
    + children("mac").filter { $0 != "mac/Coset" }
    + children("mac/Coset").filter { !shared.contains($0) }
    + children("linux").filter { $0 != "linux/swift" }
    + windowsExcluded

let package = Package(
    name: "CosetDesktop",
    products: [.library(name: "CosetFeatures", type: .dynamic, targets: ["CosetFeatures"])],
    dependencies: [
        .package(path: "typeset"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "4.5.2"),
    ],
    targets: platformTargets + [
        .target(
            name: "CosetFeatures",
            dependencies: platformFeatures + [
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "CosetTypeset", package: "typeset"),
            ],
            path: ".", exclude: excluded, sources: shared + ["desktop/ui", "linux/swift"] + windowsSources,
            linkerSettings: [.linkedLibrary("coset_desktop")]),
    ],
    swiftLanguageModes: [.v5],
    cxxLanguageStandard: .cxx20
)
