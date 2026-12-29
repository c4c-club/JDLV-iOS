import XCTest
import PostgresNIO
import NIOCore
import Foundation
@testable import JDLVCore

// T02 纯函数单测：占位符重写 / SQLValue <-> PostgresData 绑定与解码 / bigint 参数解析。
// 不依赖数据库或网络；PostgresCell 用公开构造器手工拼二进制负载。
final class PgPlaceholderTests: XCTestCase {

    private func ok(_ sql: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        switch PgPlaceholder.renumberPlaceholders(sql) {
        case .success(let s): return s
        case .failure(let e):
            XCTFail("预期成功，实际失败: \(e)", file: file, line: line)
            return ""
        }
    }

    private func fail(_ sql: String, file: StaticString = #filePath, line: UInt = #line) -> PgPlaceholderError? {
        switch PgPlaceholder.renumberPlaceholders(sql) {
        case .success(let s):
            XCTFail("预期失败，实际成功: \(s)", file: file, line: line)
            return nil
        case .failure(let e): return e
        }
    }

    func testSequentialNumberingOrdinaryPositions() {
        XCTAssertEqual(
            ok("SELECT id FROM movies WHERE id = ? AND year = ?"),
            "SELECT id FROM movies WHERE id = $1 AND year = $2")
        XCTAssertEqual(
            ok("SELECT * FROM t WHERE tid = ?"),
            "SELECT * FROM t WHERE tid = $1")
        // 顶层便捷函数等价
        if case .success(let s) = renumberPlaceholders("SELECT ? , ?") {
            XCTAssertEqual(s, "SELECT $1 , $2")
        } else { XCTFail("顶层入口应成功") }
    }

    func testNoPlaceholderUnchanged() {
        let sql = "SELECT 1 FROM threads LIMIT 20"
        XCTAssertEqual(ok(sql), sql)
        XCTAssertEqual(ok(""), "")
    }

    func testQuestionInsideSingleQuotesUnchanged() {
        XCTAssertEqual(
            ok("SELECT '?' AS q, a FROM t WHERE a = ?"),
            "SELECT '?' AS q, a FROM t WHERE a = $1")
        // 带问号的 LIKE 模式与多个字符串字面量
        XCTAssertEqual(
            ok("SELECT * FROM t WHERE title LIKE '%?%' AND a = ? AND b = 'x?y' AND c = ?"),
            "SELECT * FROM t WHERE title LIKE '%?%' AND a = $1 AND b = 'x?y' AND c = $2")
    }

    func testEscapedSingleQuoteInsideString() {
        // '' 是字符串内的转义单引号，字符串不结束；后面的 ? 仍是字面量
        XCTAssertEqual(
            ok("SELECT 'it''s ? still string' AS s, a = ?"),
            "SELECT 'it''s ? still string' AS s, a = $1")
        // 紧随字符串后的 ? 是占位符
        XCTAssertEqual(ok("SELECT 'x''?' || ?"), "SELECT 'x''?' || $1")
    }

    func testEscapeStringPrefixBackslash() {
        // E'...' 反斜杠转义引号：\' 不结束字符串，其后的 ? 仍是字面量
        XCTAssertEqual(
            ok("SELECT E'it\\'s ?' AS s, a = ?"),
            "SELECT E'it\\'s ?' AS s, a = $1")
    }

    func testQuestionInsideDoubleQuotedIdentifierUnchanged() {
        XCTAssertEqual(
            ok("SELECT \"col?name\" FROM t WHERE a = ?"),
            "SELECT \"col?name\" FROM t WHERE a = $1")
        // "" 转义标识符内的引号
        XCTAssertEqual(
            ok("SELECT \"a\"\"?b\" FROM t WHERE c = ?"),
            "SELECT \"a\"\"?b\" FROM t WHERE c = $1")
    }

    func testQuestionInsideLineCommentUnchanged() {
        let sql = "SELECT a = ? -- comment ? and 'unterminated\nAND b = ?"
        XCTAssertEqual(ok(sql), "SELECT a = $1 -- comment ? and 'unterminated\nAND b = $2")
    }

    func testQuestionInsideBlockCommentUnchanged() {
        XCTAssertEqual(
            ok("SELECT /* ? 'x */ a = ?"),
            "SELECT /* ? 'x */ a = $1")
        // PostgreSQL 嵌套块注释：只到匹配的 */ 才结束
        XCTAssertEqual(
            ok("SELECT /* outer /* inner ? */ still comment ? */ a = ?"),
            "SELECT /* outer /* inner ? */ still comment ? */ a = $1")
    }

    func testDynamicInListNumbering() {
        let sql = "SELECT id FROM movies WHERE id IN (?, ?, ?) ORDER BY release_date DESC"
        XCTAssertEqual(ok(sql), "SELECT id FROM movies WHERE id IN ($1, $2, $3) ORDER BY release_date DESC")
        // 100 个占位：$10 起多位数编号不冲突
        let placeholders = Array(repeating: "?", count: 100).joined(separator: ",")
        let out = ok("SELECT id FROM t WHERE x IN (\(placeholders))")
        let expected = "SELECT id FROM t WHERE x IN (" + (1...100).map { "$" + String($0) }.joined(separator: ",") + ")"
        XCTAssertEqual(out, expected)
    }

    func testDollarInStringsAndCommentsPreserved() {
        // 字符串字面量/注释里的既有 $n 原样保留，不参与编号、不报错
        XCTAssertEqual(
            ok("SELECT '$1 ?' AS s, a = ? -- $2 ?\n/* $3 ? */ AND b = ?"),
            "SELECT '$1 ?' AS s, a = $1 -- $2 ?\n/* $3 ? */ AND b = $2")
        XCTAssertEqual(
            ok("SELECT \"$1?\" FROM t WHERE a = ?"),
            "SELECT \"$1?\" FROM t WHERE a = $1")
    }

    func testDollarOutsideLiteralsRejected() {
        // 代码区手写 $1 与 ? 混用不受支持：明确报错，不静默产生错号
        XCTAssertEqual(fail("SELECT a FROM t WHERE x = $1 AND y = ?"), .unsupportedDollarSyntax(26))
        XCTAssertEqual(fail("SELECT a FROM t WHERE x = ? AND y = $1"), .unsupportedDollarSyntax(36))
        // dollar-quote 同样拒绝
        XCTAssertNotNil(fail("SELECT $$ ? $$, a = ?"))
        XCTAssertNotNil(fail("SELECT $tag$ ? $tag$, a = ?"))
    }

    func testUnterminatedConstructsFail() {
        XCTAssertEqual(fail("SELECT 'unterminated ?"), .unterminatedSingleQuotedString(7))
        XCTAssertEqual(fail("SELECT \"unterminated ?"), .unterminatedDoubleQuotedIdentifier(7))
        XCTAssertEqual(fail("SELECT /* unterminated ?"), .unterminatedBlockComment(7))
        XCTAssertEqual(fail("SELECT /* outer /* inner */ ?"), .unterminatedBlockComment(7))
        // 转义字符串以反斜杠结尾（没有闭合引号）也报错
        XCTAssertEqual(fail("SELECT E'abc\\'"), .unterminatedSingleQuotedString(8))
    }

    func testCodeAreaDollarRejectedEvenWithoutDigits() {
        // $ 在代码区即使后面不是数字也拒绝（dollar-quote 的 $ 同理）
        if case .failure(.unsupportedDollarSyntax(let i)) = PgPlaceholder.renumberPlaceholders("SELECT $foo, ?") {
            XCTAssertEqual(i, 7)
        } else { XCTFail("代码区 $ 必须报错") }
    }
}
