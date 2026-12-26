# swift-nio-database

**简体中文** · [English](README.en.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Русский](README.ru.md) · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

`NIODatabaseAsync` 通过 [MySQLNIO](https://github.com/vapor/mysql-nio) 和 [PostgresNIO](https://github.com/vapor/postgres-nio) 为 MySQL、MariaDB 和 PostgreSQL 提供统一的 Swift 异步接口。每个 `DatabaseClient` 保持一个已登录的会话，可以在多次查询之间保留事务和临时表。

## 通过 Swift Package Manager 安装

需要 Swift 6.2 或更高版本，支持 iOS 16+、macOS 13+ 和 visionOS 1+。

```swift
// 包依赖
.package(url: "https://github.com/XY2006DATE/swift-nio-database.git", from: "0.1.1")

// 目标依赖
.product(name: "NIODatabaseAsync", package: "swift-nio-database")
```

## 查询服务器版本

MySQL 和 MariaDB 使用 `.mysql`，默认端口为 3306。PostgreSQL 使用 `.postgresql`，默认端口为 5432，数据库名留空时使用用户名。`host` 只填主机名或不带方括号的 IP 地址，自定义端口通过 `port` 指定。默认启用 TLS 并验证服务器证书，验证失败时不会降级为明文连接。

若服务器使用私有 CA，请将单张 DER 编码的 CA 证书作为 `Data` 传入 `DatabaseConfiguration` 的 `tlsCACertificateDER` 参数。此连接将仅信任该证书，并继续校验服务器主机名或 IP 地址。省略该参数时使用系统信任设置。关闭 TLS 时传入证书或提供无效的 DER 数据会抛出 `DatabaseError.invalidConfiguration`。

```swift
import NIODatabaseAsync

func serverVersion(engine: DatabaseEngine, host: String, database: String,
                   username: String, password: String) async throws -> String? {
    let config = try DatabaseConfiguration(
        engine: engine, host: host, username: username,
        password: password, database: database
    )
    let client = try await DatabaseClient.connect(config)
    defer { client.close() }

    let result = try await client.query("SELECT version() AS server_version", limit: 1)
    return result.rows.first?.first ?? nil
}
```

## 会话与结果预览

- `query` 直接执行 SQL，适合可信环境。不要拼接不可信输入。使用最小权限账号，将密码保存在仓库之外。服务器错误可能包含 SQL 片段，请勿直接写入日志。
- 每次执行一条语句，最多 4 MiB。同一会话并发查询会抛出 `DatabaseError.busy`。连接和查询默认分别在 20 秒和 60 秒后超时。取消正在执行的查询或查询超时都会关闭会话，需重新连接。客户端不会重试，写操作可能已生效。
- `limit` 默认为 500 行，可设为 1 到 10,000。保留的行数据预算为 8 MiB，超出行数或预算时 `truncated` 为 `true`。客户端仍会读取剩余响应。要减少服务器返回的数据，请在 SQL 中使用 `LIMIT`。
- `columns` 保留列顺序和重名列。`rows` 中的 `nil` 表示 SQL `NULL`，与空字符串有区别。无法解码的二进制值按十六进制预览，最多显示 8,192 字节。PostgreSQL 返回零行时没有列名，`timestamptz` 以 UTC 显示。

## 测试

直接运行 `swift test` 执行离线测试。

要运行集成测试，请在 `127.0.0.1` 准备可丢弃的实例，按需设置 `MYSQL_TEST_PORT`、`MARIADB_TEST_PORT` 或 `POSTGRES_TEST_PORT`，并设置 `DB_TEST_USERNAME`、`DB_TEST_PASSWORD` 和 `DB_TEST_DATABASE`，然后运行 `swift test`。测试实例需启用密码认证并允许创建临时表。常规测试使用本机明文连接，另有一项测试确认缺少适用于 `127.0.0.1` 的受信任证书时 TLS 连接会失败。

要额外测试私有 CA，可将对应的 `MYSQL_TEST_CA_DER`、`MARIADB_TEST_CA_DER` 或 `POSTGRES_TEST_CA_DER` 设为本地 DER 证书的文件路径。服务器证书须由该 CA 签发，并在 SAN 中包含 IP 地址 `127.0.0.1`。

## 许可证与依赖

[Apache 2.0](LICENSE.txt) · [Package.swift](Package.swift) · [SwiftNIO](https://github.com/apple/swift-nio) · [NIOSSL](https://github.com/apple/swift-nio-ssl) · [Swift Log](https://github.com/apple/swift-log)
