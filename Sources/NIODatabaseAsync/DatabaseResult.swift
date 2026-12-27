import Foundation

public struct DatabaseResult: Equatable, Sendable {
    /// Column order and duplicate names are preserved.
    public let columns: [String]
    /// Each nil represents SQL NULL, distinct from an empty string.
    public let rows: [[String?]]
    public let affectedRows: Int?
    /// Additional rows exceeded the configured row count or the result memory budget.
    public let truncated: Bool

    init(columns: [String], rows: [[String?]], affectedRows: Int? = nil, truncated: Bool = false) {
        self.columns = columns
        self.rows = rows
        self.affectedRows = affectedRows
        self.truncated = truncated
    }
}

// A driver delivers callbacks in order on its event loop. Only the completed
// result crosses back to the caller, after the final callback has returned.
final class ResultBuffer: @unchecked Sendable {
    private let limit: Int
    private var columns: [String] = []
    private var rows: [[String?]] = []
    private var remaining = 8 * 1024 * 1024
    private(set) var isFull = false
    var hasColumns: Bool { !columns.isEmpty }

    init(limit: Int) { self.limit = limit }

    func setColumns(_ names: [String]) {
        guard !hasColumns else { return }
        columns = names
    }

    func append(_ row: [String?]) {
        guard !isFull, rows.count < limit else { isFull = true; return }
        let cost = row.reduce(row.count * MemoryLayout<String?>.stride) { $0 + ($1?.utf8.count ?? 0) }
        guard cost <= remaining else { isFull = true; return }
        remaining -= cost
        rows.append(row)
    }

    func finish(affectedRows: Int? = nil) -> DatabaseResult {
        DatabaseResult(columns: columns, rows: rows, affectedRows: affectedRows, truncated: isFull)
    }
}
