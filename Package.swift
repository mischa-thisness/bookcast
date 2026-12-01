// swift-tools-version:5.9
import PackageDescription

// Dependency-free package description for the native macOS server. It exists so that
// `swift build`, `swift test`, SourceKit-LSP and Xcode all understand the project.
//
// All of Sources/ is one executable target. SwiftPM can link an executable target into a
// test bundle (`@testable import BookCast`), so the tests reach internal types without the
// sources having to be split into a library with `public` API. System frameworks are
// linked automatically from each file's `import` statements.
//
// scripts/build.sh compiles the same Sources/*.swift directly with swiftc (and can use this
// package instead with BOOKCAST_USE_SWIFTPM=1). Both pick up new files in Sources/ on their
// own; there is no hand-maintained file list.
let package = Package(
    name: "BookCast",
    platforms: [
        .macOS(.v14)
    ],
    targets: [
        .executableTarget(
            name: "BookCast",
            path: "Sources"
        ),
        .testTarget(
            name: "BookCastTests",
            dependencies: ["BookCast"],
            path: "Tests/BookCastTests"
        ),
    ]
)
