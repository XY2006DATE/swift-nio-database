# swift-nio-database

[简体中文](README.md) · [English](README.en.md) · **日本語** · [한국어](README.ko.md) · [Русский](README.ru.md) · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

`NIODatabaseAsync` は [MySQLNIO](https://github.com/vapor/mysql-nio) と [PostgresNIO](https://github.com/vapor/postgres-nio) を使い、MySQL、MariaDB、PostgreSQL に共通の Swift 非同期 API を提供します。`DatabaseClient` は認証済みのセッションを 1 つ維持するため、複数のクエリにまたがってトランザクションや一時テーブルを利用できます。

## Swift Package Manager での導入

Swift 6.2 以降が必要です。iOS 16 以降、macOS 13 以降、visionOS 1 以降に対応しています。

```swift
// パッケージの依存関係
.package(url: "https://github.com/XY2006DATE/swift-nio-database.git", from: "0.1.1")

// ターゲットの依存関係
.product(name: "NIODatabaseAsync", package: "swift-nio-database")
```

## サーバーのバージョンを取得する

MySQL と MariaDB には `.mysql`（既定のポートは 3306）、PostgreSQL には `.postgresql`（5432）を指定します。PostgreSQL でデータベース名を空にすると、ユーザー名が使われます。`host` にはホスト名または角括弧なしの IP アドレスを指定します。ポートを変更する場合は `port` を指定してください。既定で TLS を使ってサーバー証明書を検証し、検証に失敗すると接続を中止します。

プライベート CA を使う場合は、DER 形式の CA 証明書 1 枚を `Data` として `DatabaseConfiguration` の `tlsCACertificateDER` に指定します。この接続ではその証明書だけを信頼し、サーバーのホスト名または IP アドレスも検証します。省略時はシステムの信頼設定を使用します。DER データが無効な場合や TLS を無効にして証明書を渡した場合は `DatabaseError.invalidConfiguration` が発生します。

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

## セッションと結果のプレビュー

- `query` は SQL を直接実行します。信頼できる環境でのみ使用し、信頼できない入力を SQL に埋め込まないでください。アカウントの権限は必要最小限に絞り、パスワードはリポジトリの外で保管してください。サーバーエラーには SQL の一部が含まれることがあるため、そのままログに記録しないでください。
- 一度に実行できるのは 4 MiB 以下の SQL 文 1 つです。同じセッションで別のクエリを同時に実行すると `DatabaseError.busy` が発生します。既定のタイムアウトは接続が 20 秒、クエリが 60 秒です。実行中のクエリをキャンセルした場合やタイムアウトした場合はセッションが閉じるため、再接続してください。自動再試行は行いません。書き込みがすでに反映されている場合があります。
- `limit` の既定値は 500 行で、1〜10,000 行を指定できます。保持する行データの上限は 8 MiB です。どちらかの上限を超えると `truncated` が `true` になります。クライアントは応答の残りも読み取ります。サーバーからの転送行数を減らすには SQL の `LIMIT` を使用してください。
- `columns` は列の順序と重複する列名を保持します。`rows` の `nil` は SQL の `NULL` を表し、空文字列と区別されます。バイナリ値を 16 進数でプレビューする場合の上限は 8,192 バイトです。PostgreSQL では結果が 0 行の場合、列名は取得できません。`timestamptz` は UTC で表示します。

## テスト

`swift test` でオフラインテストを実行できます。

結合テストには `127.0.0.1` 上の使い捨てインスタンスを用意します。対象に合わせて `MYSQL_TEST_PORT`、`MARIADB_TEST_PORT`、`POSTGRES_TEST_PORT` を選び、`DB_TEST_USERNAME`、`DB_TEST_PASSWORD`、`DB_TEST_DATABASE` とともに設定して `swift test` を実行します。パスワード認証と一時テーブルの作成権限が必要です。通常のテストは TLS なしで実行し、別途 `127.0.0.1` 用の信頼できる証明書がない場合に TLS 接続が失敗することも確認します。

プライベート CA もテストするには、`MYSQL_TEST_CA_DER`、`MARIADB_TEST_CA_DER`、`POSTGRES_TEST_CA_DER` のうち対象の変数にローカルの DER ファイルのパスを設定します。サーバー証明書はその CA が署名し、SAN に IP アドレス `127.0.0.1` を含む必要があります。

## ライセンスと依存関係

[Apache 2.0](LICENSE.txt) · [Package.swift](Package.swift) · [SwiftNIO](https://github.com/apple/swift-nio) · [NIOSSL](https://github.com/apple/swift-nio-ssl) · [Swift Log](https://github.com/apple/swift-log)
