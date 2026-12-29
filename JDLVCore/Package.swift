// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "JDLVCore",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(name: "JDLVCore", targets: ["JDLVCore"]),
    ],
    dependencies: [
        // PostgreSQL 客户端唯一第三方依赖（与现有 swift-nio 2.97.1 兼容）
        .package(url: "https://github.com/vapor/postgres-nio.git", exact: "1.29.0"),
    ],
    targets: [
        .target(
            name: "JDLVCore",
            dependencies: [
                .product(name: "PostgresNIO", package: "postgres-nio"),
            ],
            // P5 本地存储层: sqlite3（Store/SQLite.swift, Apple 走系统模块/Linux 走 @_silgen_name 绑定）
            // T07 移除 PageCache gzip 后不再需要 z linker；仅保留 sqlite3.
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]),
        .testTarget(
            name: "JDLVCoreTests",
            dependencies: ["JDLVCore"]),
        .testTarget(
            name: "JDLVCoreIntegrationTests",
            dependencies: ["JDLVCore"]),
    ]
)
