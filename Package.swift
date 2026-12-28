// swift-tools-version: 6.0
import PackageDescription
import Foundation

// Only Node.swift is shared with the Mac app. The Xcode project and build.sh
// continue to compile exactly the same sources as before.
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
func excludingOthers(in directory: String, keeping names: Set<String>) throws -> [String] {
    let path = root.appendingPathComponent(directory).path
    return try FileManager.default.contentsOfDirectory(atPath: path)
        .filter { !$0.hasPrefix(".") && !names.contains($0) }
        .map { directory.isEmpty ? $0 : directory + "/" + $0 }
}
let excluded = try excludingOthers(in: "", keeping: ["Package.swift", "DiskLens", "Portable"])
    + excludingOthers(in: "DiskLens", keeping: ["Node.swift"])
    + excludingOthers(in: "Portable", keeping: ["Core"])

let package = Package(
    name: "DiskLensPortable",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DiskLensCore", targets: ["DiskLensCore"]),
        .executable(name: "disklens-scan", targets: ["DiskLensCLI"])
    ],
    targets: [
        .target(name: "CDiskLens", path: "Portable/Native"),
        .target(name: "DiskLensCore", dependencies: ["CDiskLens"], path: ".",
                exclude: excluded,
                sources: ["DiskLens/Node.swift", "Portable/Core"]),
        .executableTarget(name: "DiskLensCLI", dependencies: ["DiskLensCore"], path: "Portable/CLI"),
        .testTarget(name: "DiskLensCoreTests", dependencies: ["DiskLensCore"], path: "Portable/Tests")
    ]
)
