import Foundation
import PostgresNIO

/// 异常分类与用户文案（对齐 Android ErrText.kt）。
/// 只有 isConn 判定为"连接级"的异常才允许出现"不可达"字样。
/// T01：仅做 PostgreSQL 编译所需的最小适配；SQLSTATE 分类和文案映射在 T03 完整实现。
public enum ErrText {

    /// 有明确语义的 MySQL 错误码（历史常量，T03 改为 PG SQLSTATE 语义）
    static let SEMANTIC_CODES: Set<Int> = [1044, 1045, 1049, 1146, 1054, 1064]

    /// 消息兜底标记（连接失败类）
    static let MSG_MARKERS = [
        "Communications link failure", "Unable to connect",
        "Connection refused", "Unknown database", "UnknownHost",
        "Connection reset", "Broken pipe",
    ]

    /// 连接级异常的类名标记（Swift 侧：NIO 网络错误类型名）
    static let CONN_TYPE_MARKERS = [
        "NIOConnectionError", "ChannelError", "NIOSSLError",
        "ConnectionReset", "BrokenPipe", "UnknownHost", "GetaddrinfoError",
    ]

    public static func of(_ e: Error) -> String {
        if let n = e as? NoNetworkError {
            return n.message.isBlank ? "无网络连接 — 正在显示本地缓存" : n.message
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
        if isConn(e) {
            return "远程库不可达：\(short(e))"
        }
        if let db = e as? DbError {
            return sqlMsg(db.errorCode, db.sqlState, db.message)
        }
        if let pg = e as? PSQLError {
            if let st = pg.serverInfo?[.sqlState] {
                return "数据库错误 \(st)：\(String((pg.serverInfo?[.message] ?? "").prefix(60)))"
            }
            return "查询失败：\(short(e))"
        }
        return "查询失败：\(short(e))"
    }

    public static func short(_ e: Error) -> String {
        let name = String(describing: type(of: e))
        let msg = String(String(describing: e).prefix(60))
        var s = "\(name): \(msg)"
        while s.hasSuffix(":") || s.hasSuffix(" ") { s.removeLast() }
        return s
    }

    static func sqlMsg(_ errorCode: Int?, _ sqlState: String?, _ message: String) -> String {
        if let st = sqlState, st.hasPrefix("08") { return "与数据库通信中断" }
        switch errorCode {
        case 1045, 1044: return "账号或密码错误（设置 → 数据源）"
        case 1049: return "库名不存在（设置 → 数据源）"
        case 1146: return "表不存在（远程库未同步该数据）"
        case 1054: return "未知列（远程库结构与本版本不一致）"
        case 1064: return "SQL 语法错误（内部错误，已记录日志）"
        default:
            let m = String(message.prefix(60))
            return "数据库错误 \(errorCode ?? -1)：\(m)"
        }
    }

    /// "只有连接级才说不可达"
    public static func isConn(_ e: Error) -> Bool {
        if e is QueryTimeoutError { return false }
        if e is NoNetworkError { return false }
        if e is CancellationError { return false }
        if e is SqlPolicy.SqlPolicyViolation { return false }
        if let db = e as? DbError {
            if let st = db.sqlState, st.hasPrefix("08") { return true }
            if let code = db.errorCode, SEMANTIC_CODES.contains(code) { return false }
            return db.kind == .connection || hasMarker(db.message)
        }
        if let pg = e as? PSQLError {
            if let st = pg.serverInfo?[.sqlState], st.hasPrefix("08") { return true }
            // 其余 SQLSTATE 分类留待 T03；这里仅把明确的连接层错误码视为连接级
            let connCodes: [PSQLError.Code] = [
                .connectionError, .clientClosedConnection, .serverClosedConnection,
                .uncleanShutdown, .sslUnsupported, .failedToAddSSLHandler,
                .receivedUnencryptedDataAfterSSLRequest, .poolClosed,
            ]
            if connCodes.contains(pg.code) { return true }
            return hasMarker("\(pg)")
        }
        let typeName = String(describing: type(of: e))
        if CONN_TYPE_MARKERS.contains(where: { typeName.contains($0) }) { return true }
        return hasMarker(String(describing: e))
    }

    static func hasMarker(_ msg: String) -> Bool {
        MSG_MARKERS.contains { msg.range(of: $0, options: .caseInsensitive) != nil }
    }
}

extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}
