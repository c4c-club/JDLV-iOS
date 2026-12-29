import Foundation

/// T06：PostgreSQL LIKE/ILIKE 通配符转义（默认反斜杠为转义字符，SQL 内不写 ESCAPE 子句）。
/// - 用户输入中的 \、%、_ 分别转成 \\、\%、\_，避免被当作通配符。
/// - SQL 仍使用 %（包含）或尾随 %（前缀），转义后的字面 %/_ 不会扩大匹配范围。
public enum PgLike {
    /// 转义 LIKE/ILIKE 模式里的特殊字符（保留普通字符）。
    public static func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count + 8)
        for ch in s {
            switch ch {
            case "\\": out += "\\\\"
            case "%": out += "\\%"
            case "_": out += "\\_"
            default: out.append(ch)
            }
        }
        return out
    }

    /// 模糊包含模式：%<escaped>%
    public static func contains(_ s: String) -> String { "%\(escape(s))%" }

    /// 前缀模式：<escaped>%
    public static func prefix(_ s: String) -> String { "\(escape(s))%" }
}
