# swift-nio-database

[简体中文](README.md) · [English](README.en.md) · [日本語](README.ja.md) · **한국어** · [Русский](README.ru.md) · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

`NIODatabaseAsync`는 [MySQLNIO](https://github.com/vapor/mysql-nio)와 [PostgresNIO](https://github.com/vapor/postgres-nio)를 통해 MySQL, MariaDB, PostgreSQL용 공통 Swift 비동기 API를 제공합니다. 각 `DatabaseClient`는 인증된 세션 하나를 유지하므로 여러 쿼리에서 트랜잭션과 임시 테이블을 사용할 수 있습니다.

## Swift Package Manager로 설치

Swift 6.2 이상이 필요합니다. iOS 16 이상, macOS 13 이상, visionOS 1 이상을 지원합니다.

```swift
// 패키지 의존성
.package(url: "https://github.com/XY2006DATE/swift-nio-database.git", from: "0.1.1")

// 타깃 의존성
.product(name: "NIODatabaseAsync", package: "swift-nio-database")
```

## 서버 버전 조회

MySQL과 MariaDB에는 `.mysql`(기본 포트 3306), PostgreSQL에는 `.postgresql`(기본 포트 5432)을 지정합니다. PostgreSQL에서 데이터베이스 이름을 비워 두면 사용자 이름을 사용합니다. `host`에는 호스트 이름이나 대괄호 없는 IP 주소만 입력하고 포트는 `port`로 따로 지정합니다. 기본적으로 TLS를 사용해 서버 인증서를 검증하며, 검증에 실패하면 연결을 중단합니다.

사설 CA를 사용하려면 DER 형식의 CA 인증서 한 개를 `Data`로 변환해 `DatabaseConfiguration`의 `tlsCACertificateDER`에 전달하세요. 해당 연결은 이 인증서만 신뢰하고 서버 호스트 이름 또는 IP 주소도 검증합니다. 생략하면 시스템의 신뢰 설정을 사용합니다. DER 데이터가 잘못되었거나 TLS가 꺼진 상태에서 인증서를 전달하면 `DatabaseError.invalidConfiguration`이 발생합니다.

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

## 세션과 결과 미리보기

- `query`는 SQL을 직접 실행합니다. 신뢰할 수 있는 환경에서만 사용하고 검증되지 않은 입력을 SQL에 삽입하지 마세요. 계정에는 필요한 최소 권한만 부여하고 비밀번호는 저장소 밖에 보관하세요. 서버 오류에 SQL 일부가 포함될 수 있으므로 그대로 로그에 남기지 마세요.
- 한 번에 최대 4 MiB인 SQL 문 하나를 실행합니다. 같은 세션에서 쿼리를 동시에 실행하면 `DatabaseError.busy`가 발생합니다. 기본 제한 시간은 연결 20초, 쿼리 60초입니다. 실행 중인 쿼리를 취소하거나 쿼리 제한 시간이 지나면 세션이 종료되므로 다시 연결해야 합니다. 클라이언트는 자동으로 재시도하지 않습니다. 쓰기 작업이 이미 반영되었을 수 있습니다.
- `limit`의 기본값은 500행이며 1~10,000행까지 지정할 수 있습니다. 보관하는 행 데이터의 한도는 8 MiB입니다. 두 한도 중 하나를 초과하면 `truncated`가 `true`가 됩니다. 클라이언트는 남은 응답도 끝까지 읽습니다. 서버에서 전송하는 행 수를 줄이려면 SQL의 `LIMIT`를 사용하세요.
- `columns`는 열 순서와 중복된 이름을 유지합니다. `rows`의 `nil`은 SQL `NULL`을 의미하며 빈 문자열과 구분됩니다. 이진 값을 16진수로 미리 볼 때는 최대 8,192바이트를 표시합니다. PostgreSQL의 결과가 0행이면 열 이름을 가져올 수 없습니다. `timestamptz`는 UTC로 표시합니다.

## 테스트

`swift test`로 오프라인 테스트를 실행합니다.

통합 테스트에는 `127.0.0.1`에서 실행되는 일회용 인스턴스를 사용합니다. 테스트할 엔진에 따라 `MYSQL_TEST_PORT`, `MARIADB_TEST_PORT`, `POSTGRES_TEST_PORT`를 선택하고 `DB_TEST_USERNAME`, `DB_TEST_PASSWORD`, `DB_TEST_DATABASE`를 설정한 뒤 `swift test`를 실행합니다. 비밀번호 인증과 임시 테이블 생성 권한이 필요합니다. 일반 테스트는 TLS 없이 실행하며, 별도로 `127.0.0.1`에 유효한 신뢰할 수 있는 인증서가 없을 때 TLS 연결이 실패하는지도 확인합니다.

사설 CA도 테스트하려면 `MYSQL_TEST_CA_DER`, `MARIADB_TEST_CA_DER`, `POSTGRES_TEST_CA_DER` 중 해당 환경 변수에 로컬 DER 파일 경로를 지정하세요. 서버 인증서는 이 CA가 서명하고 SAN에 IP 주소 `127.0.0.1`을 포함해야 합니다.

## 라이선스 및 의존성

[Apache 2.0](LICENSE.txt) · [Package.swift](Package.swift) · [SwiftNIO](https://github.com/apple/swift-nio) · [NIOSSL](https://github.com/apple/swift-nio-ssl) · [Swift Log](https://github.com/apple/swift-log)
