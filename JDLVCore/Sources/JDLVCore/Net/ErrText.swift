import Foundation
import PostgresNIO

/// 异常分类与用户文案（PG 版，PG-iOS-2026-12-28 T03）。
///
/// 依据 PostgreSQL 错误码（SQLSTATE，见 postgres-nio `PSQLError.serverInfo[.sqlState]`）：
/// - `57014` query_canceled → `QueryTimeoutError` / 超时文案（不是连接中断，不触发本地回退）
/// - `08xxx` connection exception → 连接中断/不可达（连接级）
/// - `28P01` / `28000` invalid_authorization_specification / invalid_authorization → 账号或密码错误
/// - `3D000` invalid_catalog_name → 数据库不存在
/// - `42P01` undefined_table → 表不存在
/// - `42703` undefined_column → 列不存在
/// - `42601` syntax_error → SQL 语法错误（内部错误）
/// - 其余保留错误摘要；不称本地缓存。
///
/// 说明：只读事务拒绝写入（`25006` read_only_sql_transaction）不属于连接级，也不属于上述
/// 结构类错误，走"其余摘要"分支（用户看到数据库错误 25006：…）；不做本地回退。
public enum ErrText {

    // MARK: - SQLSTATE 常量

    public static let SQLSTATE_QUERY_CANCELED = "57014"
    public static let SQLSTATE_READ_ONLY_TRANSACTION = "25006"

    /// 从错误对象提取 PG SQLSTATE（仅 PSQLError / DbError 带 sqlState）。
    public static func sqlState(of e: Error) -> String? {
        if let pg = e as? PSQLError {
            return pg.serverInfo?[.sqlState]
        }
        if let db = e as? DbError {
            return db.sqlState
        }
        return nil
    }

    /// 服务端错误消息摘要（PSQLError.serverInfo[.message] 或 DbError.message）。
    static func serverMessage(_ e: Error) -> String? {
        if let pg = e as? PSQLError {
            if let m = pg.serverInfo?[.message], !m.isEmpty { return m }
        }
        if let db = e as? DbError, !db.message.isEmpty { return db.message }
        return nil
    }

    /// PSQLError 的 SQLSTATE 是否表示「语句超时/取消」（57014）。
    public static func isQueryCanceled(_ e: Error) -> Bool {
        sqlState(of: e) == SQLSTATE_QUERY_CANCELED
    }

    // MARK: - 归一化：把 SQLSTATE 57014 转成 QueryTimeoutError

    /// 把服务端超时/取消（SQLSTATE 57014）归一化为 `QueryTimeoutError`，其余错误原样返回。
    /// 供查询执行层使用：命中 57014 时按超时分支处理（不重试为连接级、不标连接离线、文案走超时提示）。
    public static func normalize(_ e: Error) -> Error {
        if let t = e as? QueryTimeoutError { return t }
        if isQueryCanceled(e) {
            let msg = serverMessage(e) ?? "canceling statement due to statement timeout"
            return QueryTimeoutError("查询超时（服务端取消：\(String(msg.prefix(80)))）")
        }
        return e
    }

    // MARK: - 用户文案

    public static func of(_ e: Error) -> String {
        if let n = e as? NoNetworkError {
            return n.message.isBlank ? "无网络连接" : n.message
        }
        if let t = e as? QueryTimeoutError {
            return t.message.isBlank ? "查询超时（可在 设置 → 数据源 放宽查询超时）" : t.message
        }
        if e is SqlPolicy.SqlPolicyViolation {
            return "SQL 未登记被拒绝（内部错误，已记录日志）"
        }
        if let s = e as? SemanticUnavailableError {
            return s.message.isBlank ? "语义模型未导入" : s.message
        }
        if let st = sqlState(of: e) {
            switch st {
            case SQLSTATE_QUERY_CANCELED:
                // 不经 normalize 直接传进来的 PSQLError：同样走超时文案
                let m = serverMessage(e) ?? "statement canceled"
                return "查询超时（服务端取消：\(String(m.prefix(80)))）"
            case "28P01", "28000":
                return "账号或密码错误（设置 → 数据源）"
            case "3D000":
                return "库名不存在（设置 → 数据源）"
            case "42P01":
                return "表不存在（远程库未同步该数据）"
            case "42703":
                return "未知列（远程库结构与本版本不一致）"
            case "42601":
                return "SQL 语法错误（内部错误，已记录日志）"
            default:
                if st.hasPrefix("08") {
                    return "与数据库通信中断（\(st)）：\(short(e))"
                }
                // 其余 SQLSTATE：保留错误摘要（不称本地缓存）
                return "数据库错误 \(st)：\(shortServer(e))"
            }
        }
        // DbError 无 sqlState：按 kind 兜底
        if let db = e as? DbError {
            if db.kind == .timeout { return "查询超时（可在 设置 → 数据源 放宽查询超时）" }
            if db.kind == .noNetwork { return "无网络连接" }
            if db.kind == .connection {
                return "与数据库通信中断：\(short(e))"
            }
            return "数据库错误：\(short(e))"
        }
        if isConn(e) {
            return "与数据库通信中断：\(short(e))"
        }
        return "查询失败：\(short(e))"
    }

    public static func short(_ e: Error) -> String {
        let name = String(describing: type(of: e))
        let msg = String(String(describing: e).prefix(80))
        var s = "\(name): \(msg)"
        while s.hasSuffix(":") || s.hasSuffix(" ") { s.removeLast() }
        return s
    }

    /// 服务端消息摘要优先（避免把 PSQLError 全结构/密码等无关内容带入 UI 文案）
    static func shortServer(_ e: Error) -> String {
        if let m = serverMessage(e) {
            var s = String(m.prefix(80))
            while s.hasSuffix(":") || s.hasSuffix(" ") { s.removeLast() }
            return s
        }
        return short(e)
    }

    // MARK: - 连接级判定（"只有连接级才说不可达"）

    /// 判断错误是否属于「连接级」（可重试一次、可标离线）。SQLSTATE `08xxx` 才算服务端连接异常；
    /// `57014`（超时/取消）明确不是连接级；`28P01`/`3D000` 等配置/语义错误也不是。
    public static func isConn(_ e: Error) -> Bool {
        if e is QueryTimeoutError { return false }
        if e is NoNetworkError { return false }
        if e is CancellationError { return false }
        if e is SqlPolicy.SqlPolicyViolation { return false }
        if e is SemanticUnavailableError { return false }
        if let db = e as? DbError {
            if db.kind == .timeout || db.kind == .noNetwork { return false }
            if let st = db.sqlState {
                if st == SQLSTATE_QUERY_CANCELED { return false }
                if st.hasPrefix("08") { return true }
                // 28P01/28000/3D000/42xxx/23xxx/22xxx 等明确非连接类
                if st.hasPrefix("28") || st == "3D000" || st.hasPrefix("42") || st.hasPrefix("22") ||
                    st.hasPrefix("23") || st == SQLSTATE_READ_ONLY_TRANSACTION { return false }
            }
            if db.errorCode == nil && db.kind == .semantic { return false }
            return db.kind == .connection
        }
        if let pg = e as? PSQLError {
            if let st = pg.serverInfo?[.sqlState] {
                if st == SQLSTATE_QUERY_CANCELED { return false }
                if st.hasPrefix("08") { return true }
                // 服务端已给出 SQLSTATE 的非 08 类错误属于语义/权限/结构级，不是连接中断
                return false
            }
            // 无 serverInfo：区分连接层错误（网络/握手/连接已关）与语句编码/取消类错误
            // 无 serverInfo：按 postgres-nio 的 PSQLError.Code 判定（版本 1.29.0 仅有下列静态成员）
            let connCodes: [PSQLError.Code] = [
                .connectionError, .clientClosedConnection, .serverClosedConnection,
                .uncleanShutdown, .sslUnsupported, .failedToAddSSLHandler,
                .receivedUnencryptedDataAfterSSLRequest, .poolClosed,
            ]
            if connCodes.contains(pg.code) { return true }
            // queryCancelled / tooManyParameters / 协议解码类等不是连接级
            return false
        }
        let typeName = String(describing: type(of: e))
        if CONN_TYPE_MARKERS.contains(where: { typeName.contains($0) }) { return true }
        return false
    }

    /// NIO 网络错误类名标记（仅对非 PG 原生错误做兜底；PG 错误已由 SQLSTATE 判定）
    static let CONN_TYPE_MARKERS = [
        "NIOConnectionError", "ChannelError", "NIOSSLError",
        "ConnectionReset", "BrokenPipe", "UnknownHost", "GetaddrinfoError",
    ]
}

extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}
