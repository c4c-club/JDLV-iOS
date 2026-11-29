import Foundation
import XCTest
@testable import JDLVCore

/// ★ R9 引擎 sht 图片下载配方移植回归：解析/校验/快照行语义/Referer 渲染/URL 改写。
/// JSON 形态逐字对齐引擎 repo/recipe.rs 测试夹具（valid_json）。
final class ShtRecipeTests: XCTestCase {

    /// 引擎 valid_json 夹具逐字
    private func validJSON(_ host: String) -> String {
        """
        {"recipe_version":1,"host":"\(host)",
         "headers":{"Referer":"https://forum.example.com/thread-1.html","User-Agent":"Mozilla/5.0 recipe"},
         "referer_template":"https://forum.example.com/thread-{tid}.html",
         "egress":{"mode":"proxy","profile":"default"},
         "url_rewrite":{"mode":"same_registrable_domain",
            "rules":[{"from_host":"img.example.com","to_host":"cdn.example.com","reason":"cdn"}]},
         "limits":{"retry_after_seconds":30,"max_concurrency":2},
         "challenge":null}
        """
    }

    private func statusJSON(_ status: String) -> String {
        "{\"status\":\"\(status)\",\"sample_total\":1,\"probed_total\":1,\"untested\":0}"
    }

    // MARK: 解析与校验

    func testValidRecipeParses() {
        let r = ShtImgRecipe.parse(host: "img.example.com", version: 1, json: validJSON("img.example.com"))
        XCTAssertNotNil(r)
        XCTAssertEqual(r?.headers["Referer"], "https://forum.example.com/thread-1.html")
        XCTAssertEqual(r?.headers["User-Agent"], "Mozilla/5.0 recipe")
        XCTAssertEqual(r?.refererTemplate, "https://forum.example.com/thread-{tid}.html")
        XCTAssertEqual(r?.urlRewriteMode, "same_registrable_domain")
        XCTAssertEqual(r?.rewriteRules.count, 1)
        XCTAssertEqual(r?.maxConcurrency, 2)
        XCTAssertEqual(r?.retryAfterSeconds, 30)
        XCTAssertNil(r?.challenge)
    }

    func testInvalidJSONSkipped() {
        XCTAssertNil(ShtImgRecipe.parse(host: "bad.example", version: 1, json: "{not-json"))
    }

    func testHeaderWhitelistEnforced() {
        let json = """
        {"recipe_version":1,"host":"h.example","headers":{"X-Custom":"v"}}
        """
        XCTAssertNil(ShtImgRecipe.parse(host: "h.example", version: 1, json: json))
        // 规范化大小写命中白名单
        let ok = """
        {"recipe_version":1,"host":"h.example","headers":{"user-agent":"UA/1"}}
        """
        let r = ShtImgRecipe.parse(host: "h.example", version: 1, json: ok)
        XCTAssertEqual(r?.headers["User-Agent"], "UA/1")
    }

    func testForbiddenHeaderMaterialRejected() {
        let json = """
        {"recipe_version":1,"host":"h.example","headers":{"Referer":"https://e.com/?cookie=1"}}
        """
        XCTAssertNil(ShtImgRecipe.parse(host: "h.example", version: 1, json: json))
    }

    func testNonHttpRefererRejected() {
        let json = """
        {"recipe_version":1,"host":"h.example","headers":{"Referer":"ftp://e.com/x"}}
        """
        XCTAssertNil(ShtImgRecipe.parse(host: "h.example", version: 1, json: json))
    }

    func testUnknownPlaceholderTemplateRejected() {
        let json = """
        {"recipe_version":1,"host":"h.example","referer_template":"https://e.com/{unknown}"}
        """
        XCTAssertNil(ShtImgRecipe.parse(host: "h.example", version: 1, json: json))
    }

    func testCrossDomainRewriteRejected() {
        let json = """
        {"recipe_version":1,"host":"img.example.com",
         "url_rewrite":{"mode":"same_registrable_domain",
            "rules":[{"from_host":"img.example.com","to_host":"evil.test","reason":""}]}}
        """
        XCTAssertNil(ShtImgRecipe.parse(host: "img.example.com", version: 1, json: json))
    }

    func testConcurrencyBoundsRejected() {
        let json = """
        {"recipe_version":1,"host":"h.example","limits":{"max_concurrency":9}}
        """
        XCTAssertNil(ShtImgRecipe.parse(host: "h.example", version: 1, json: json))
        let bad = """
        {"recipe_version":1,"host":"h.example","limits":{"retry_after_seconds":90000}}
        """
        XCTAssertNil(ShtImgRecipe.parse(host: "h.example", version: 1, json: bad))
    }

    func testChallengeMustBeCfOrNull() {
        let json = """
        {"recipe_version":1,"host":"h.example","challenge":"geetest"}
        """
        XCTAssertNil(ShtImgRecipe.parse(host: "h.example", version: 1, json: json))
        let cf = ShtImgRecipe.parse(host: "h.example", version: 1, json:
            "{\"recipe_version\":1,\"host\":\"h.example\",\"challenge\":\"cf\"}")
        XCTAssertEqual(cf?.challenge, "cf")
    }

    // MARK: 渲染与改写

    func testRefererRenderPlaceholders() {
        let r = ShtImgRecipe.parse(host: "h.example", version: 1, json: validJSON("h.example"))!
        let rendered = r.renderReferer(
            threadUrl: "https://forum.example.com/thread-42.html", tid: 42,
            imageUrl: "https://img.example.com/a.jpg")
        XCTAssertEqual(rendered, "https://forum.example.com/thread-42.html")
        // 缺线程上下文 → 不渲染（回退站点 Referer 由调用方处理）
        XCTAssertNil(r.renderReferer(threadUrl: nil, tid: 42, imageUrl: "https://img/a.jpg"))
        // {thread_url} 模板（生产形态：Referer = 帖子页 URL）
        let tpl = ShtImgRecipe.parse(host: "h.example", version: 1, json:
            "{\"recipe_version\":1,\"host\":\"h.example\",\"referer_template\":\"{thread_url}\"}")
        XCTAssertEqual(tpl?.renderReferer(
            threadUrl: "https://www.sehuatang.net/thread-9.html", tid: 9,
            imageUrl: "https://img/a.jpg"), "https://www.sehuatang.net/thread-9.html")
    }

    func testRewriteUrlSameRegistrableDomain() {
        let r = ShtImgRecipe.parse(host: "img.example.com", version: 1, json: validJSON("img.example.com"))!
        XCTAssertEqual(r.rewriteUrl("https://img.example.com/a.jpg"), "https://cdn.example.com/a.jpg")
        // 子域命中
        XCTAssertEqual(r.rewriteUrl("https://s1.img.example.com/a.jpg"), "https://cdn.example.com/a.jpg")
        // 未命中规则 → 原样
        XCTAssertEqual(r.rewriteUrl("https://other.example.net/a.jpg"), "https://other.example.net/a.jpg")
        // none 模式恒原样
        let plain = ShtImgRecipe.parse(host: "h.example", version: 1, json:
            "{\"recipe_version\":1,\"host\":\"h.example\"}")!
        XCTAssertEqual(plain.rewriteUrl("https://h.example/a.jpg"), "https://h.example/a.jpg")
    }

    func testRegistrableDomainHelper() {
        XCTAssertEqual(ShtImgRecipe.registrableDomain("a.b.example.com"), "example.com")
        XCTAssertEqual(ShtImgRecipe.registrableDomain("example.com"), "example.com")
        XCTAssertEqual(ShtImgRecipe.registrableDomain("tu.ewrewej.la"), "ewrewej.la")
    }

    // MARK: 快照行语义（SnapshotBuilder.push 逐字）

    func testSnapshotBuildSemantics() {
        let rows: [Row] = [
            Row(["host": .string("img.example.com"), "recipe_version": .int(1),
                 "recipe_json": .string(validJSON("img.example.com"))]),
            Row(["host": .string("bad.example"), "recipe_version": .int(1),
                 "recipe_json": .string("{not-json")]),
            Row(["host": .string("dead.example"), "recipe_version": .int(0),
                 "recipe_json": .string(statusJSON("dead"))]),
            Row(["host": .string("invalid.example"), "recipe_version": .int(0),
                 "recipe_json": .string(statusJSON("invalid"))]),
            Row(["host": .string("conflict.example"), "recipe_version": .int(1),
                 "recipe_json": .string(validJSON("conflict.example"))]),
            // v0 后到 → 撤销此前 v1
            Row(["host": .string("conflict.example"), "recipe_version": .int(0),
                 "recipe_json": .string(statusJSON("dead"))]),
            Row(["host": .string("IMG.example.com"), "recipe_version": .int(1),
                 "recipe_json": .string("{\"recipe_version\":1,\"host\":\"IMG.example.com\"}")]),
        ]
        let snap = ShtRecipeSnapshotBuilder.build(from: rows)
        XCTAssertNotNil(snap.recipe(forHost: "img.example.com"))
        XCTAssertNil(snap.recipe(forHost: "bad.example"))
        XCTAssertTrue(snap.isDisabled("dead.example"))
        XCTAssertTrue(snap.isDisabled("invalid.example"))
        // v0 胜出 → conflict.example 不在 recipes
        XCTAssertNil(snap.recipe(forHost: "conflict.example"))
        XCTAssertTrue(snap.isDisabled("conflict.example"))
        // host 键规范化（大写/点尾）与首行 v1 保持
        XCTAssertNotNil(snap.recipe(forHost: "IMG.example.com."))
        XCTAssertEqual(snap.recipe(forHost: "img.example.com")?.maxConcurrency, 2)
        // 非终结 v0 状态不入 disabled
        let soft = ShtRecipeSnapshotBuilder.build(from: [
            Row(["host": .string("soft.example"), "recipe_version": .int(0),
                 "recipe_json": .string(statusJSON("cooling"))]),
        ])
        XCTAssertFalse(soft.isDisabled("soft.example"))
    }

    func testNonImageVersionIgnored() {
        let snap = ShtRecipeSnapshotBuilder.build(from: [
            Row(["host": .string("v2.example"), "recipe_version": .int(2),
                 "recipe_json": .string("{}")]),
        ])
        XCTAssertNil(snap.recipe(forHost: "v2.example"))
        XCTAssertFalse(snap.isDisabled("v2.example"))
    }
}
