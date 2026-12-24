import Foundation
import SQLite3

// 拾掇 Pro「AI 智能整理」：建议索引（系统自带的 libsqlite3，不加第三方依赖）。单元测试也编译这个文件。
//
// 存在「应用程序支持/Shiduo/ai-index.sqlite」。只存文件的元数据、主题、置信度、脱敏后的摘要和依据、状态，
// 不存文件内容。表：files（一个文件版本一行，主键是指纹）、suppress（「以后不再建议」的规则）。

struct AIIndexRecord: Equatable, Identifiable {
    var fingerprint: String
    var identity: String
    var path: String
    var folder: String
    var name: String
    var topicID: UUID?
    var confidence: Double
    var summary: String
    var keywords: [String]
    var reason: String
    var status: AIFileStatus
    var layer: Int
    var isCloudPlaceholder: Bool
    var updated: Date

    var id: String { fingerprint }
}

enum AISuppressKind: String, CaseIterable {
    /// 一个文件（按身份：卷 UUID + inode，改名、改内容都还认得）。
    case file
    /// 文件名模式（* 和 ? 通配，不分大小写），例如「*.torrent」。
    case namePattern
    /// 一个文件夹（和里面的东西）。
    case folder
}

struct AISuppressRule: Equatable, Identifiable {
    var id: Int64
    var kind: AISuppressKind
    var value: String
    var created: Date
}

enum AISuppressLogic {
    /// 候选文件是否被某条「以后不再建议」规则挡住。
    static func isSuppressed(_ candidate: AIScanCandidate, rules: [AISuppressRule]) -> Bool {
        rules.contains { rule in
            switch rule.kind {
            case .file: return rule.value == candidate.identity
            case .folder: return PathLogic.isSameOrInside(candidate.path, AIScanSafety.trimmed(rule.value))
            case .namePattern: return matches(pattern: rule.value, name: candidate.name)
            }
        }
    }

    /// 通配符匹配（fnmatch，不分大小写）。
    static func matches(pattern: String, name: String) -> Bool {
        guard !pattern.isEmpty else { return false }
        return fnmatch(pattern.lowercased(), name.lowercased(), 0) == 0
    }
}

/// 扫描到一个文件时怎么办。
enum AIScanDecision: Equatable {
    /// 指纹没变：不重新分类（路径变了就只改路径）。
    case unchanged(pathChanged: Bool)
    /// 文件变了，但用户以前对它做过决定（确认 / 忽略 / 不再建议）：沿用决定，不重新问。
    case carryOver(AIIndexRecord)
    /// 被「以后不再建议」挡住。
    case suppressed
    /// 新文件，或者变了且没做过决定：分类。
    case classify
}

enum AIScanPlanner {
    static func decide(_ candidate: AIScanCandidate, byFingerprint: AIIndexRecord?, byIdentity: AIIndexRecord?,
                       rules: [AISuppressRule]) -> AIScanDecision {
        if let existing = byFingerprint {
            return .unchanged(pathChanged: existing.path != candidate.path)
        }
        if let previous = byIdentity, previous.status.isDecided {
            return .carryOver(previous)
        }
        if AISuppressLogic.isSuppressed(candidate, rules: rules) { return .suppressed }
        return .classify
    }
}

/// SQLite 索引。所有调用都加锁，可以在后台线程用。
final class AIIndex {
    static let fileName = "ai-index.sqlite"
    static let schemaVersion: Int32 = 1

    private var db: OpaquePointer?
    private let lock = NSLock()
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// path 为 ":memory:" 时是内存数据库（测试用）。打不开返回 nil。
    init?(path: String) {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        db = handle
        sqlite3_busy_timeout(handle, 2_000)
        guard migrate() else {
            sqlite3_close(handle)
            db = nil
            return nil
        }
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    // MARK: 建表

    private func migrate() -> Bool {
        let version = userVersion()
        // 比这一版新的数据库：表结构可能多了字段，照样能读（只用认得的列），不降级、不删表。
        let statements = [
            """
            CREATE TABLE IF NOT EXISTS files(
              fingerprint TEXT PRIMARY KEY,
              identity TEXT NOT NULL,
              path TEXT NOT NULL,
              folder TEXT NOT NULL,
              name TEXT NOT NULL,
              topic TEXT,
              confidence REAL NOT NULL DEFAULT 0,
              summary TEXT NOT NULL DEFAULT '',
              keywords TEXT NOT NULL DEFAULT '',
              reason TEXT NOT NULL DEFAULT '',
              status TEXT NOT NULL DEFAULT 'pending',
              layer INTEGER NOT NULL DEFAULT 0,
              cloud INTEGER NOT NULL DEFAULT 0,
              updated REAL NOT NULL DEFAULT 0)
            """,
            "CREATE INDEX IF NOT EXISTS files_identity ON files(identity)",
            "CREATE INDEX IF NOT EXISTS files_status ON files(status)",
            "CREATE INDEX IF NOT EXISTS files_folder ON files(folder)",
            """
            CREATE TABLE IF NOT EXISTS suppress(
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              kind TEXT NOT NULL,
              value TEXT NOT NULL,
              created REAL NOT NULL DEFAULT 0,
              UNIQUE(kind, value))
            """,
        ]
        for sql in statements where !exec(sql) { return false }
        if version < Self.schemaVersion { _ = exec("PRAGMA user_version = \(Self.schemaVersion)") }
        return true
    }

    private func userVersion() -> Int32 {
        var version: Int32 = 0
        query("PRAGMA user_version", bind: { _ in }) { stmt in version = sqlite3_column_int(stmt, 0) }
        return version
    }

    @discardableResult
    private func exec(_ sql: String) -> Bool {
        guard let db else { return false }
        return sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    // MARK: 底层

    @discardableResult
    private func run(_ sql: String, bind: (OpaquePointer) -> Void) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        bind(stmt)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    private func query(_ sql: String, bind: (OpaquePointer) -> Void, row: (OpaquePointer) -> Void) {
        guard let db else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bind(stmt)
        while sqlite3_step(stmt) == SQLITE_ROW { row(stmt) }
    }

    private func text(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, Self.transient)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private static func column(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard let raw = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: raw)
    }

    private static let columns = "fingerprint, identity, path, folder, name, topic, confidence, summary, keywords, reason, status, layer, cloud, updated"

    private static func record(_ stmt: OpaquePointer) -> AIIndexRecord {
        let keywords = (column(stmt, 8) ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty }
        return AIIndexRecord(
            fingerprint: column(stmt, 0) ?? "",
            identity: column(stmt, 1) ?? "",
            path: column(stmt, 2) ?? "",
            folder: column(stmt, 3) ?? "",
            name: column(stmt, 4) ?? "",
            topicID: column(stmt, 5).flatMap(UUID.init(uuidString:)),
            confidence: sqlite3_column_double(stmt, 6),
            summary: column(stmt, 7) ?? "",
            keywords: keywords,
            reason: column(stmt, 9) ?? "",
            status: AIFileStatus.lenient(column(stmt, 10)),
            layer: Int(sqlite3_column_int(stmt, 11)),
            isCloudPlaceholder: sqlite3_column_int(stmt, 12) != 0,
            updated: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 13)))
    }

    // MARK: 文件

    func upsert(_ r: AIIndexRecord) {
        lock.lock(); defer { lock.unlock() }
        run("INSERT OR REPLACE INTO files(\(Self.columns)) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)") { s in
            text(s, 1, r.fingerprint)
            text(s, 2, r.identity)
            text(s, 3, r.path)
            text(s, 4, r.folder)
            text(s, 5, r.name)
            text(s, 6, r.topicID?.uuidString)
            sqlite3_bind_double(s, 7, r.confidence)
            text(s, 8, AIRedactor.redact(r.summary))
            text(s, 9, r.keywords.map { $0.replacingOccurrences(of: ",", with: " ") }.joined(separator: ","))
            text(s, 10, AIRedactor.redact(r.reason))
            text(s, 11, r.status.rawValue)
            sqlite3_bind_int(s, 12, Int32(r.layer))
            sqlite3_bind_int(s, 13, r.isCloudPlaceholder ? 1 : 0)
            sqlite3_bind_double(s, 14, r.updated.timeIntervalSince1970)
        }
    }

    func record(fingerprint: String) -> AIIndexRecord? {
        lock.lock(); defer { lock.unlock() }
        var found: AIIndexRecord?
        query("SELECT \(Self.columns) FROM files WHERE fingerprint = ? LIMIT 1", bind: { text($0, 1, fingerprint) }) { found = Self.record($0) }
        return found
    }

    /// 同一个文件（身份）最新的一条记录。
    func record(identity: String) -> AIIndexRecord? {
        lock.lock(); defer { lock.unlock() }
        var found: AIIndexRecord?
        query("SELECT \(Self.columns) FROM files WHERE identity = ? ORDER BY updated DESC LIMIT 1", bind: { text($0, 1, identity) }) { found = Self.record($0) }
        return found
    }

    func records(statuses: Set<AIFileStatus>) -> [AIIndexRecord] {
        lock.lock(); defer { lock.unlock() }
        var list: [AIIndexRecord] = []
        query("SELECT \(Self.columns) FROM files ORDER BY confidence DESC, name ASC", bind: { _ in }) { stmt in
            let r = Self.record(stmt)
            if statuses.contains(r.status) { list.append(r) }
        }
        return list
    }

    func allRecords() -> [AIIndexRecord] {
        records(statuses: Set(AIFileStatus.allCases))
    }

    /// 文件改名 / 挪了位置（指纹没变）：只改路径。
    func updatePath(fingerprint: String, path: String, name: String, folder: String) {
        lock.lock(); defer { lock.unlock() }
        run("UPDATE files SET path = ?, name = ?, folder = ? WHERE fingerprint = ?") { s in
            text(s, 1, path)
            text(s, 2, name)
            text(s, 3, folder)
            text(s, 4, fingerprint)
        }
    }

    /// 改状态（确认 / 忽略 / 不再建议 / 撤回成待确认）。topicID 不为 nil 时同时改主题（「改主题」）。
    func setStatus(_ status: AIFileStatus, fingerprints: [String], topicID: UUID? = nil, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        exec("BEGIN")
        for fp in fingerprints {
            if let topicID {
                run("UPDATE files SET status = ?, topic = ?, updated = ? WHERE fingerprint = ?") { s in
                    text(s, 1, status.rawValue)
                    text(s, 2, topicID.uuidString)
                    sqlite3_bind_double(s, 3, now.timeIntervalSince1970)
                    text(s, 4, fp)
                }
            } else {
                run("UPDATE files SET status = ?, updated = ? WHERE fingerprint = ?") { s in
                    text(s, 1, status.rawValue)
                    sqlite3_bind_double(s, 2, now.timeIntervalSince1970)
                    text(s, 3, fp)
                }
            }
        }
        exec("COMMIT")
    }

    func delete(fingerprint: String) {
        lock.lock(); defer { lock.unlock() }
        run("DELETE FROM files WHERE fingerprint = ?") { text($0, 1, fingerprint) }
    }

    /// 同一个文件的旧版本记录（身份一样、指纹不一样）删掉，只留新的一条。
    func deleteOtherVersions(identity: String, keep fingerprint: String) {
        lock.lock(); defer { lock.unlock() }
        run("DELETE FROM files WHERE identity = ? AND fingerprint <> ?") { s in
            text(s, 1, identity)
            text(s, 2, fingerprint)
        }
    }

    /// 文件夹扫完（在线、没取消）：这次没见到、用户也没做过决定的建议删掉（文件已经不在了）。
    /// 用户做过决定的记录留着（文件回来时沿用）。返回删掉几条。
    @discardableResult
    func removeUnseenUndecided(folder: String, seen: Set<String>) -> Int {
        lock.lock(); defer { lock.unlock() }
        var stale: [String] = []
        query("SELECT fingerprint, status FROM files WHERE folder = ?", bind: { text($0, 1, folder) }) { stmt in
            let fp = Self.column(stmt, 0) ?? ""
            let status = AIFileStatus.lenient(Self.column(stmt, 1))
            if !seen.contains(fp) && !status.isDecided { stale.append(fp) }
        }
        exec("BEGIN")
        for fp in stale { run("DELETE FROM files WHERE fingerprint = ?") { text($0, 1, fp) } }
        exec("COMMIT")
        return stale.count
    }

    /// 「重新判断」：删掉所有没做过决定的建议，下次扫描重新分类。
    func resetUndecided() {
        lock.lock(); defer { lock.unlock() }
        exec("DELETE FROM files WHERE status IN ('pending', 'uncertain')")
    }

    /// 删掉主题时：这个主题的建议删掉（下次重新分类），已确认 / 忽略的变成没有主题的「待确认」。
    func topicRemoved(_ topicID: UUID) {
        lock.lock(); defer { lock.unlock() }
        run("DELETE FROM files WHERE topic = ? AND status IN ('pending', 'uncertain')") { text($0, 1, topicID.uuidString) }
        run("UPDATE files SET topic = NULL, status = 'uncertain' WHERE topic = ? AND status IN ('confirmed', 'ignored')") {
            text($0, 1, topicID.uuidString)
        }
        run("UPDATE files SET topic = NULL WHERE topic = ?") { text($0, 1, topicID.uuidString) }
    }

    // MARK: 不再建议

    func addSuppress(_ kind: AISuppressKind, value: String, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        run("INSERT OR IGNORE INTO suppress(kind, value, created) VALUES(?,?,?)") { s in
            text(s, 1, kind.rawValue)
            text(s, 2, value)
            sqlite3_bind_double(s, 3, now.timeIntervalSince1970)
        }
    }

    func removeSuppress(id: Int64) {
        lock.lock(); defer { lock.unlock() }
        run("DELETE FROM suppress WHERE id = ?") { sqlite3_bind_int64($0, 1, id) }
    }

    /// 认不出的规则类型（以后版本加的）跳过。
    func suppressRules() -> [AISuppressRule] {
        lock.lock(); defer { lock.unlock() }
        var list: [AISuppressRule] = []
        query("SELECT id, kind, value, created FROM suppress ORDER BY id", bind: { _ in }) { stmt in
            guard let kind = Self.column(stmt, 1).flatMap(AISuppressKind.init(rawValue:)) else { return }
            list.append(AISuppressRule(id: sqlite3_column_int64(stmt, 0), kind: kind, value: Self.column(stmt, 2) ?? "",
                                       created: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))))
        }
        return list
    }

    /// 直接执行一条 SQL（只给测试用：模拟旧版本 / 手改的数据）。
    func executeForTesting(_ sql: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return exec(sql)
    }
}
