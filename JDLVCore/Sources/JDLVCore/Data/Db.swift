import Foundation
import PostgresNIO

// Db 门面（对齐 Android data/Db.kt）：连接与执行在 MySQLPool；本层保留
// init/query/scalar/check/reset/tables/tableOf/cols/offline 标记形状。
// 异常向上抛（不吞），由调用方（Q 各函数）决定探活/兜底。

public enum Db {
    // MARK: 配置

    /// 注入设置提供器 + 无网判定（App 层调用；settings 变更后须 Db.reset()）
    public static func configure(
        settingsProvider: @escaping () -> MySQLPoolSettings?,
        hasNetwork: (() -> Bool)?
    ) {
        MySQLPool.shared.settingsProvider = settingsProvider
        MySQLPool.shared.hasNetwork = hasNetwork
    }

    /// 全部连接作废（数据源/代理/超时变更时调用）：resetAll 已同时清离线软标记
    public static func reset() {
        MySQLPool.shared.resetAll()
        invalidateSchema()
    }

    // MARK: 离线标记（读透传）

    public static var offlineJdb: Bool { OfflineGate.isOffline("jdb") }
    public static var offlineSht: Bool { OfflineGate.isOffline("sht") }
    public static var offlineAll: Bool { OfflineGate.allOffline }

    public static func markOffline(_ which: String, ms: Int64 = 60_000) {
        OfflineGate.mark(which, ttlMs: ms)
    }

    public static func clearOffline(_ which: String? = nil) {
        OfflineGate.clear(which)
    }

    // MARK: 查询

    /// 只读查询 → [Row]；语句超时 = 设置里的查询超时（默认 8s）；执行前经 SqlPolicy.guard。
    /// lane（R7 P2）：聚合/统计走 .background（并发 1），首屏/交互默认 .interactive。
    public static func query(
        _ which: String, _ sql: String, _ params: [SQLValue?] = [],
        lane: DbLane = .interactive
    ) async throws -> [Row] {
        try await MySQLPool.shared.query(which: which, sql: sql, params: params, lane: lane)
    }

    /// 标量：第一行第一列；Number→Long，否则字符串解析，兜底 0L；空结果 → 0L
    /// （A10/R10：按结果集列定义首位取值，不再依赖无序字典 keys.first）
    public static func scalar(
        _ which: String, _ sql: String, _ params: [SQLValue?] = [],
        lane: DbLane = .interactive
    ) async throws -> Int64 {
        let rows = try await query(which, sql, params, lane: lane)
        guard let first = rows.first else { return 0 }
        let key = first.orderedKeys.first ?? first.keys.first
        guard let key else { return 0 }
        return first.i(key)
    }

    /// 在线探测：一次性短连接（不进池、语句超时 2s）；成功清该库离线标记
    public static func check(_ which: String) async -> Bool {
        await MySQLPool.shared.ping(which)
    }

    // MARK: Schema 探测（失败不缓存 —— NA-03）

    private static let schemaLock = NSLock()
    private static var tablesCache: [String: Set<String>] = [:]
    private static var colsCache: [String: Set<String>] = [:]

    public static func invalidateSchema() {
        schemaLock.lock()
        tablesCache.removeAll()
        colsCache.removeAll()
        schemaLock.unlock()
    }

    /// 表/视图集合（T03 PG 版）：pg_class + pg_namespace，限定 current_schema()，
    /// `relkind IN ('r','p','v','m')` 覆盖普通表、分区父表、视图以及物化视图（facet_* / browse_stats / forum_stats）。
    public static func tables(_ which: String) async -> Set<String> {
        guard let set = try? await tablesStrict(which) else { return [] }
        return set
    }

    /// A10/R10：类型化 schema 探测 —— 「数据源未配置」等错误显式上抛，
    /// 不再吞成空集（诊断路径用；Q 层继续用宽容版 tables/cols 兜底裸表名）。
    /// T03：PG 查询不依赖 MySQL 的 DATABASE()/information_schema.tables。
    public static func tablesStrict(_ which: String) async throws -> Set<String> {
        schemaLock.lock()
        if let hit = tablesCache[which] {
            schemaLock.unlock()
            return hit
        }
        schemaLock.unlock()
        let rows = try await query(
            which,
            "SELECT relname AS t FROM pg_class c " +
                "JOIN pg_namespace n ON n.oid = c.relnamespace " +
                "WHERE n.nspname = current_schema() " +
                "AND c.relkind IN ('r','p','v','m') ORDER BY relname")
        let set = Set(rows.map { $0.s("t") })
        if !set.isEmpty {
            schemaLock.lock()
            tablesCache[which] = set
            schemaLock.unlock()
        }
        return set
    }

    /// sht 库 threads → sht_threads（若存在）；jdb 库 movies 保持 movies
    public static func tableOf(_ which: String, _ base: String) async -> String {
        let candidates = ["sht_\(base)", base]
        let ts = await tables(which)
        for c in candidates where ts.contains(c) {
            return c
        }
        return base
    }

    /// 列名集合（T03 PG 版）：information_schema.columns 限定 current_schema() 与 table_name（绑 String），
    /// 按 ordinal_position 排序。⚠️ 仅用于普通表/视图；物化视图（facet_*/browse_stats/forum_stats）不要调用 `cols`，
    /// 因为它们没有 information_schema.columns 行（PG 不在其中列出物化视图列）。
    public static func cols(_ which: String, _ table: String) async -> Set<String> {
        guard let set = try? await colsStrict(which, table) else { return [] }
        return set
    }

    /// A10/R10：类型化列探测（同 tablesStrict 语义）
    public static func colsStrict(_ which: String, _ table: String) async throws -> Set<String> {
        let key = "\(which).\(table)"
        schemaLock.lock()
        if let hit = colsCache[key] {
            schemaLock.unlock()
            return hit
        }
        schemaLock.unlock()
        let rows = try await query(
            which,
            "SELECT column_name AS name FROM information_schema.columns " +
                "WHERE table_schema = current_schema() AND table_name = ? " +
                "ORDER BY ordinal_position",
            [.string(table)])
        var set = Set<String>()
        for r in rows {
            let name = r.s("name")
            if !name.isEmpty { set.insert(name) }
        }
        if !set.isEmpty {
            schemaLock.lock()
            colsCache[key] = set
            schemaLock.unlock()
        }
        return set
    }
}
