import Foundation
import PostgresNIO
import NIOCore
import NIOPosix
import NIOSSL
import Logging

// MARK: - 错误类型

public enum DbErrorKind {
    case connection   // 连接级（refused/timeout/closed/handshake）——可重试、置离线
    case semantic     // 语义级（对应 PostgreSQL SQLSTATE 22/23/28/42 等）——不重试
    case timeout      // 语句超时——作废连接，不重试
    case noNetwork    // 系统无网——置离线 30s
}

public struct DbError: Error, CustomStringConvertible {
    public let kind: DbErrorKind
    public let message: String
    public let errorCode: Int?
    public let sqlState: String?

    public init(kind: DbErrorKind, message: String, errorCode: Int? = nil,
                sqlState: String? = nil) {
        self.kind = kind
        self.message = message
        self.errorCode = errorCode
        self.sqlState = sqlState
    }

    public var description: String { message }
}

/// 语句超时（不重试，直接向上层报"查询超时"）
public struct QueryTimeoutError: Error, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// 无网快速失败
public struct NoNetworkError: Error, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// 语义模型未导入（Q.SemanticUnavailableException 对应）
public struct SemanticUnavailableError: Error, CustomStringConvertible {
    public let message: String
    public init(_ message: String = "语义模型未导入") { self.message = message }
    public var description: String { message }
}

// MARK: - EventLoopFuture → async 桥接（带一次性保护的 promise）

func awaitFuture<T>(_ f: EventLoopFuture<T>) async throws -> T {
    try await withCheckedThrowingContinuation { cont in
        f.whenComplete { r in
            switch r {
            case .success(let v): cont.resume(returning: v)
            case .failure(let e): cont.resume(throwing: e)
            }
        }
    }
}

/// 一次性结果盒：超时与正常完成竞态时保证 promise 只 resolve 一次
final class OneShot<T> {
    private let lock = NSLock()
    private var fired = false
    private let promise: EventLoopPromise<T>

    init(on el: EventLoop) {
        promise = el.makePromise(of: T.self)
    }

    var futureResult: EventLoopFuture<T> { promise.futureResult }

    /// R9/R3：竞态判定（迟到成功方据此关闭连接）
    var isFired: Bool {
        lock.lock(); defer { lock.unlock() }
        return fired
    }

    func succeed(_ v: T) {
        lock.lock()
        if fired { lock.unlock(); return }
        fired = true
        lock.unlock()
        promise.succeed(v)
    }

    func fail(_ e: Error) {
        lock.lock()
        if fired { lock.unlock(); return }
        fired = true
        lock.unlock()
        promise.fail(e)
    }
}

/// 超时包装：把 make() 产生的 future 与 event loop 上的定时器竞速。
/// 超时后 future 自身继续跑完（与 Android"语句超时后连接作废"语义一致，调用方负责关连接）。
func raceTimeout<T>(
    _ seconds: Int, on el: EventLoop, _ make: () -> EventLoopFuture<T>
) async throws -> T {
    let box = OneShot<T>(on: el)
    make().whenComplete { r in
        switch r {
        case .success(let v): box.succeed(v)
        case .failure(let e): box.fail(e)
        }
    }
    _ = el.scheduleTask(in: .milliseconds(Int64(seconds) * 1000)) {
        box.fail(QueryTimeoutError("timeout after \(seconds)s"))
    }
    return try await awaitFuture(box.futureResult)
}

// MARK: - 设置

/// PostgreSQL 连接设置（名称保留 MySQLPoolSettings 以减少 App/Core 门面改动）。
/// 默认 TLS 关闭（pg17 ssl=off）；端口由调用方/设置提供，默认 5432 在 AppSettings 调整。
public struct MySQLPoolSettings {
    public var host: String
    public var port: Int
    public var user: String
    public var pass: String
    public var jdbDb: String
    public var shtDb: String
    public var tls: Bool
    public var connectTimeout: Int    // 秒
    public var queryTimeout: Int      // 秒
    /// SOCKS 隧道模式下：连接 host=127.0.0.1:tunnelPort，但 TLS SNI 仍填真实主机
    public var serverHostname: String?

    public init(host: String, port: Int, user: String, pass: String,
                jdbDb: String, shtDb: String, tls: Bool = false,
                connectTimeout: Int = 8, queryTimeout: Int = 8,
                serverHostname: String? = nil) {
        self.host = host
        self.port = port
        self.user = user
        self.pass = pass
        self.jdbDb = jdbDb
        self.shtDb = shtDb
        self.tls = tls
        self.connectTimeout = connectTimeout
        self.queryTimeout = queryTimeout
        self.serverHostname = serverHostname
    }
}

// MARK: - AsyncSemaphore

public final class AsyncSemaphore {
    private let lock = NSLock()
    private var permits: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(_ permits: Int) { self.permits = permits }

    public func acquire() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if permits > 0 {
                permits -= 1
                lock.unlock()
                cont.resume()
            } else {
                waiters.append(cont)
                lock.unlock()
            }
        }
    }

    public func release() {
        lock.lock()
        if !waiters.isEmpty {
            let cont = waiters.removeFirst()
            lock.unlock()
            cont.resume()
        } else {
            permits += 1
            lock.unlock()
        }
    }
}

// MARK: - 连接构建

public enum ConnFactory {
    /// R9/R13：显式白名单（非 jdb/sht 一律类型化错误，不再默认映射 sht）
    public static func databaseName(_ which: String, _ s: MySQLPoolSettings) throws -> String {
        switch which {
        case "jdb": return s.jdbDb
        case "sht": return s.shtDb
        default: throw DbError(kind: .semantic, message: "未知数据源 (which=\(which))")
        }
    }

    /// 构造 PostgresNIO 连接配置：默认 TLS 关闭；开启 TLS 时用系统信任根的完整证书/主机名校验，
    /// 不自签静默跳过校验（用户需在服务端与客户端正确配置证书；本任务不引入 insecure TLS）。
    static func configuration(_ which: String, _ s: MySQLPoolSettings) throws -> PostgresConnection.Configuration {
        let db = try databaseName(which, s)
        var tls: PostgresConnection.Configuration.TLS = .disable
        if s.tls {
            var sslConfig = TLSConfiguration.makeClientConfiguration()
            sslConfig.certificateVerification = .fullVerification
            let context = try NIOSSLContext(configuration: sslConfig)
            tls = .require(context)
        }
        var cfg = PostgresConnection.Configuration(
            host: s.host, port: s.port,
            username: s.user, password: s.pass.isEmpty ? nil : s.pass,
            database: db, tls: tls)
        cfg.options.connectTimeout = .milliseconds(Int64(max(0, s.connectTimeout)) * 1000)
        if s.tls { cfg.options.tlsServerName = s.serverHostname ?? s.host }
        // 不设置 additionalStartupParameters；只读/超时/plan_cache_mode 由 jdlv_app 角色承担。
        return cfg
    }

    static func connect(_ which: String, _ s: MySQLPoolSettings,
                        on group: EventLoopGroup, logger: Logger) async throws -> PostgresConnection {
        let cfg: PostgresConnection.Configuration
        do {
            cfg = try configuration(which, s)
        } catch let e as DbError {
            throw e
        } catch {
            throw DbError(kind: .connection, message: "TLS 配置失败: \(error)")
        }
        let el = group.next()
        let box = OneShot<PostgresConnection>(on: el)
        let id = Int.random(in: 0...Int(Int32.max))
        let fut: EventLoopFuture<PostgresConnection> = PostgresConnection.connect(
            on: el, configuration: cfg, id: id, logger: logger)
        fut.whenComplete { r in
            switch r {
            case .success(let c):
                // R9/R3：连接超时已触发 → 迟到成功。OneShot 会忽略该结果，
                // 必须关闭迟到连接（否则连接 deinit 撞 assert(isClosed)）。
                if box.isFired {
                    MySQLPool.pinned.add(c)
                    Task { [c] in
                        _ = try? await c.close()
                        MySQLPool.pinned.remove(c)
                    }
                } else {
                    box.succeed(c)
                }
            case .failure(let e): box.fail(e)
            }
        }
        _ = el.scheduleTask(in: .milliseconds(Int64(max(0, s.connectTimeout)) * 1000)) {
            box.fail(DbError(kind: .connection, message: "连接超时 (\(s.connectTimeout)s)"))
        }
        do {
            return try await awaitFuture(box.futureResult)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if let db = error as? DbError { throw db }
            // T03：PSQLError 带 SQLSTATE（如认证失败 28P01/28000、库不存在 3D000）时保留分类，
            // 不再一律归为连接级；ErrText 据此输出对应文案，isConn 不会把 28/3D000 当连接中断。
            if let pg = error as? PSQLError, let st = pg.serverInfo?[.sqlState], !st.isEmpty {
                let nonConn = st.hasPrefix("28") || st == "3D000" || st.hasPrefix("42") ||
                    st.hasPrefix("22") || st.hasPrefix("23") || st == ErrText.SQLSTATE_QUERY_CANCELED
                throw DbError(
                    kind: nonConn ? .semantic : .connection,
                    message: pg.serverInfo?[.message] ?? ErrText.short(pg),
                    errorCode: nil, sqlState: st)
            }
            throw DbError(kind: .connection, message: "PostgreSQL 连接失败: \(ErrText.short(error))")
        }
    }
}

// MARK: - PostgreSQL 池（对外保留 MySQLPool 类型名，兼容 Db/App 引用）

/// R7 P2 连接池分层：interactive（首屏/详情/交互）与 background（taxonomy/统计/
/// 索引聚合）分信号量 —— background 恒并发 <=1，interactive 恒有 3 条可用，
/// 首屏列表永不排在后台聚合之后。
public enum DbLane: String {
    case interactive
    case background
}

/// 连接池（对齐 Android DbPool）：每库 4 连接（interactive 3 + background 1）
/// + 分层信号量 + 世代号 + 空闲回收。
/// 超时不重试；取消作废连接；连接级失败重试 1 次（共 2 次尝试）；
/// 连接级失败置离线 60s、无网 30s；查询成功/探活成功清该库标记。
public final class MySQLPool {
    public static let POOL_PER_DB = 4
    public static let INTERACTIVE_PER_DB = 3
    public static let BACKGROUND_PER_DB = 1
    public static let IDLE_CLOSE_MS: Int64 = 600_000   // 10 分钟（严格大于回收）
    public static let DBS = ["jdb", "sht"]

    public final class Slot {
        let conn: PostgresConnection
        let gen: Int64
        var lastUsed: Int64
        init(conn: PostgresConnection, gen: Int64, lastUsed: Int64) {
            self.conn = conn
            self.gen = gen
            self.lastUsed = lastUsed
        }
    }

    public static let shared = MySQLPool()

    let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
    private let logger = Logger(label: "com.jdlv.ios.postgres")
    private let lock = NSLock()
    private var gen: Int64 = 0
    private var sems: [String: AsyncSemaphore] = [:]
    private var semsBg: [String: AsyncSemaphore] = [:]
    private var idle: [String: [Slot]] = [:]
    private var created: [String: Int] = [:]

    private let cfgLock = NSLock()
    private var _settingsProvider: (() -> MySQLPoolSettings?)?
    private var _hasNetwork: (() -> Bool)?

    /// 设置提供器（每次取当前设置；A10/R10：锁保护 —— 任意线程读写安全）
    public var settingsProvider: (() -> MySQLPoolSettings?)? {
        get { cfgLock.lock(); defer { cfgLock.unlock() }; return _settingsProvider }
        set { cfgLock.lock(); _settingsProvider = newValue; cfgLock.unlock() }
    }
    /// 无网判定注入（App 层用 NWPathMonitor；nil = 视为有网；锁保护）
    public var hasNetwork: (() -> Bool)? {
        get { cfgLock.lock(); defer { cfgLock.unlock() }; return _hasNetwork }
        set { cfgLock.lock(); _hasNetwork = newValue; cfgLock.unlock() }
    }

    init() {
        for w in MySQLPool.DBS {
            sems[w] = AsyncSemaphore(MySQLPool.INTERACTIVE_PER_DB)
            semsBg[w] = AsyncSemaphore(MySQLPool.BACKGROUND_PER_DB)
            idle[w] = []
            created[w] = 0
        }
    }

    deinit {
        // 只关闭空闲连接。禁止在这里 syncShutdownGracefully：
        // 它会强关在途命令的 channel；在途连接由 deferred close 负责（见 execQuery），
        // 进程退出前未落定的由 pinned 钉住防连接 deinit 断言。
        lock.lock()
        let all = idle.values.flatMap { $0 }
        idle = ["jdb": [], "sht": []]
        lock.unlock()
        for slot in all where !slot.conn.isClosed {
            _ = try? (slot.conn.close() as EventLoopFuture<Void>).wait()
        }
    }

    /// 在途连接钉住池：防止 future 未落定前连接 dealloc 触发连接 deinit 断言
    static let pinned = PinnedConns()

    public final class PinnedConns: @unchecked Sendable {
        private let lk = NSLock()
        private var items: [PostgresConnection] = []
        func add(_ c: PostgresConnection) {
            lk.lock(); items.append(c); lk.unlock()
        }
        func remove(_ c: PostgresConnection) {
            lk.lock(); items.removeAll { $0 === c }; lk.unlock()
        }
    }

    // MARK: 借出 / 归还 / 作废

    private func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// 借出：FIFO 空闲队列；空闲 >10min / 世代不匹配 / 校验失败 → 关闭换下一个
    private func borrow(_ which: String, _ s: MySQLPoolSettings) async throws -> Slot {
        let now = nowMs()
        while true {
            var cand: Slot? = nil
            lock.lock()
            if var q = idle[which], !q.isEmpty {
                cand = q.removeFirst()
                idle[which] = q
            }
            lock.unlock()
            guard let slot = cand else { break }
            var dead = now - slot.lastUsed > MySQLPool.IDLE_CLOSE_MS
            if !dead { dead = slot.gen != gen }
            if !dead { dead = !(await connValid(slot)) }
            if dead {
                await closeConn(slot)
                lock.lock()
                created[which] = max(0, (created[which] ?? 1) - 1)
                lock.unlock()
                continue
            }
            slot.lastUsed = now
            return slot
        }
        lock.lock()
        created[which] = (created[which] ?? 0) + 1
        let g = gen
        lock.unlock()
        let conn: PostgresConnection
        do {
            conn = try await ConnFactory.connect(which, s, on: group, logger: logger)
        } catch {
            // R9/R6：建连失败必须回滚账目（否则 created 只增不减，与信号量口径漂移）
            lock.lock()
            created[which] = max(0, (created[which] ?? 1) - 1)
            lock.unlock()
            throw error
        }
        return Slot(conn: conn, gen: g, lastUsed: nowMs())
    }

    /// isValid(2) 等价：SELECT 1 短校验（2s），异常视为失效
    /// （R9/R4：pinned 竞速 —— 超时后底层查询落定再关，杜绝在途 simpleQuery 被 close）
    private func connValid(_ slot: Slot) async -> Bool {
        guard !slot.conn.isClosed else { return false }
        do {
            _ = try await MySQLPool.raceQuery(slot.conn, "SELECT 1", timeoutSec: 2)
            return true
        } catch {
            return false
        }
    }

    private func recycle(_ which: String, _ slot: Slot) {
        lock.lock()
        if slot.gen != gen {
            lock.unlock()
            Task { await closeConn(slot) }
            lock.lock()
            created[which] = max(0, (created[which] ?? 1) - 1)
            lock.unlock()
            return
        }
        slot.lastUsed = nowMs()
        idle[which]?.append(slot)
        lock.unlock()
    }

    /// 作废连接（任何异常路径：绝不把"可能仍在用"的连接放回池）
    func closeConn(_ slot: Slot) async {
        guard !slot.conn.isClosed else { return }
        _ = try? await awaitFuture(slot.conn.close() as EventLoopFuture<Void>)
    }

    // MARK: 查询主流程

    public func query(
        which: String, sql: String, params: [SQLValue?] = [], timeoutSec: Int? = nil,
        lane: DbLane = .interactive
    ) async throws -> [Row] {
        guard let sem = (lane == .background ? semsBg[which] : sems[which]) else {
            // R9/R13：未知 which → 类型化错误（不再 fatalError）
            throw DbError(kind: .semantic, message: "未知数据源 (which=\(which))")
        }
        try SqlPolicy.guard_(which, sql)
        guard let s = settingsProvider?() else {
            throw DbError(kind: .semantic, message: "数据源未配置")
        }
        // 无网前置：不建连，快速失败
        if !(hasNetwork?() ?? true) {
            OfflineGate.mark(which, ttlMs: 30_000)
            throw NoNetworkError("无网络连接")
        }
        let ts = timeoutSec ?? s.queryTimeout
        var attempt = 0
        while true {
            attempt += 1
            // R7 P2：db.wait 按 lane 打点（>=100ms 才 mark，防日志洪水）
            let waitT0 = Perf.nowMs()
            await sem.acquire()
            let waitedMs = Perf.nowMs() - waitT0
            if waitedMs >= 100 {
                Perf.mark("db.wait.\(lane.rawValue)", "\(waitedMs)ms queue")
            }
            var slot: Slot? = nil
            do {
                slot = try await borrow(which, s)
                let rows = try await execQuery(slot!, sql, params, timeoutSec: ts)
                recycle(which, slot!)
                OfflineGate.clear(which)
                sem.release()
                return rows
            } catch {
                if let slot {
                    // 超时/取消：底层查询仍在途，连接由 execQuery 的 deferred close 关闭
                    let inflight = error is QueryTimeoutError || error is CancellationError
                    if !inflight {
                        await closeConn(slot)
                    }
                    lock.lock()
                    created[which] = max(0, (created[which] ?? 1) - 1)
                    lock.unlock()
                }
                sem.release()
                if error is CancellationError || Task.isCancelled {
                    throw CancellationError()
                }
                // T03：服务端超时/取消（SQLSTATE 57014）归一化为 QueryTimeoutError，不按连接级重试/离线
                let normalized = ErrText.normalize(error)
                if normalized is QueryTimeoutError {
                    // 语句超时不重试（Android 语义：作废连接 + 直接抛）；带 lane 名便于归因
                    throw QueryTimeoutError("查询超时 (\(ts)s, \(lane.rawValue) lane) — 可在设置里放宽查询超时")
                }
                let connLevel = ErrText.isConn(normalized)
                if !connLevel || attempt >= 2 {
                    if connLevel { OfflineGate.mark(which, ttlMs: 60_000) }
                    throw error
                }
                // 连接级异常重试 1 次（共 2 次尝试）
                try Task.checkCancellation()
            }
        }
    }

    /// 单次执行（超时 = timeoutSec 秒；超时/取消由调用方作废连接）
    private func execQuery(
        _ slot: Slot, _ sql: String, _ params: [SQLValue?], timeoutSec: Int
    ) async throws -> [Row] {
        let conn = slot.conn
        let el = conn.eventLoop
        let box = OneShot<[Row]>(on: el)
        // T02：业务 SQL 一律写 `?`；SqlPolicy.guard_ 已按原始 `?` SQL 校验过模板（在 query() 入口），
        // 这里在真正发往 PG 前按顺序改写为 $1…$n（字符串/注释/双引号标识符内的 ? 不改）。
        let rewritten: String
        switch PgPlaceholder.renumberPlaceholders(sql) {
        case .success(let s): rewritten = s
        case .failure(let e):
            throw DbError(kind: .semantic, message: e.description, errorCode: nil, sqlState: nil)
        }
        let binds: [PostgresData] = params.map { Self.toPostgresData($0) }
        let fut = conn.query(rewritten, binds)
        fut.whenComplete { r in
            switch r {
            case .success(let result): box.succeed(result.rows.map(Self.normRow))
            case .failure(let e): box.fail(ErrText.normalize(e))
            }
        }
        _ = el.scheduleTask(in: .milliseconds(Int64(timeoutSec) * 1000)) {
            box.fail(QueryTimeoutError("statement timeout \(timeoutSec)s"))
        }
        do {
            return try await withTaskCancellationHandler(operation: {
                try await awaitFuture(box.futureResult)
            }, onCancel: {
                box.fail(CancellationError())
            })
        } catch {
            // 超时/取消时查询仍在服务器端执行：连接必须在底层 future 落定后再关
            if error is QueryTimeoutError || error is CancellationError {
                MySQLPool.pinned.add(conn)
                fut.whenComplete { [conn] _ in
                    Task {
                        _ = try? await conn.close()
                        MySQLPool.pinned.remove(conn)
                    }
                }
            }
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    // MARK: ping / reset

    /// R9/R4：pinned 竞速查询（connValid / ping / 显式探活共用）。
    /// 超时/取消时连接由 pinned 在底层 future 落定后关闭 —— 与 execQuery 同口径。
    static func raceQuery(
        _ conn: PostgresConnection, _ sql: String, timeoutSec: Int
    ) async throws -> [Row] {
        let el = conn.eventLoop
        let box = OneShot<[Row]>(on: el)
        let fut = conn.simpleQuery(sql)
        fut.whenComplete { r in
            switch r {
            case .success(let rows): box.succeed(rows.map(Self.normRow))
            case .failure(let e): box.fail(ErrText.normalize(e))
            }
        }
        _ = el.scheduleTask(in: .milliseconds(Int64(timeoutSec) * 1000)) {
            box.fail(QueryTimeoutError("timeout after \(timeoutSec)s"))
        }
        do {
            return try await awaitFuture(box.futureResult)
        } catch {
            if error is QueryTimeoutError || error is CancellationError {
                MySQLPool.pinned.add(conn)
                fut.whenComplete { [conn] _ in
                    Task {
                        _ = try? await conn.close()
                        MySQLPool.pinned.remove(conn)
                    }
                }
            }
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    /// 探活：一次性短连接（不进池不占信号量）、SELECT 1、2s 超时；成功清该库离线标记
    public func ping(_ which: String) async -> Bool {
        guard hasNetwork?() ?? true else { return false }
        guard let s = settingsProvider?() else { return false }
        let conn: PostgresConnection
        do {
            conn = try await ConnFactory.connect(which, s, on: group, logger: logger)
        } catch {
            return false
        }
        do {
            _ = try await MySQLPool.raceQuery(conn, "SELECT 1", timeoutSec: 2)
            OfflineGate.clear(which)
            _ = try? await awaitFuture(conn.close() as EventLoopFuture<Void>)   // 正常路径立即关
            return true
        } catch {
            // 超时/取消：raceQuery 已 pin 并在落定后关；其它错误：立即关
            if !(error is QueryTimeoutError) && !(error is CancellationError) {
                _ = try? await awaitFuture(conn.close() as EventLoopFuture<Void>)
            }
            return false
        }
    }

    // MARK: 显式设置探活（A4/R4：测试连接用草稿直连，不改全局 provider / 不进池）

    /// 显式设置探活结果：真实版本号（SELECT version()）
    public struct PingInfo {
        public var version: String?
        public init(version: String?) { self.version = version }
    }

    /// 按【显式 settings】探活指定库：一次性短连接（不进池不占信号量）、
    /// SELECT VERSION() 取真实版本、2s 超时；成功时清该库离线标记。
    /// 与 ping(which:)（全局 provider）并存：设置页「测试连接」传草稿，运行链路不受影响。
    public func ping(
        which: String, settings: MySQLPoolSettings
    ) async -> Result<PingInfo, Error> {
        guard hasNetwork?() ?? true else {
            return .failure(NoNetworkError("无网络连接"))
        }
        let conn: PostgresConnection
        do {
            conn = try await ConnFactory.connect(which, settings, on: group, logger: logger)
        } catch {
            return .failure(error)
        }
        do {
            let rows = try await MySQLPool.raceQuery(conn, "SELECT VERSION()", timeoutSec: 2)
            OfflineGate.clear(which)
            let version = rows.first?.s("version") ?? rows.first?.s("VERSION()") ?? ""
            _ = try? await awaitFuture(conn.close() as EventLoopFuture<Void>)   // 正常路径立即关
            return .success(PingInfo(version: version.isEmpty ? nil : version))
        } catch {
            if !(error is QueryTimeoutError) && !(error is CancellationError) {
                _ = try? await awaitFuture(conn.close() as EventLoopFuture<Void>)
            }
            return .failure(error)
        }
    }

    /// 全部连接作废（数据源/代理/超时变更）：gen++ + 空闲清空 + 清全部离线标记
    public func resetAll() {
        lock.lock()
        gen += 1
        let all = idle
        idle = ["jdb": [], "sht": []]
        created = ["jdb": 0, "sht": 0]
        lock.unlock()
        for (_, slots) in all {
            for slot in slots {
                Task { await closeConn(slot) }
            }
        }
        OfflineGate.clear()
    }

    // MARK: - PostgreSQL 值转换（对齐 DbPool.norm）

    /// SQLValue → PostgresData（T02 类型映射）：
    /// - .null / nil → NULL（.null，无 value）
    /// - .int(Int64) → int8/bigint 二进制（8 字节大端；PG 不做 text→bigint 隐式转换，句柄/计数必须走这里）
    /// - .double → float8 二进制；.string → text UTF8；.bool → bool 1 字节；.data → bytea 原始字节
    /// postgres-nio 绑定时会在 Parse 里声明参数 OID，并在 Bind 里用二进制格式发送每个值。
    static func toPostgresData(_ v: SQLValue?) -> PostgresData {
        switch v {
        case nil, .some(.null):
            return PostgresData.null
        case .some(.int(let i)):
            return PostgresData(int64: i)
        case .some(.double(let d)):
            return PostgresData(double: d)
        case .some(.string(let s)):
            return PostgresData(string: s)
        case .some(.bool(let b)):
            return PostgresData(bool: b)
        case .some(.data(let d)):
            return PostgresData(bytes: [UInt8](d))
        }
    }

    /// 行规范化（列名用 label；同名列后写覆盖 —— Android LinkedHashMap 语义，
    /// row.column() 只返回首个匹配，必须按位置取值；A10/R10：列序写入 orderedKeys）
    static func normRow(_ row: PostgresRow) -> Row {
        normCells(row.map { $0 })
    }

    /// 纯函数：按结果列序把 PostgresCell 规范化为 Row（保持列序与同名列覆盖语义）。
    static func normCells(_ cells: [PostgresCell]) -> Row {
        var map: [String: SQLValue] = [:]
        var ordered: [String] = []
        for cell in cells {
            map[cell.columnName] = normCell(cell)
            ordered.append(cell.columnName)
        }
        return Row(map: map, orderedKeys: ordered)
    }

    /// 单元格规范化（T02：按 PostgresDataType 映射到 SQLValue；不做字符串→数字的猜测）。
    /// - NULL → .null
    /// - int2/int4/int8/oid（以及 xid/cid 这类 4 字节事务 ID）→ .int(Int64)
    /// - float4/float8 → .double
    /// - text/varchar/bpchar/name → .string（name 是标识符文本，绝不能当整数）
    /// - bytea → .data（原始字节；不再当 UTF8 文本）
    /// - bool → .bool
    /// - numeric → .string（PG numeric 是任意精度十进制；不转 Double 以免丢精度，需要数值时上层再解析）
    /// - money / date / time / timestamp / uuid / json / 用户自定义枚举等 → .string（PostgresData 的文本表示；json/jsonb 二进制按 UTF8 原始字节兜底）
    /// 无法解码的二进制内容降级为 .string（空串），绝不崩溃。
    static func normCell(_ cell: PostgresCell) -> SQLValue {
        guard let bytes = cell.bytes else { return .null }
        let data = PostgresData(type: cell.dataType, typeModifier: nil, formatCode: cell.format, value: bytes)
        switch cell.dataType {
        case .null:
            return .null
        case .bool:
            if let b = data.bool { return .bool(b) }
            return .string(data.string ?? "")
        case .int2, .int4, .int8, .oid:
            if let i = data.int64 { return .int(i) }
            return .string(data.string ?? "")
        case .xid, .cid:
            // xid/cid：二进制 4 字节无符号整数（PostgresData 的 int64 访问器不覆盖这两类）
            var buf = bytes
            if cell.format == .binary, let u = buf.readInteger(endianness: .big, as: UInt32.self) {
                return .int(Int64(u))
            }
            if let i = data.int64 { return .int(i) }
            return .string(data.string ?? "")
        case .float4, .float8:
            if let d = data.double { return .double(d) }
            return .string(data.string ?? "")
        case .numeric:
            // 显式按字符串保留十进制（PostgresData.string 对 binary numeric 返回校验后的十进制文本）
            if let s = data.string { return .string(s) }
            return .string(String(decoding: bytes.readableBytesView, as: UTF8.self))
        case .text, .varchar, .bpchar, .name:
            if let s = data.string { return .string(s) }
            return .string(String(decoding: bytes.readableBytesView, as: UTF8.self))
        case .char:
            // 内部单字节 "char" 类型
            return .string(String(decoding: bytes.readableBytesView, as: UTF8.self))
        case .bytea:
            if let raw = data.bytes { return .data(Data(raw)) }
            return .data(Data())
        case .money:
            // money 二进制为 Int64（分）；PostgresData.string 转十进制定点文本，避免 Double 丢精度
            if let s = data.string { return .string(s) }
            return .string(String(decoding: bytes.readableBytesView, as: UTF8.self))
        default:
            if let s = data.string { return .string(s) }
            // json/jsonb 等库未提供文本表示的二进制类型：按 UTF8 原文兜底
            return .string(String(decoding: bytes.readableBytesView, as: UTF8.self))
        }
    }
}

// MARK: - Db 兼容门面类型别名（保持 MySQLPoolSettings/MySQLPool 旧名引用可用）
public typealias PostgresPoolSettings = MySQLPoolSettings
public typealias PostgresPool = MySQLPool
