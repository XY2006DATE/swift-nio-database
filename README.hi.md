# swift-nio-database

[简体中文](README.md) · [English](README.en.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Русский](README.ru.md) · **हिन्दी**

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

`NIODatabaseAsync` में [MySQLNIO](https://github.com/vapor/mysql-nio) और [PostgresNIO](https://github.com/vapor/postgres-nio) की मदद से MySQL, MariaDB और PostgreSQL के लिए एक ही एसिंक्रोनस Swift API मिलता है। हर `DatabaseClient` प्रमाणीकरण के बाद एक सत्र चालू रखता है, जिससे अलग-अलग क्वेरी में एक ही ट्रांज़ैक्शन और अस्थायी टेबल का इस्तेमाल किया जा सकता है।

## Swift Package Manager से इंस्टॉल करें

Swift 6.2 या इससे नया संस्करण चाहिए। यह पैकेज iOS 16+, macOS 13+ और visionOS 1+ पर काम करता है।

```swift
// पैकेज की निर्भरताएँ
.package(url: "https://github.com/XY2006DATE/swift-nio-database.git", from: "0.1.1")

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

    let result = try await client.query("SELECT version() AS server_version", limit: 1)
    return result.rows.first?.first ?? nil
}
```

## सत्र और नतीजों का प्रीव्यू

- `query` सीधे SQL चलाता है। इसका इस्तेमाल सिर्फ़ भरोसेमंद परिवेश में करें। अविश्वसनीय स्रोतों से मिले इनपुट को SQL में कभी न जोड़ें। खाते को सिर्फ़ ज़रूरी अनुमतियाँ दें और पासवर्ड रिपॉज़िटरी से बाहर रखें। सर्वर के गड़बड़ी संदेशों में SQL के अंश हो सकते हैं, इसलिए उन्हें सीधे लॉग में न लिखें।
- एक बार में अधिकतम 4 MiB का एक SQL स्टेटमेंट चलाएँ। एक ही सत्र में एक साथ कई क्वेरी चलाने पर `DatabaseError.busy` मिलता है। डिफ़ॉल्ट समय सीमा कनेक्शन के लिए 20 सेकंड और क्वेरी के लिए 60 सेकंड है। चल रही क्वेरी रद्द होने या उसकी समय सीमा बीतने पर सत्र बंद हो जाता है। अगली क्वेरी से पहले फिर से कनेक्ट करें। क्लाइंट अपने आप दोबारा कोशिश नहीं करता। डेटा में बदलाव पहले ही लागू हो चुके हो सकते हैं।
- `limit` का डिफ़ॉल्ट मान 500 पंक्तियाँ है। इसे 1 से 10,000 तक सेट कर सकते हैं। पंक्तियों का डेटा रखने के लिए 8 MiB की सीमा है। इनमें से कोई भी सीमा पार होने पर `truncated` का मान `true` हो जाता है। क्लाइंट बचा हुआ जवाब भी पूरा पढ़ता है। सर्वर से भेजी जाने वाली पंक्तियों की संख्या घटाने के लिए SQL में `LIMIT` लगाएँ।
- `columns` में कॉलम का क्रम और दोहराए गए नाम बने रहते हैं। `rows` में `nil` का मतलब SQL `NULL` है, जो खाली स्ट्रिंग से अलग है। बाइनरी मानों के हेक्साडेसिमल प्रीव्यू में अधिकतम 8,192 बाइट दिखते हैं। PostgreSQL में कोई पंक्ति न मिलने पर कॉलम के नाम उपलब्ध नहीं होते। `timestamptz` के मान UTC में दिखते हैं।

## टेस्ट

ऑफ़लाइन टेस्ट के लिए `swift test` चलाएँ।

इंटीग्रेशन टेस्ट के लिए `127.0.0.1` पर अस्थायी इंस्टेंस तैयार करें। हर चुने गए इंजन के लिए `MYSQL_TEST_PORT`, `MARIADB_TEST_PORT` या `POSTGRES_TEST_PORT` सेट करें। फिर `DB_TEST_USERNAME`, `DB_TEST_PASSWORD` और `DB_TEST_DATABASE` सेट करके `swift test` चलाएँ। पासवर्ड से प्रमाणीकरण और अस्थायी टेबल बनाने की अनुमति ज़रूरी है। सामान्य जाँच TLS बंद रखकर होती है। एक अलग टेस्ट में यह जाँचा जाता है कि `127.0.0.1` के लिए भरोसेमंद प्रमाणपत्र न होने पर TLS कनेक्शन विफल हो।

निजी CA की जाँच के लिए `MYSQL_TEST_CA_DER`, `MARIADB_TEST_CA_DER` या `POSTGRES_TEST_CA_DER` में स्थानीय DER फ़ाइल का पथ दें। सर्वर के प्रमाणपत्र पर उसी CA के हस्ताक्षर होने चाहिए और उसके SAN में IP पता `127.0.0.1` शामिल होना चाहिए।

## लाइसेंस और निर्भरताएँ

[Apache 2.0](LICENSE.txt) · [Package.swift](Package.swift) · [SwiftNIO](https://github.com/apple/swift-nio) · [NIOSSL](https://github.com/apple/swift-nio-ssl) · [Swift Log](https://github.com/apple/swift-log)
