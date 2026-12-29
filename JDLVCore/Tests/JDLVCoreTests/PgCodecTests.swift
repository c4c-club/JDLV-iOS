import XCTest
import PostgresNIO
import NIOCore
import Foundation
@testable import JDLVCore

// T02 纯函数单测：SQLValue → PostgresData 绑定类型；PostgresCell → SQLValue 解码（按列类型）；Row 列序；bigint/year 解析。
final class PgCodecTests: XCTestCase {

    // MARK: - 绑定方向

    func testToPostgresDataNull() {
        for v in [nil, SQLValue?.some(.null)] {
            let d = MySQLPool.toPostgresData(v)
            XCTAssertEqual(d.type, .null)
            XCTAssertNil(d.value)
        }
    }

    func testToPostgresDataIntIsBigintBinary() {
        let d = MySQLPool.toPostgresData(.int(9_007_199_254_740_993))
        XCTAssertEqual(d.type, .int8)
        XCTAssertEqual(d.formatCode, .binary)
        XCTAssertEqual(d.int64, 9_007_199_254_740_993)
        XCTAssertEqual(d.value?.readableBytes, 8)
        // 负数/Int64.min/0
        XCTAssertEqual(MySQLPool.toPostgresData(.int(-42)).int64, -42)
        XCTAssertEqual(MySQLPool.toPostgresData(.int(Int64.min)).int64, Int64.min)
        XCTAssertEqual(MySQLPool.toPostgresData(.int(0)).int64, 0)
    }

    func testToPostgresDataDouble() {
        let d = MySQLPool.toPostgresData(.double(3.5))
        XCTAssertEqual(d.type, .float8)
        XCTAssertEqual(d.formatCode, .binary)
        XCTAssertEqual(d.double, 3.5)
        XCTAssertEqual(d.value?.readableBytes, 8)
    }

    func testToPostgresDataStringBoolData() {
        let s = MySQLPool.toPostgresData(.string("JDLV-007 日本語"))
        XCTAssertEqual(s.type, .text)
        XCTAssertEqual(s.formatCode, .binary)
        XCTAssertEqual(s.string, "JDLV-007 日本語")

        let b1 = MySQLPool.toPostgresData(.bool(true))
        let b0 = MySQLPool.toPostgresData(.bool(false))
        XCTAssertEqual(b1.type, .bool)
        XCTAssertEqual(b1.bool, true)
        XCTAssertEqual(b0.bool, false)

        let raw = Data([0x00, 0xFF, 0x80, 0x41])
        let d = MySQLPool.toPostgresData(.data(raw))
        XCTAssertEqual(d.type, .bytea)
        XCTAssertEqual(d.formatCode, .binary)
        XCTAssertEqual(d.bytes, [0x00, 0xFF, 0x80, 0x41])
    }

    // MARK: - 解码方向

    private func decode(_ bytes: ByteBuffer?, _ type: PostgresDataType, format: PostgresFormat = .binary, name: String = "c") -> SQLValue {
        MySQLPool.normCell(PostgresCell(bytes: bytes, dataType: type, format: format, columnName: name, columnIndex: 0))
    }

    private func binary(_ write: (inout ByteBuffer) -> Void) -> ByteBuffer {
        var buf = ByteBufferAllocator().buffer(capacity: 16)
        write(&buf)
        return buf
    }

    func testDecodeIntegerTypes() {
        XCTAssertEqual(decode(binary { $0.writeInteger(Int16(-7)) }, .int2), .int(-7))
        XCTAssertEqual(decode(binary { $0.writeInteger(Int32(-100_000)) }, .int4), .int(-100_000))
        XCTAssertEqual(decode(binary { $0.writeInteger(Int64(9_007_199_254_740_993)) }, .int8), .int(9_007_199_254_740_993))
        XCTAssertEqual(decode(binary { $0.writeInteger(Int64(Int64.min)) }, .int8), .int(Int64.min))
        // oid: 无符号 32 位（> Int32.max 也必须按无符号解）
        XCTAssertEqual(decode(binary { $0.writeInteger(UInt32(4_000_000_000)) }, .oid), .int(4_000_000_000))
        // xid/cid: 4 字节无符号事务 ID
        XCTAssertEqual(decode(binary { $0.writeInteger(UInt32(3_000_000_000)) }, .xid), .int(3_000_000_000))
        XCTAssertEqual(decode(binary { $0.writeInteger(UInt32(42)) }, .cid), .int(42))
    }

    func testDecodeFloats() {
        // float4: 4 字节大端 IEEE754
        let f4 = decode(binary { $0.writeInteger(Float(1.5).bitPattern) }, .float4)
        XCTAssertEqual(f4, .double(1.5))
        let f8 = decode(binary { $0.writeInteger(Double(-2.25).bitPattern) }, .float8)
        XCTAssertEqual(f8, .double(-2.25))
    }

    func testDecodeNumericAsDecimalString() {
        // numeric 二进制：PostgresData(numeric:) 生成；按字符串保留十进制，不转 Double
        let p = PostgresData(numeric: "12345.6789")
        let v = MySQLPool.normCell(PostgresCell(bytes: p.value, dataType: .numeric, format: .binary, columnName: "n", columnIndex: 0))
        XCTAssertEqual(v, .string("12345.6789"))
        // 极大精度：Double 会丢精度，字符串必须保持完整
        let big = PostgresData(numeric: "123456789012345678901234567890.12345")
        let vb = MySQLPool.normCell(PostgresCell(bytes: big.value, dataType: .numeric, format: .binary, columnName: "n", columnIndex: 0))
        if case .string(let s) = vb {
            XCTAssertTrue(s.hasPrefix("123456789012345678901234567890.12345"), "实际: \(s)")
            XCTAssertGreaterThan(s.count, 20)
        } else { XCTFail("numeric 应保持字符串，实际: \(vb)") }
    }

    func testDecodeTextTypes() {
        XCTAssertEqual(decode(ByteBuffer(string: "hello 世界"), .text), .string("hello 世界"))
        XCTAssertEqual(decode(ByteBuffer(string: "varchar"), .varchar), .string("varchar"))
        XCTAssertEqual(decode(ByteBuffer(string: "bpchar "), .bpchar), .string("bpchar "))
        // name 是标识符文本：绝不能当整数（T01 误用 data.int）
        XCTAssertEqual(decode(ByteBuffer(string: "tid"), .name), .string("tid"))
        XCTAssertEqual(decode(ByteBuffer(string: "123"), .name), .string("123"))
        // 内部 "char" 单字节
        XCTAssertEqual(decode(binary { $0.writeInteger(UInt8(ascii: "A")) }, .char), .string("A"))
    }

    func testDecodeByteaAsData() {
        let raw: [UInt8] = [0x00, 0xFF, 0x41, 0x80]
        XCTAssertEqual(decode(ByteBuffer(bytes: raw), .bytea), .data(Data(raw)))
        // 空 bytea 与 NULL 不是一回事
        XCTAssertEqual(decode(ByteBuffer(), .bytea), .data(Data()))
        XCTAssertEqual(decode(nil, .bytea), .null)
    }

    func testDecodeBool() {
        XCTAssertEqual(decode(binary { $0.writeInteger(UInt8(1)) }, .bool), .bool(true))
        XCTAssertEqual(decode(binary { $0.writeInteger(UInt8(0)) }, .bool), .bool(false))
    }

    func testDecodeNullForEveryType() {
        for t: PostgresDataType in [.int2, .int4, .int8, .float4, .float8, .numeric, .text, .varchar, .bytea, .bool, .json, .uuid] {
            XCTAssertEqual(decode(nil, t), .null, "NULL 类型 \(t)")
        }
        XCTAssertEqual(decode(ByteBuffer(), .null), .null)
    }

    func testDecodeTextFormatFallback() {
        // 即便服务器以文本格式返回（如 simpleQuery），类型映射也对齐
        XCTAssertEqual(decode(ByteBuffer(string: "42"), .int8, format: .text), .int(42))
        XCTAssertEqual(decode(ByteBuffer(string: "1.25"), .float8, format: .text), .double(1.25))
        XCTAssertEqual(decode(ByteBuffer(string: "t"), .bool, format: .text), .bool(true))
        // 非 PG 合法 bool 文本（PG 文本协议只输出 t/f）→ 降级为原文字符串，不崩溃
        XCTAssertEqual(decode(ByteBuffer(string: "\u{0001}"), .bool, format: .text), .string("\u{0001}"))
        XCTAssertEqual(decode(ByteBuffer(string: "89.50"), .numeric, format: .text), .string("89.50"))
    }

    func testDecodeUnknownFallsBackToString() {
        // json（无 PostgresData.string 表示）按 UTF8 原始字节兜底为字符串
        XCTAssertEqual(decode(ByteBuffer(string: "{\"a\":1}"), .json), .string("{\"a\":1}"))
        // 自定义类型 OID：同样按原文输出，不丢值
        let custom = PostgresDataType(16_384)
        XCTAssertEqual(decode(ByteBuffer(string: "x"), custom), .string("x"))
    }

    // MARK: - 行规范化 / 列序

    func testNormCellsPreservesColumnOrderAndDuplicateOverwrite() {
        let cells = [
            PostgresCell(bytes: binary { $0.writeInteger(Int64(9_007_199_254_740_993)) }, dataType: .int8, format: .binary, columnName: "tid", columnIndex: 0),
            PostgresCell(bytes: ByteBuffer(string: "标题"), dataType: .text, format: .binary, columnName: "title", columnIndex: 1),
            PostgresCell(bytes: nil, dataType: .text, format: .binary, columnName: "note", columnIndex: 2),
            PostgresCell(bytes: binary { $0.writeInteger(UInt8(1)) }, dataType: .bool, format: .binary, columnName: "flag", columnIndex: 3),
            PostgresCell(bytes: ByteBuffer(bytes: [0x01, 0x02]), dataType: .bytea, format: .binary, columnName: "raw", columnIndex: 4),
            PostgresCell(bytes: binary { $0.writeInteger(Double(0.75).bitPattern) }, dataType: .float8, format: .binary, columnName: "score", columnIndex: 5),
            PostgresCell(bytes: binary { $0.writeInteger(Int64(2)) }, dataType: .int8, format: .binary, columnName: "rank", columnIndex: 6),
            PostgresCell(bytes: binary { $0.writeInteger(Int64(1)) }, dataType: .int8, format: .binary, columnName: "rank", columnIndex: 7),
        ]
        let row = MySQLPool.normCells(cells)
        XCTAssertEqual(row.orderedKeys, ["tid", "title", "note", "flag", "raw", "score", "rank", "rank"])
        XCTAssertEqual(row.map["tid"], .int(9_007_199_254_740_993))
        XCTAssertEqual(row.map["title"], .string("标题"))
        XCTAssertEqual(row.map["note"], .null)
        XCTAssertEqual(row.map["flag"], .bool(true))
        XCTAssertEqual(row.map["raw"], .data(Data([0x01, 0x02])))
        XCTAssertEqual(row.map["score"], .double(0.75))
        XCTAssertEqual(row.map["rank"], .int(1))   // 同名列后写覆盖
        // Row 访问器行为保持
        XCTAssertEqual(row.s("tid"), "9007199254740993")
        XCTAssertEqual(row.i("tid"), 9_007_199_254_740_993)
        XCTAssertEqual(row.l("flag"), 1)
        XCTAssertEqual(row.b("flag"), true)
        XCTAssertEqual(row.d("score"), 0.75)
        XCTAssertEqual(row.s("raw"), "\u{01}\u{02}")
        XCTAssertTrue(row.isNull("note"))
        XCTAssertEqual(row.s("note"), "")
        XCTAssertTrue(row.isNull("missing"))
    }

    // MARK: - bigint 参数解析（year / tid）

    func testParsePgYear() {
        XCTAssertEqual(Q.parsePgYear("2024"), 2024)
        XCTAssertEqual(Q.parsePgYear(" 2024\n"), 2024)
        XCTAssertEqual(Q.parsePgYear("0001"), 1)
        XCTAssertEqual(Q.parsePgYear("0024"), 24)
        XCTAssertEqual(Q.parsePgYear("9999"), 9999)
        for bad in ["", "   ", "24", "0000", "10000", "-2024", "+2024", "2024.0", "２０２４", "٢٠٢٤", "20a4", "abc", "99999999999999999999"] {
            XCTAssertNil(Q.parsePgYear(bad), "非法 year 必须 nil: \(bad)")
        }
    }

    func testParsePgTid() {
        XCTAssertEqual(Q.parsePgTid("1003"), 1003)
        XCTAssertEqual(Q.parsePgTid(" 42 "), 42)
        XCTAssertEqual(Q.parsePgTid("0"), 0)
        XCTAssertEqual(Q.parsePgTid("9223372036854775807"), Int64.max)
        XCTAssertEqual(Q.parsePgTid("9223372036854775808"), nil)   // 溢出 Int64
        for bad in ["", " ", "-1", "1.0", "1e3", "abc", "1,003", "１２３", "+5"] {
            XCTAssertNil(Q.parsePgTid(bad), "非法 tid 必须 nil: \(bad)")
        }
        XCTAssertEqual(Q.parsePgInt64("-42"), -42)
        XCTAssertEqual(Q.parsePgInt64("+42"), 42)
        XCTAssertEqual(Q.parsePgInt64("-9223372036854775808"), Int64.min)
        XCTAssertNil(Q.parsePgInt64("-9223372036854775809"))
        XCTAssertNil(Q.parsePgInt64("--1"))
        XCTAssertNil(Q.parsePgInt64("+-1"))
    }
}
