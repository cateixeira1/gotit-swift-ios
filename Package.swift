// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GotIt",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "GotItDomain", targets: ["GotItDomain"]),
        .library(name: "GotItPersistence", targets: ["GotItPersistence"]),
        .library(name: "GotItCanvas", targets: ["GotItCanvas"]),
        .library(name: "GotItCanvasUI", targets: ["GotItCanvasUI"]),
        .library(name: "GotItDocx", targets: ["GotItDocx"])
    ],
    targets: [
        .systemLibrary(name: "CSQLite", pkgConfig: "sqlite3", providers: [.apt(["libsqlite3-dev"])]),
        .target(name: "GotItDomain"),
        .target(name: "GotItCanvas", dependencies: ["GotItDomain"]),
        .target(name: "GotItCanvasUI", dependencies: ["GotItDomain", "GotItCanvas", "GotItDocx"]),
        .target(name: "GotItPersistence", dependencies: ["GotItDomain", "CSQLite"], resources: [.process("Migrations")]),
        // Word documents (.docx): read and written in Swift alone, so it is tested on Linux too.
        .target(name: "GotItDocx", dependencies: ["GotItDomain"]),
        .testTarget(name: "GotItDomainTests", dependencies: ["GotItDomain"]),
        .testTarget(name: "GotItPersistenceTests", dependencies: ["GotItPersistence", "CSQLite"]),
        .testTarget(name: "GotItCanvasTests", dependencies: ["GotItCanvas"]),
        .testTarget(name: "GotItDocxTests", dependencies: ["GotItDocx", "GotItDomain"], resources: [.copy("Fixtures")])
    ]
)
