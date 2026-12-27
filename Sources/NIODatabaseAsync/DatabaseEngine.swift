/// Each engine has its own catalog dialect, even when it reuses a wire protocol.
public enum DatabaseEngine: String, CaseIterable, Sendable {
    /// MySQL and MariaDB.
    case mysql
    case postgresql
    case redis
    /// ClickHouse HTTP(S), not its native TCP protocol.
    case clickhouse
    case tidb
    case cockroachdb

    public var defaultPort: Int { defaultPort(useTLS: true) }

    public func defaultPort(useTLS: Bool) -> Int {
        switch self {
        case .mysql: 3306
        case .postgresql: 5432
        case .redis: 6379
        case .clickhouse: useTLS ? 8443 : 8123
        case .tidb: 4000
        case .cockroachdb: 26257
        }
    }

    public var usesMySQLProtocol: Bool { self == .mysql || self == .tidb }
    public var usesPostgresProtocol: Bool { self == .postgresql || self == .cockroachdb }

    /// Engines whose metadata queries support checking transactional cell updates.
    public var supportsCellEditing: Bool { self == .mysql || self == .postgresql }

    /// Empty means that no explicit selection is requested. Redis only accepts
    /// canonical decimal indices. The configured server decides the upper bound.
    public func acceptsDatabase(_ name: String) -> Bool {
        guard self == .redis, !name.isEmpty else { return true }
        guard let index = Int32(name), index >= 0 else { return false }
        return String(index) == name
    }
}
