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
        .library(name: "GotItDocx", targets: ["GotItDocx"]),
        .library(name: "GotItPDF", targets: ["GotItPDF"]),
        .library(name: "GotItVault", targets: ["GotItVault"]),
        .library(name: "GotItCloud", targets: ["GotItCloud"])
    ],
    dependencies: [
        // CryptoKit's API on Linux, where the tests run (on Apple platforms the vault uses CryptoKit itself).
        .package(url: "https://github.com/apple/swift-crypto.git", "3.10.0"..<"4.0.0")
    ],
    targets: [
        .systemLibrary(name: "CSQLite", pkgConfig: "sqlite3", providers: [.apt(["libsqlite3-dev"])]),
        .target(name: "GotItDomain"),
        .target(name: "GotItCanvas", dependencies: ["GotItDomain"]),
        .target(name: "GotItCanvasUI", dependencies: ["GotItDomain", "GotItCanvas", "GotItDocx"]),
        .target(name: "GotItPersistence", dependencies: ["GotItDomain", "CSQLite"], resources: [.process("Migrations")]),
        // Word documents (.docx): read and written in Swift alone, so it is tested on Linux too.
        .target(name: "GotItDocx", dependencies: ["GotItDomain"]),
        // PDF with a password (AES-256, revision 6): Swift alone, so it is tested on Linux too.
        .target(name: "GotItPDF"),
        // Argon2id (reference C code, CC0/Apache 2.0), for the vault's password: the same as Windows and Prumo.
        .target(name: "CArgon2", exclude: ["LICENSE", "README.md"], cSettings: [.define("ARGON2_NO_THREADS")]),
        // The vault ("cofre-gotit" v1): the same files as Got It! for Windows (docs/cofre-gotit-v1.md there).
        .target(name: "GotItVault", dependencies: ["CArgon2", .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))]),
        // The cloud folder shared with Got It! for Windows ("gotit-nuvem" v1) and its note format.
        .target(name: "GotItCloud", dependencies: ["GotItDomain", "GotItVault", .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))]),
        .testTarget(name: "GotItDomainTests", dependencies: ["GotItDomain"]),
        .testTarget(name: "GotItPersistenceTests", dependencies: ["GotItPersistence", "CSQLite"]),
        .testTarget(name: "GotItCanvasTests", dependencies: ["GotItCanvas"]),
        .testTarget(name: "GotItDocxTests", dependencies: ["GotItDocx", "GotItDomain"], resources: [.copy("Fixtures")]),
        .testTarget(name: "GotItPDFTests", dependencies: ["GotItPDF"]),
        .testTarget(name: "GotItVaultTests", dependencies: ["GotItVault"], resources: [.copy("CofreV1"), .copy("EnvelopeV1")]),
        .testTarget(name: "GotItCloudTests", dependencies: ["GotItCloud", "GotItDomain", "GotItVault"], resources: [.copy("Fixtures")])
    ]
)
