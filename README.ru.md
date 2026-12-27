# swift-nio-database

[简体中文](README.md) · [English](README.en.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · **Русский** · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

`NIODatabaseAsync` предоставляет единый асинхронный API на Swift для подключения, выполнения запросов и просмотра данных в MySQL, MariaDB, PostgreSQL, Redis, ClickHouse, TiDB и CockroachDB.

## Установка через Swift Package Manager

Требуется Swift 6.2 или новее. Поддерживаются iOS 16+, macOS 13+ и visionOS 1+.

```swift
// Зависимости пакета
.package(url: "https://github.com/XY2006DATE/swift-nio-database.git", from: "0.2.0")

// Зависимости цели
.product(name: "NIODatabaseAsync", package: "swift-nio-database")
```

## Как узнать версию сервера

Для MySQL и MariaDB выберите `.mysql` (порт 3306), для PostgreSQL — `.postgresql` (порт 5432). Если оставить имя базы данных пустым, PostgreSQL использует имя пользователя. В `host` передайте имя хоста или IP-адрес без квадратных скобок. Другой порт можно задать в `port`. По умолчанию клиент использует TLS и проверяет сертификат сервера. При ошибке проверки подключение прерывается.

Для частного центра сертификации передайте один сертификат этого центра в формате DER как `Data` в параметр `tlsCACertificateDER` объекта `DatabaseConfiguration`. В этом соединении клиент доверяет только указанному корневому сертификату и по-прежнему проверяет имя хоста или IP-адрес сервера. Без этого параметра действуют системные настройки доверия. Некорректные данные DER или передача сертификата при отключённом TLS приводят к ошибке `DatabaseError.invalidConfiguration`.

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

    let statement = engine == .redis ? "INFO server" : "SELECT version() AS server_version"
    let result = try await client.query(statement, limit: 1)
    if engine == .redis {
        let info = result.rows.first?.first ?? nil
        return info?.split(whereSeparator: { $0.isNewline })
            .first(where: { $0.hasPrefix("redis_version:") })
            .map { String($0.dropFirst("redis_version:".count)) }
    }
    return result.rows.first?.first ?? nil
}
```

## Выбор СУБД и просмотр данных

- `.tidb` использует протокол MySQL и порт 4000. `.cockroachdb` использует протокол PostgreSQL, порт 26257 и базу `defaultdb` по умолчанию. В PostgreSQL и CockroachDB сначала подключитесь к нужной базе.
- `.clickhouse` на платформах Apple использует HTTPS 8443 или HTTP 8123. Опустите `FORMAT`. После 600 секунд простоя подключитесь заново. Чтение прекращается при достижении лимита строк или 8 МиБ.
- `.redis` использует RESP2 и порт 6379. Оставьте поле базы пустым или задайте номер, например `"2"`. Передавайте по одной команде, например `query("PING")`. Подписки не поддерживаются. При ответе свыше 8 МиБ соединение закрывается.
- `DatabaseBrowseQuery` формирует SQL для просмотра каталога и страниц. В Redis повторяйте `SCAN`, пока курсор не станет равен `"0"`.

```swift
func listTables(_ client: DatabaseClient, engine: DatabaseEngine, database: String) async throws -> DatabaseResult {
    let request = DatabaseBrowseQuery.tables(database: database)
    return try await client.query(request.sql(for: engine))
}

func previewFirstKey(_ redis: DatabaseClient) async throws -> DatabaseResult? {
    var cursor = "0"
    repeat {
        let page = try await redis.scanRedisKeys(cursor: cursor, pattern: "user:*")
        if let key = page.keys.first { return try await redis.previewRedisKey(key) }
        cursor = page.cursor
    } while cursor != "0"
    return nil
}
```

## Сеансы и предварительный просмотр результатов

- `query` выполняет SQL напрямую. Используйте этот метод только в доверенной среде. Не вставляйте в SQL данные из недоверенных источников. Ограничьте права учётной записи необходимым минимумом и храните пароли вне репозитория. Ошибки сервера могут содержать фрагменты SQL, поэтому не записывайте их в журнал без обработки.
- Выполняйте по одной команде объёмом до 4 МиБ. При одновременных запросах в одном сеансе возникает ошибка `DatabaseError.busy`. По умолчанию на подключение отводится 20 секунд, на запрос — 60 секунд. Отмена выполняемого запроса или истечение времени ожидания закрывает сеанс. Перед следующим запросом подключитесь заново. Клиент не повторяет запросы автоматически. Изменения уже могли вступить в силу.
- `limit` принимает значения от 1 до 10 000 строк, по умолчанию 500. Для хранения данных строк выделяется до 8 МиБ. При превышении любого из этих ограничений `truncated` принимает значение `true`. Чтобы сократить число строк, передаваемых сервером, используйте `LIMIT` в SQL.
- `columns` сохраняет порядок столбцов и повторяющиеся имена. В `rows` значение `nil` соответствует SQL `NULL` и отличается от пустой строки. Для двоичных данных в шестнадцатеричном виде выводится до 8192 байт. Если PostgreSQL вернул ноль строк, имена столбцов недоступны. Значения `timestamptz` отображаются в UTC.

## Тесты

Для автономных тестов выполните `swift test`.

Локальные тесты описаны в `scripts/test-redis-integration.sh`, `scripts/test-clickhouse-integration.sh` и [CompatibleSQLTests.swift](Tests/NIODatabaseAsyncTests/CompatibleSQLTests.swift).

Для интеграционных тестов используйте временные экземпляры на `127.0.0.1`. Задайте `MYSQL_TEST_PORT`, `MARIADB_TEST_PORT` или `POSTGRES_TEST_PORT` для каждой проверяемой СУБД. Укажите `DB_TEST_USERNAME`, `DB_TEST_PASSWORD` и `DB_TEST_DATABASE`, затем выполните `swift test`. Нужна аутентификация по паролю и право создавать временные таблицы. Основные проверки проходят без TLS. Отдельный тест ожидает отказа при подключении по TLS без доверенного сертификата для `127.0.0.1`.

Чтобы дополнительно проверить частный центр сертификации, укажите путь к локальному файлу DER в `MYSQL_TEST_CA_DER`, `MARIADB_TEST_CA_DER` или `POSTGRES_TEST_CA_DER`. Сертификат сервера должен быть подписан этим центром и содержать IP-адрес `127.0.0.1` в поле SAN.

## Лицензия и зависимости

[Apache 2.0](LICENSE.txt) · [Package.swift](Package.swift) · [SwiftNIO](https://github.com/apple/swift-nio) · [NIOSSL](https://github.com/apple/swift-nio-ssl) · [Swift Log](https://github.com/apple/swift-log) · [MySQLNIO](https://github.com/vapor/mysql-nio) · [PostgresNIO](https://github.com/vapor/postgres-nio)
