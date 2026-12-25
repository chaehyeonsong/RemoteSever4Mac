import Foundation
import SQLite3

struct Row: Sendable {
    var id: Int64
    var parent: Int64
    var name: String        // 서버의 실제 이름
    var display: String     // Finder에 보이는 이름 (대소문자만 다른 이름이 겹칠 때 달라진다)
    var kind: RemoteItem.Kind
    var size: Int64
    var mtime: Double
    var exec: Bool
    var link: String?

    var contentVersion: String { kind == .file ? "\(size)-\(Int64(mtime))" : kind == .link ? "l" + (link ?? "") : "d" }
    var item: RemoteItem {
        RemoteItem(id: Store.key(id), parent: Store.key(parent), name: display, kind: kind, size: size, mtime: mtime, exec: exec, link: link,
                   contentVersion: contentVersion, metadataVersion: "\(parent)/\(display)/\(contentVersion)/\(exec)")
    }
    func same(_ o: Row) -> Bool { display == o.display && kind == o.kind && exec == o.exec && contentVersion == o.contentVersion }
}

/// 항목 번호와 원격 경로의 대응표, 그리고 변경 기록. 엔진 액터 안에서만 쓴다.
final class Store {
    static let root: Int64 = 1
    static func key(_ id: Int64) -> String { id == root ? "root" : "i\(id)" }
    static func id(_ key: String) -> Int64? { key == "root" ? root : key.hasPrefix("i") ? Int64(key.dropFirst()) : nil }

    private var db: OpaquePointer?
    private(set) var uuid = ""

    init(path: String) throws {
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw DriveError.other("데이터베이스를 열 수 없습니다") }
        try run("PRAGMA journal_mode=WAL"); try run("PRAGMA synchronous=NORMAL")
        try run("CREATE TABLE IF NOT EXISTS items(id INTEGER PRIMARY KEY AUTOINCREMENT, parent INTEGER, name TEXT, display TEXT, kind TEXT, size INTEGER, mtime REAL, exec INTEGER, link TEXT, listed REAL DEFAULT 0, UNIQUE(parent,name))")
        try run("CREATE TABLE IF NOT EXISTS changes(seq INTEGER PRIMARY KEY AUTOINCREMENT, id INTEGER, deleted INTEGER)")
        try run("CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v TEXT)")
        try run("INSERT OR IGNORE INTO items(id,parent,name,display,kind,size,mtime,exec) VALUES(1,0,'','','dir',0,0,0)")
        try run("INSERT OR IGNORE INTO meta VALUES('uuid',?)", UUID().uuidString)
        uuid = try query("SELECT v FROM meta WHERE k='uuid'") { Self.text($0, 0) }.first ?? ""
    }
    deinit { sqlite3_close(db) }

    // MARK: SQLite

    private static func text(_ s: OpaquePointer?, _ i: Int32) -> String { sqlite3_column_text(s, i).map { String(cString: $0) } ?? "" }

    @discardableResult
    private func query<T>(_ sql: String, _ args: Any?..., map: (OpaquePointer?) -> T) throws -> [T] { try exec(sql, args, map) }
    private func run(_ sql: String, _ args: Any?...) throws { _ = try exec(sql, args) { _ in () } }

    private func exec<T>(_ sql: String, _ args: [Any?], _ map: (OpaquePointer?) -> T) throws -> [T] {
        var s: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK else { throw fail() }
        defer { sqlite3_finalize(s) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (n, a) in args.enumerated() {
            let i = Int32(n + 1)
            switch a {
            case let v as Int64: sqlite3_bind_int64(s, i, v)
            case let v as Int: sqlite3_bind_int64(s, i, Int64(v))
            case let v as Bool: sqlite3_bind_int(s, i, v ? 1 : 0)
            case let v as Double: sqlite3_bind_double(s, i, v)
            case let v as String: sqlite3_bind_text(s, i, v, -1, transient)
            default: sqlite3_bind_null(s, i)
            }
        }
        var out: [T] = []
        while true {
            switch sqlite3_step(s) {
            case SQLITE_ROW: out.append(map(s))
            case SQLITE_DONE: return out
            default: throw fail()
            }
        }
    }
    private func fail() -> DriveError { .other("데이터베이스 오류: " + String(cString: sqlite3_errmsg(db))) }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try run("BEGIN")
        do { let r = try body(); try run("COMMIT"); return r } catch { try? run("ROLLBACK"); throw error }
    }

    // MARK: 항목

    private static let cols = "id,parent,name,display,kind,size,mtime,exec,link"
    private static func row(_ s: OpaquePointer?) -> Row {
        Row(id: sqlite3_column_int64(s, 0), parent: sqlite3_column_int64(s, 1), name: text(s, 2), display: text(s, 3),
            kind: .init(rawValue: text(s, 4)) ?? .file, size: sqlite3_column_int64(s, 5), mtime: sqlite3_column_double(s, 6),
            exec: sqlite3_column_int(s, 7) != 0, link: sqlite3_column_type(s, 8) == SQLITE_NULL ? nil : text(s, 8))
    }

    func row(_ id: Int64) throws -> Row? { try query("SELECT \(Self.cols) FROM items WHERE id=?", id, map: Self.row).first }
    func child(_ parent: Int64, _ name: String) throws -> Row? { try query("SELECT \(Self.cols) FROM items WHERE parent=? AND name=?", parent, name, map: Self.row).first }
    func children(_ parent: Int64) throws -> [Row] { try query("SELECT \(Self.cols) FROM items WHERE parent=? AND id<>1", parent, map: Self.row) }

    /// 루트부터의 이름들. 중간이 사라졌으면 nil.
    func components(_ id: Int64) throws -> [String]? {
        var out: [String] = [], cur = id
        while cur != Self.root {
            guard let r = try row(cur), out.count < 512 else { return nil }
            out.insert(r.name, at: 0)
            cur = r.parent
        }
        return out
    }

    func insert(_ r: Row) throws -> Row {
        try run("INSERT INTO items(parent,name,display,kind,size,mtime,exec,link) VALUES(?,?,?,?,?,?,?,?)", r.parent, r.name, r.display, r.kind.rawValue, r.size, r.mtime, r.exec, r.link)
        var n = r
        n.id = sqlite3_last_insert_rowid(db)
        return n
    }
    func update(_ r: Row) throws {
        if let old = try child(r.parent, r.name), old.id != r.id { try delete(old.id, journal: true) }
        try run("UPDATE items SET parent=?,name=?,display=?,kind=?,size=?,mtime=?,exec=?,link=? WHERE id=?", r.parent, r.name, r.display, r.kind.rawValue, r.size, r.mtime, r.exec, r.link, r.id)
    }
    func delete(_ id: Int64, journal j: Bool) throws {
        guard id != Self.root else { return }
        try run("WITH RECURSIVE t(i) AS (SELECT ? UNION ALL SELECT items.id FROM items JOIN t ON items.parent=t.i) DELETE FROM items WHERE id IN (SELECT i FROM t)", id)
        if j { try journal(id, deleted: true) }
    }

    func isListed(_ id: Int64) throws -> Bool { try query("SELECT listed FROM items WHERE id=?", id) { sqlite3_column_double($0, 0) > 0 }.first ?? false }
    func markListed(_ id: Int64) throws { try run("UPDATE items SET listed=? WHERE id=?", Date().timeIntervalSince1970, id) }
    /// 한 번이라도 열어 본 폴더들, 최근에 연 순서.
    func listedDirs() throws -> [Int64] { try query("SELECT id FROM items WHERE listed>0 AND kind='dir' ORDER BY listed DESC") { sqlite3_column_int64($0, 0) } }

    // MARK: 변경 기록

    func journal(_ id: Int64, deleted: Bool) throws { try run("INSERT INTO changes(id,deleted) VALUES(?,?)", id, deleted) }
    private func bound(_ f: String) throws -> Int64 { try query("SELECT COALESCE(\(f)(seq),0) FROM changes") { sqlite3_column_int64($0, 0) }.first ?? 0 }
    func lastSeq() throws -> Int64 { try query("SELECT COALESCE((SELECT seq FROM sqlite_sequence WHERE name='changes'),0)") { sqlite3_column_int64($0, 0) }.first ?? 0 }
    func trim() throws { try run("DELETE FROM changes WHERE seq < ?", try lastSeq() - 50000) }

    func changes(after seq: Int64, limit: Int = 500) throws -> (rows: [Row], deleted: [Int64], last: Int64, more: Bool) {
        let first = try bound("MIN")
        if seq > (try lastSeq()) || (first > 0 && seq < first - 1) { throw DriveError.expired }
        let c = try query("SELECT seq,id,deleted FROM changes WHERE seq>? ORDER BY seq LIMIT ?", seq, limit) {
            (sqlite3_column_int64($0, 0), sqlite3_column_int64($0, 1), sqlite3_column_int($0, 2) != 0)
        }
        var rows: [Row] = [], gone: [Int64] = [], seen = Set<Int64>()
        for (_, id, _) in c where seen.insert(id).inserted {
            if let r = try row(id) { rows.append(r) } else { gone.append(id) }
        }
        return (rows, gone, c.last?.0 ?? seq, c.count == limit)
    }
}
