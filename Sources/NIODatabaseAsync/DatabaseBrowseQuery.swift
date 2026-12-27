import Foundation

/// Fetch one extra row so the browser can offer the next page without a COUNT query.
public enum DatabaseBrowseQuery: Equatable, Sendable {
    case databases
    case tables(database: String)
    case primaryKey(schema: String, table: String)
    case columns(schema: String, table: String)
    case rows(schema: String, table: String)

    public static let pageSize = 100

    public enum Failure: Error, Equatable, Sendable { case unsupportedEngine, invalidOffset, invalidName }

    /// Generate a read-only statement using exact catalog identifiers. For PostgreSQL
    /// and CockroachDB, open a connection to the selected database before listing tables.
    /// Rows use the supplied primary key order when available. Metadata for updating
    /// cells is only available for MySQL, MariaDB and PostgreSQL.
    public func sql(for engine: DatabaseEngine, offset: Int = 0, orderBy: [String] = []) throws -> String {
        guard engine != .redis else { throw Failure.unsupportedEngine }
        guard offset >= 0 else { throw Failure.invalidOffset }
        let query: String
        switch self {
        case .databases:
            switch engine {
            case .mysql: query = Self.mysqlDatabases
            case .tidb:
                // A per-table grant can make the table visible without a SCHEMATA entry.
                query = """
                    SELECT SCHEMA_NAME AS database_name FROM information_schema.SCHEMATA
                    UNION SELECT TABLE_SCHEMA AS database_name FROM information_schema.TABLES
                    ORDER BY CASE WHEN LOWER(database_name) IN
                        ('information_schema', 'mysql', 'performance_schema', 'sys', 'metrics_schema')
                        THEN 1 ELSE 0 END, CAST(database_name AS BINARY)
                    """
            case .postgresql, .cockroachdb: query = Self.postgresDatabases
            case .clickhouse:
                query = "SELECT name AS database_name FROM system.databases ORDER BY name"
            case .redis: throw Failure.unsupportedEngine
            }
        case .tables(let database):
            let hex = try Self.hex(database)
            switch engine {
            case .mysql: query = Self.mysqlTables(hex)
            case .tidb:
                // TiDB can omit readable tables with the correlated MySQL HAVING clause.
                query = """
                    SELECT t.TABLE_SCHEMA AS table_schema, t.TABLE_NAME AS table_name, t.TABLE_TYPE AS table_type
                    FROM information_schema.TABLES AS t
                    JOIN information_schema.COLUMNS AS c ON c.TABLE_SCHEMA = t.TABLE_SCHEMA AND c.TABLE_NAME = t.TABLE_NAME
                    WHERE CAST(t.TABLE_SCHEMA AS BINARY) = X'\(hex)'
                      AND t.TABLE_TYPE IN ('BASE TABLE', 'VIEW', 'SYSTEM VIEW', 'SYSTEM VERSIONED')
                    GROUP BY t.TABLE_SCHEMA, t.TABLE_NAME, t.TABLE_TYPE
                    HAVING LOWER(t.TABLE_SCHEMA) = 'information_schema' OR MIN(FIND_IN_SET('select', LOWER(c.PRIVILEGES))) > 0
                    ORDER BY CAST(t.TABLE_NAME AS BINARY)
                    """
            case .postgresql: query = Self.postgresTables(hex)
            case .cockroachdb:
                query = """
                    SELECT table_schema, table_name, table_type FROM information_schema.tables
                    WHERE table_catalog = current_database()
                      AND current_database() = convert_from(decode('\(hex)', 'hex'), 'UTF8')
                      AND table_schema NOT IN ('pg_catalog', 'information_schema', 'crdb_internal', 'pg_extension')
                      AND table_type IN ('BASE TABLE', 'VIEW', 'MATERIALIZED VIEW')
                      AND has_schema_privilege(table_schema, 'USAGE')
                      AND has_table_privilege(quote_ident(table_schema) || '.' || quote_ident(table_name), 'SELECT')
                    ORDER BY table_schema, table_name
                    """
            case .clickhouse:
                query = """
                    SELECT database AS table_schema, name AS table_name, engine AS table_type
                    FROM system.tables WHERE database = unhex('\(hex)') AND is_temporary = 0
                    ORDER BY name
                    """
            case .redis: throw Failure.unsupportedEngine
            }
        case .primaryKey(let schema, let table):
            guard engine != .clickhouse else { throw Failure.unsupportedEngine }
            let schemaHex = try Self.hex(schema)
            let tableHex = try Self.hex(table)
            query = engine.usesMySQLProtocol ? Self.mysqlPrimaryKey(schemaHex, tableHex)
                                            : Self.postgresPrimaryKey(schemaHex, tableHex)
        case .columns(let schema, let table):
            guard engine.supportsCellEditing else { throw Failure.unsupportedEngine }
            // Editing needs the entire definition in SELECT * order, even for wide tables.
            // The caller rejects truncated driver results instead of paging this metadata.
            guard offset == 0 else { throw Failure.invalidOffset }
            let schemaHex = try Self.hex(schema)
            let tableHex = try Self.hex(table)
            return engine == .mysql ? Self.mysqlColumns(schemaHex, tableHex)
                                    : Self.postgresColumns(schemaHex, tableHex)
        case .rows(let schema, let table):
            func quoted(_ name: String) throws -> String { try Self.quotedIdentifier(name, for: engine) }
            let relation = try quoted(schema) + "." + quoted(table)
            // With no known key, avoid a full sort on an arbitrary, possibly unindexed column.
            let keys = try orderBy.map(quoted)
            let order = keys.isEmpty ? "" : " ORDER BY " + keys.joined(separator: ", ")
            query = "SELECT * FROM \(relation)\(order)"
        }
        return "\(query) LIMIT \(Self.pageSize + 1) OFFSET \(offset)"
    }

    /// Quote one component of a qualified name, never a SQL expression or a string value.
    public static func quotedIdentifier(_ name: String, for engine: DatabaseEngine) throws -> String {
        guard engine != .redis else { throw Failure.unsupportedEngine }
        try validate(name)
        if engine == .clickhouse {
            // ClickHouse interprets backslash escapes inside quoted identifiers.
            let escaped = name.replacingOccurrences(of: "\\", with: "\\\\", options: .literal)
                .replacingOccurrences(of: "`", with: "\\`", options: .literal)
            return "`\(escaped)`"
        }
        let delimiter = engine.usesMySQLProtocol ? "`" : "\""
        let escaped = name.replacingOccurrences(of: delimiter, with: delimiter + delimiter, options: .literal)
        return delimiter + escaped + delimiter
    }

    private static func validate(_ name: String) throws {
        guard !name.isEmpty, !name.utf8.contains(0) else { throw Failure.invalidName }
    }

    // Encode only the UTF-8 bytes of a catalog value. No SQL string escape mode is assumed.
    private static func hex(_ name: String) throws -> String {
        try validate(name)
        return name.utf8.map { String(format: "%02x", $0) }.joined()
    }

    // SCHEMATA is already filtered to the databases visible to the current MySQL account.
    private static let mysqlDatabases = """
        SELECT SCHEMA_NAME AS database_name FROM information_schema.SCHEMATA
        ORDER BY CASE WHEN LOWER(SCHEMA_NAME) IN ('information_schema', 'mysql', 'performance_schema', 'sys')
                      THEN 1 ELSE 0 END, CAST(SCHEMA_NAME AS BINARY)
        """

    private static let postgresDatabases = """
        SELECT datname AS database_name FROM pg_catalog.pg_database
        WHERE datallowconn AND pg_catalog.has_database_privilege(oid, 'CONNECT')
        ORDER BY CASE WHEN datistemplate OR datname = 'postgres' THEN 1 ELSE 0 END,
                 datname COLLATE pg_catalog."C"
        """

    private static func mysqlTables(_ databaseHex: String) -> String {
        // TABLES also exposes objects with write-only grants. Check effective column
        // privileges, except for the metadata views available in information_schema.
        """
        SELECT t.TABLE_SCHEMA AS table_schema, t.TABLE_NAME AS table_name, t.TABLE_TYPE AS table_type
        FROM information_schema.TABLES AS t
        WHERE CAST(t.TABLE_SCHEMA AS BINARY) = X'\(databaseHex)'
          AND t.TABLE_TYPE IN ('BASE TABLE', 'VIEW', 'SYSTEM VIEW', 'SYSTEM VERSIONED')
          AND (LOWER(t.TABLE_SCHEMA) = 'information_schema' OR EXISTS (
              SELECT 1 FROM information_schema.COLUMNS AS c
              WHERE c.TABLE_SCHEMA = t.TABLE_SCHEMA AND c.TABLE_NAME = t.TABLE_NAME
              HAVING MIN(FIND_IN_SET('select', LOWER(c.PRIVILEGES))) > 0
          ))
        ORDER BY CAST(t.TABLE_NAME AS BINARY)
        """
    }

    private static func postgresTables(_ databaseHex: String) -> String {
        // PostgreSQL catalogs are local to the selected connection. Confirm its database
        // before returning relations from any schema, including public.
        """
        SELECT n.nspname AS table_schema, c.relname AS table_name,
               CASE c.relkind WHEN 'v' THEN 'VIEW' WHEN 'm' THEN 'MATERIALIZED VIEW'
                              WHEN 'f' THEN 'FOREIGN TABLE' ELSE 'BASE TABLE' END AS table_type
        FROM pg_catalog.pg_class AS c
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        WHERE pg_catalog.current_database()::text COLLATE pg_catalog."C"
              = pg_catalog.convert_from(pg_catalog.decode('\(databaseHex)', 'hex'), 'UTF8')
          AND c.relkind IN ('r', 'p', 'v', 'm', 'f') AND c.relispopulated
          AND n.nspname <> 'information_schema' AND pg_catalog.left(n.nspname, 3) <> 'pg_'
          AND pg_catalog.has_schema_privilege(n.oid, 'USAGE')
          AND pg_catalog.has_table_privilege(c.oid, 'SELECT')
        ORDER BY n.nspname COLLATE pg_catalog."C", c.relname COLLATE pg_catalog."C"
        """
    }

    private static func mysqlPrimaryKey(_ schemaHex: String, _ tableHex: String) -> String {
        """
        SELECT COLUMN_NAME AS column_name FROM information_schema.KEY_COLUMN_USAGE
        WHERE CONSTRAINT_NAME = 'PRIMARY'
          AND CAST(TABLE_SCHEMA AS BINARY) = X'\(schemaHex)'
          AND CAST(TABLE_NAME AS BINARY) = X'\(tableHex)'
        ORDER BY ORDINAL_POSITION
        """
    }

    private static func postgresPrimaryKey(_ schemaHex: String, _ tableHex: String) -> String {
        """
        SELECT a.attname AS column_name
        FROM pg_catalog.pg_constraint AS k
        JOIN pg_catalog.pg_class AS c ON c.oid = k.conrelid
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        CROSS JOIN LATERAL pg_catalog.unnest(k.conkey) WITH ORDINALITY AS keycol(attnum, ord)
        JOIN pg_catalog.pg_attribute AS a ON a.attrelid = c.oid AND a.attnum = keycol.attnum
        WHERE k.contype = 'p'
          AND n.nspname::text COLLATE pg_catalog."C"
              = pg_catalog.convert_from(pg_catalog.decode('\(schemaHex)', 'hex'), 'UTF8')
          AND c.relname::text COLLATE pg_catalog."C"
              = pg_catalog.convert_from(pg_catalog.decode('\(tableHex)', 'hex'), 'UTF8')
        ORDER BY keycol.ord
        """
    }

    private static func mysqlColumns(_ schemaHex: String, _ tableHex: String) -> String {
        """
        SELECT c.COLUMN_NAME AS column_name, c.DATA_TYPE AS data_type, c.IS_NULLABLE AS is_nullable,
               CASE WHEN t.TABLE_TYPE = 'BASE TABLE' AND t.ENGINE = 'InnoDB'
                         AND LOWER(c.TABLE_SCHEMA) NOT IN ('information_schema', 'mysql', 'performance_schema', 'sys')
                         AND FIND_IN_SET('update', LOWER(c.PRIVILEGES)) > 0
                         AND COALESCE(c.GENERATION_EXPRESSION, '') = ''
                         AND LOCATE('auto_increment', LOWER(c.EXTRA)) = 0
                    THEN 'YES' ELSE 'NO' END AS is_updatable
        FROM information_schema.COLUMNS AS c
        JOIN information_schema.TABLES AS t
          ON CAST(t.TABLE_SCHEMA AS BINARY) = CAST(c.TABLE_SCHEMA AS BINARY)
         AND CAST(t.TABLE_NAME AS BINARY) = CAST(c.TABLE_NAME AS BINARY)
        WHERE CAST(c.TABLE_SCHEMA AS BINARY) = X'\(schemaHex)'
          AND CAST(c.TABLE_NAME AS BINARY) = X'\(tableHex)'
        ORDER BY c.ORDINAL_POSITION
        """
    }

    private static func postgresColumns(_ schemaHex: String, _ tableHex: String) -> String {
        """
        SELECT a.attname AS column_name, t.typname AS data_type,
               CASE WHEN a.attnotnull THEN 'NO' ELSE 'YES' END AS is_nullable,
               CASE WHEN c.relkind = 'r' AND NOT c.relispartition
                         AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_inherits AS i
                                         WHERE i.inhparent = c.oid OR i.inhrelid = c.oid)
                         AND n.nspname <> 'information_schema' AND pg_catalog.left(n.nspname, 3) <> 'pg_'
                         AND t.typnamespace = 'pg_catalog'::pg_catalog.regnamespace
                         AND a.attgenerated = '' AND a.attidentity = ''
                         AND pg_catalog.has_column_privilege(c.oid, a.attnum, 'UPDATE')
                    THEN 'YES' ELSE 'NO' END AS is_updatable
        FROM pg_catalog.pg_attribute AS a
        JOIN pg_catalog.pg_class AS c ON c.oid = a.attrelid
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        JOIN pg_catalog.pg_type AS t ON t.oid = a.atttypid
        WHERE a.attnum > 0 AND NOT a.attisdropped
          AND n.nspname::text COLLATE pg_catalog."C"
              = pg_catalog.convert_from(pg_catalog.decode('\(schemaHex)', 'hex'), 'UTF8')
          AND c.relname::text COLLATE pg_catalog."C"
              = pg_catalog.convert_from(pg_catalog.decode('\(tableHex)', 'hex'), 'UTF8')
        ORDER BY a.attnum
        """
    }
}
