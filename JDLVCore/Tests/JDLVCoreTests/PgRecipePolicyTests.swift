import XCTest
@testable import JDLVCore

/// T09：98t 图片下载配方快照 SQL 已登记 PG 只读策略（App 侧 ShtImgRecipes 使用的精确 SQL）。
final class PgRecipePolicyTests: XCTestCase {
    func testShtRecipeSnapshotSqlIsAllowedByPgPolicy() {
        let sql = "SELECT host, recipe_version, recipe_json FROM img_download_recipe"
        XCTAssertNil(SqlPolicy.check("sht", sql), "sht.img.recipes 必须允许（T09 配方快照只读查询）")
    }

    func testDisabledV0RecipeIsHonoredBySnapshot() {
        var row = Row()
        row["host"] = SQLValue.string("img.example.com")
        row["recipe_version"] = SQLValue.int(0)
        row["recipe_json"] = SQLValue.string("{\"status\":\"dead\"}")
        let snap = ShtRecipeSnapshotBuilder.build(from: [row])
        XCTAssertTrue(snap.isDisabled("img.example.com"), "v0 终结标记必须禁用 host")
        XCTAssertNil(snap.recipe(forHost: "img.example.com"))
    }
}
