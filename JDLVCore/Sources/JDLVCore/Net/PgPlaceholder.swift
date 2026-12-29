import Foundation

/// PostgreSQL 占位符重写（纯函数）：把业务 SQL 里的 `?` 按出现顺序改写为 `$1`…`$n`。
///
/// 规则（PG-iOS-2026-12-28 T02）：
/// - 只在「代码区」改写；以下区域原样保留，其中的 `?` 不参与编号：
///   * 单引号字符串 `'...'`（`''` 表示转义的单引号；`E'...'` 额外支持反斜杠转义）
///   * 双引号标识符 `"..."`（`""` 表示转义的引号）
///   * 行注释 `-- ...`（到换行结束）
///   * 块注释 `/* ... */`（支持 PostgreSQL 的嵌套块注释）
/// - 已有 `$n` / dollar-quote 策略：字符串、双引号标识符、注释里的 `$n` 是字面量，**原样保留**；
///   代码区任何 `$` 一律报错（不支持手写 $1 占位或 `$$` dollar-quote，禁止与 `?` 混用）。
/// - 未闭合的字符串 / 标识符 / 块注释 → 报错（不静默放过，避免把注释内的 `?` 误编号）。
/// - 不使用正则全局替换：逐字符状态机扫描，`?` 的编号严格按扫描顺序递增。
public enum PgPlaceholderError: Error, Equatable, CustomStringConvertible {
    /// 单引号字符串未闭合（index 为起始引号的字符偏移，从 0 起）
    case unterminatedSingleQuotedString(Int)
    /// 双引号标识符未闭合
    case unterminatedDoubleQuotedIdentifier(Int)
    /// 块注释未闭合
    case unterminatedBlockComment(Int)
    /// 代码区出现 `$`（手写 $n 占位或 dollar-quote），与 `?` 混用不受支持
    case unsupportedDollarSyntax(Int)

    public var description: String {
        switch self {
        case .unterminatedSingleQuotedString(let i):
            return "SQL 占位符重写失败：单引号字符串未闭合（偏移 \(i)）"
        case .unterminatedDoubleQuotedIdentifier(let i):
            return "SQL 占位符重写失败：双引号标识符未闭合（偏移 \(i)）"
        case .unterminatedBlockComment(let i):
            return "SQL 占位符重写失败：块注释未闭合（偏移 \(i)）"
        case .unsupportedDollarSyntax(let i):
            return "SQL 占位符重写失败：不支持手写 $n 或 dollar-quote，请统一使用 ?（偏移 \(i)）"
        }
    }
}

public enum PgPlaceholder {

    /// 把 `?` 顺序改写为 `$1`…`$n`。失败时返回具体原因（不返回部分改写结果）。
    public static func renumberPlaceholders(_ sql: String) -> Result<String, PgPlaceholderError> {
        let chars = Array(sql)
        let n = chars.count
        var out = String()
        out.reserveCapacity(n + 8)
        var i = 0
        var param = 0

        /// 判断位置 idx 的 `E`/`e` 是否是紧贴引号的转义字符串前缀（且不是标识符的一部分）。
        func isEscapeStringPrefix(_ idx: Int) -> Bool {
            guard idx > 0 else { return false }
            let p = chars[idx - 1]
            guard p == "E" || p == "e" else { return false }
            if idx >= 2 {
                let pp = chars[idx - 2]
                if pp.isLetter || pp.isNumber || pp == "_" || pp == "$" { return false }
            }
            return true
        }

        while i < n {
            let c = chars[i]

            // 行注释 -- ...（到换行；换行本身照常输出）
            if c == "-", i + 1 < n, chars[i + 1] == "-" {
                out.append(c); out.append(chars[i + 1])
                i += 2
                while i < n, chars[i] != "\n" {
                    out.append(chars[i])
                    i += 1
                }
                continue
            }

            // 块注释 /* ... */（支持嵌套；其中的 ? 一律不改写）
            if c == "/", i + 1 < n, chars[i + 1] == "*" {
                let start = i
                out.append("/"); out.append("*")
                i += 2
                var depth = 1
                while i < n, depth > 0 {
                    if chars[i] == "/", i + 1 < n, chars[i + 1] == "*" {
                        depth += 1
                        out.append("/"); out.append("*")
                        i += 2
                    } else if chars[i] == "*", i + 1 < n, chars[i + 1] == "/" {
                        depth -= 1
                        out.append("*"); out.append("/")
                        i += 2
                    } else {
                        out.append(chars[i])
                        i += 1
                    }
                }
                if depth > 0 { return .failure(.unterminatedBlockComment(start)) }
                continue
            }

            // 单引号字符串（'' 转义；E'...' 时反斜杠转义下一个字符）
            if c == "'" {
                let start = i
                let escaped = isEscapeStringPrefix(i)
                out.append(c)
                i += 1
                var closed = false
                while i < n {
                    let ch = chars[i]
                    if escaped && ch == "\\" {
                        // 反斜杠转义：原样带上下一个字符
                        out.append(ch)
                        i += 1
                        if i < n { out.append(chars[i]); i += 1 }
                        continue
                    }
                    if ch == "'" {
                        if i + 1 < n, chars[i + 1] == "'" {
                            out.append("''")
                            i += 2
                            continue
                        }
                        out.append("'")
                        i += 1
                        closed = true
                        break
                    }
                    out.append(ch)
                    i += 1
                }
                if !closed { return .failure(.unterminatedSingleQuotedString(start)) }
                continue
            }

            // 双引号标识符（"" 转义）
            if c == "\"" {
                let start = i
                out.append(c)
                i += 1
                var closed = false
                while i < n {
                    let ch = chars[i]
                    if ch == "\"" {
                        if i + 1 < n, chars[i + 1] == "\"" {
                            out.append("\"\"")
                            i += 2
                            continue
                        }
                        out.append("\"")
                        i += 1
                        closed = true
                        break
                    }
                    out.append(ch)
                    i += 1
                }
                if !closed { return .failure(.unterminatedDoubleQuotedIdentifier(start)) }
                continue
            }

            // 代码区的 $：手写 $n / dollar-quote 均不支持（明确报错，禁止混用）
            if c == "$" {
                return .failure(.unsupportedDollarSyntax(i))
            }

            // 占位符
            if c == "?" {
                param += 1
                out.append("$")
                out.append(String(param))
                i += 1
                continue
            }

            out.append(c)
            i += 1
        }
        return .success(out)
    }
}

/// 顶层便捷入口（与 `PgPlaceholder.renumberPlaceholders` 等价）。
public func renumberPlaceholders(_ sql: String) -> Result<String, PgPlaceholderError> {
    PgPlaceholder.renumberPlaceholders(sql)
}
