# swift-nio-database

[简体中文](README.md) · [English](README.en.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Русский](README.ru.md) · **हिन्दी**

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

`NIODatabaseAsync` से MySQL, MariaDB, PostgreSQL, Redis, ClickHouse, TiDB और CockroachDB में कनेक्शन, क्वेरी और डेटा प्रीव्यू के लिए एक ही एसिंक्रोनस Swift API मिलता है।

## Swift Package Manager से इंस्टॉल करें

Swift 6.2 या इससे नया संस्करण चाहिए। यह पैकेज iOS 16+, macOS 13+ और visionOS 1+ पर काम करता है।

```swift
// पैकेज की निर्भरताएँ
.package(url: "https://github.com/XY2006DATE/swift-nio-database.git", from: "0.2.1")

// टारगेट की निर्भरताएँ
.product(name: "NIODatabaseAsync", package: "swift-nio-database")
```

## सर्वर का संस्करण पता करें

MySQL और MariaDB के लिए `.mysql` (डिफ़ॉल्ट पोर्ट 3306) और PostgreSQL के लिए `.postgresql` (डिफ़ॉल्ट पोर्ट 5432) चुनें। PostgreSQL में डेटाबेस का नाम खाली छोड़ने पर उपयोगकर्ता का नाम लिया जाता है। `host` में सिर्फ़ होस्ट का नाम या बिना वर्ग कोष्ठक वाला IP पता दें। अलग पोर्ट के लिए `port` सेट करें। डिफ़ॉल्ट रूप से TLS के ज़रिए सर्वर के प्रमाणपत्र की जाँच होती है। जाँच विफल होने पर कनेक्शन का प्रयास रुक जाता है।

निजी CA के लिए DER फ़ॉर्मैट में एक CA प्रमाणपत्र `Data` के रूप में `DatabaseConfiguration` के `tlsCACertificateDER` पैरामीटर में दें। यह कनेक्शन सिर्फ़ उसी प्रमाणपत्र पर भरोसा करता है और सर्वर के होस्ट नाम या IP पते की जाँच भी करता है। पैरामीटर छोड़ देने पर सिस्टम की ट्रस्ट सेटिंग लागू होती हैं। अमान्य DER डेटा देने या TLS बंद होने पर प्रमाणपत्र देने से `DatabaseError.invalidConfiguration` मिलता है।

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

## इंजन और डेटा ब्राउज़िंग

- `.tidb` में MySQL प्रोटोकॉल और पोर्ट 4000 का उपयोग होता है। `.cockroachdb` में PostgreSQL प्रोटोकॉल और पोर्ट 26257 का उपयोग होता है। इसका डिफ़ॉल्ट डेटाबेस `defaultdb` है। PostgreSQL और CockroachDB में पहले चुने गए डेटाबेस से जुड़ें।
- `.clickhouse` Apple प्लेटफ़ॉर्म पर HTTPS 8443 या HTTP 8123 का उपयोग करता है। `FORMAT` छोड़ दें। 600 सेकंड की निष्क्रियता के बाद फिर से जुड़ें। पंक्तियों की सीमा या 8 MiB पर पढ़ना बंद हो जाता है।
- `.redis` में RESP2 और पोर्ट 6379 का उपयोग होता है। डेटाबेस खाली छोड़ें या `"2"` जैसी संख्या दें। एक बार में एक कमांड चलाएँ, जैसे `query("PING")`। सदस्यता उपलब्ध नहीं है। 8 MiB से बड़े जवाब पर कनेक्शन बंद होता है।
- `DatabaseBrowseQuery` कैटलॉग और पेज के लिए SQL बनाता है। Redis में कर्सर `"0"` आने तक `SCAN` जारी रखें।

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

## सत्र और नतीजों का प्रीव्यू

- `query` सीधे SQL चलाता है। इसका इस्तेमाल सिर्फ़ भरोसेमंद परिवेश में करें। अविश्वसनीय स्रोतों से मिले इनपुट को SQL में कभी न जोड़ें। खाते को सिर्फ़ ज़रूरी अनुमतियाँ दें और पासवर्ड रिपॉज़िटरी से बाहर रखें। सर्वर के गड़बड़ी संदेशों में SQL के अंश हो सकते हैं, इसलिए उन्हें सीधे लॉग में न लिखें।
- एक बार में अधिकतम 4 MiB का एक SQL स्टेटमेंट चलाएँ। एक ही सत्र में एक साथ कई क्वेरी चलाने पर `DatabaseError.busy` मिलता है। डिफ़ॉल्ट समय सीमा कनेक्शन के लिए 20 सेकंड और क्वेरी के लिए 60 सेकंड है। चल रही क्वेरी रद्द होने या उसकी समय सीमा बीतने पर सत्र बंद हो जाता है। अगली क्वेरी से पहले फिर से कनेक्ट करें। क्लाइंट अपने आप दोबारा कोशिश नहीं करता। डेटा में बदलाव पहले ही लागू हो चुके हो सकते हैं।
- `limit` का डिफ़ॉल्ट मान 500 पंक्तियाँ है। इसे 1 से 10,000 तक सेट कर सकते हैं। पंक्तियों का डेटा रखने के लिए 8 MiB की सीमा है। इनमें से कोई भी सीमा पार होने पर `truncated` का मान `true` हो जाता है। सर्वर से भेजी जाने वाली पंक्तियों की संख्या घटाने के लिए SQL में `LIMIT` लगाएँ।
- `columns` में कॉलम का क्रम और दोहराए गए नाम बने रहते हैं। `rows` में `nil` का मतलब SQL `NULL` है, जो खाली स्ट्रिंग से अलग है। बाइनरी मानों के हेक्साडेसिमल प्रीव्यू में अधिकतम 8,192 बाइट दिखते हैं। PostgreSQL में कोई पंक्ति न मिलने पर कॉलम के नाम उपलब्ध नहीं होते। `timestamptz` के मान UTC में दिखते हैं।

## टेस्ट

ऑफ़लाइन टेस्ट के लिए `swift test` चलाएँ।

स्थानीय टेस्ट के लिए `scripts/test-redis-integration.sh`, `scripts/test-clickhouse-integration.sh` और [CompatibleSQLTests.swift](Tests/NIODatabaseAsyncTests/CompatibleSQLTests.swift) देखें।

इंटीग्रेशन टेस्ट के लिए `127.0.0.1` पर अस्थायी इंस्टेंस तैयार करें। हर चुने गए इंजन के लिए `MYSQL_TEST_PORT`, `MARIADB_TEST_PORT` या `POSTGRES_TEST_PORT` सेट करें। फिर `DB_TEST_USERNAME`, `DB_TEST_PASSWORD` और `DB_TEST_DATABASE` सेट करके `swift test` चलाएँ। पासवर्ड से प्रमाणीकरण और अस्थायी टेबल बनाने की अनुमति ज़रूरी है। सामान्य जाँच TLS बंद रखकर होती है। एक अलग टेस्ट में यह जाँचा जाता है कि `127.0.0.1` के लिए भरोसेमंद प्रमाणपत्र न होने पर TLS कनेक्शन विफल हो।

निजी CA की जाँच के लिए `MYSQL_TEST_CA_DER`, `MARIADB_TEST_CA_DER` या `POSTGRES_TEST_CA_DER` में स्थानीय DER फ़ाइल का पथ दें। सर्वर के प्रमाणपत्र पर उसी CA के हस्ताक्षर होने चाहिए और उसके SAN में IP पता `127.0.0.1` शामिल होना चाहिए।

## लाइसेंस और निर्भरताएँ

[Apache 2.0](LICENSE.txt) · [Package.swift](Package.swift) · [SwiftNIO](https://github.com/apple/swift-nio) · [NIOSSL](https://github.com/apple/swift-nio-ssl) · [Swift Log](https://github.com/apple/swift-log) · [MySQLNIO](https://github.com/vapor/mysql-nio) · [PostgresNIO](https://github.com/vapor/postgres-nio)
