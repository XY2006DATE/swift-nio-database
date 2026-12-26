# swift-nio-database

[简体中文](README.md) · [English](README.en.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · **Русский** · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

`NIODatabaseAsync` предоставляет единый асинхронный API на Swift для MySQL, MariaDB и PostgreSQL на основе [MySQLNIO](https://github.com/vapor/mysql-nio) и [PostgresNIO](https://github.com/vapor/postgres-nio). Каждый `DatabaseClient` поддерживает один сеанс после аутентификации, поэтому транзакции и временные таблицы сохраняются между запросами.

## Установка через Swift Package Manager

Требуется Swift 6.2 или новее. Поддерживаются iOS 16+, macOS 13+ и visionOS 1+.

```swift
// Зависимости пакета
.package(url: "https://github.com/XY2006DATE/swift-nio-database.git", from: "0.1.1")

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

    let result = try await client.query("SELECT version() AS server_version", limit: 1)
    return result.rows.first?.first ?? nil
}
```

## Сеансы и предварительный просмотр результатов

- `query` выполняет SQL напрямую. Используйте этот метод только в доверенной среде. Не вставляйте в SQL данные из недоверенных источников. Ограничьте права учётной записи необходимым минимумом и храните пароли вне репозитория. Ошибки сервера могут содержать фрагменты SQL, поэтому не записывайте их в журнал без обработки.
- Выполняйте по одной команде объёмом до 4 МиБ. При одновременных запросах в одном сеансе возникает ошибка `DatabaseError.busy`. По умолчанию на подключение отводится 20 секунд, на запрос — 60 секунд. Отмена выполняемого запроса или истечение времени ожидания закрывает сеанс. Перед следующим запросом подключитесь заново. Клиент не повторяет запросы автоматически. Изменения уже могли вступить в силу.
- `limit` принимает значения от 1 до 10 000 строк, по умолчанию 500. Для хранения данных строк выделяется до 8 МиБ. При превышении любого из этих ограничений `truncated` принимает значение `true`. Клиент всё равно дочитывает ответ. Чтобы сократить число строк, передаваемых сервером, используйте `LIMIT` в SQL.
- `columns` сохраняет порядок столбцов и повторяющиеся имена. В `rows` значение `nil` соответствует SQL `NULL` и отличается от пустой строки. Для двоичных данных в шестнадцатеричном виде выводится до 8192 байт. Если PostgreSQL вернул ноль строк, имена столбцов недоступны. Значения `timestamptz` отображаются в UTC.

## Тесты

Для автономных тестов выполните `swift test`.

Для интеграционных тестов используйте временные экземпляры на `127.0.0.1`. Задайте `MYSQL_TEST_PORT`, `MARIADB_TEST_PORT` или `POSTGRES_TEST_PORT` для каждой проверяемой СУБД. Укажите `DB_TEST_USERNAME`, `DB_TEST_PASSWORD` и `DB_TEST_DATABASE`, затем выполните `swift test`. Нужна аутентификация по паролю и право создавать временные таблицы. Основные проверки проходят без TLS. Отдельный тест ожидает отказа при подключении по TLS без доверенного сертификата для `127.0.0.1`.

Чтобы дополнительно проверить частный центр сертификации, укажите путь к локальному файлу DER в `MYSQL_TEST_CA_DER`, `MARIADB_TEST_CA_DER` или `POSTGRES_TEST_CA_DER`. Сертификат сервера должен быть подписан этим центром и содержать IP-адрес `127.0.0.1` в поле SAN.

## Лицензия и зависимости

[Apache 2.0](LICENSE.txt) · [Package.swift](Package.swift) · [SwiftNIO](https://github.com/apple/swift-nio) · [NIOSSL](https://github.com/apple/swift-nio-ssl) · [Swift Log](https://github.com/apple/swift-log)
