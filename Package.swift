// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "swift-nio-database",
    platforms: [.macOS(.v13), .iOS(.v16), .visionOS(.v1)],
    products: [.library(name: "NIODatabaseAsync", targets: ["NIODatabaseAsync"])],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.29.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.6.0"),
        .package(url: "https://github.com/vapor/mysql-nio.git", from: "1.10.0"),
        .package(url: "https://github.com/vapor/postgres-nio.git", from: "1.33.3"),
    ],
    targets: [
        .target(name: "NIODatabaseAsync", dependencies: [
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOHTTP1", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOSSL", package: "swift-nio-ssl"),
            .product(name: "Logging", package: "swift-log"),
            .product(name: "MySQLNIO", package: "mysql-nio"),
            .product(name: "PostgresNIO", package: "postgres-nio"),
        ]),
        .testTarget(name: "NIODatabaseAsyncTests", dependencies: ["NIODatabaseAsync"])
    ]
)
