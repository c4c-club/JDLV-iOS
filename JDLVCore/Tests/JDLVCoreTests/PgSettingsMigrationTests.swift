import XCTest
@testable import JDLVCore

/// T11：jdb_img_host 旧值迁移覆盖 app / web / custom / 空四类输入（纯 Core 测试，不联网）。
final class PgSettingsMigrationTests: XCTestCase {
    private func decode(jdbImgHost: String) -> AppSettings {
        var s = AppSettings()
        s.jdbImgHost = jdbImgHost
        var d = s.toStorage()
        d["jdb_img_host"] = jdbImgHost
        let enc = AppSettings.encodeStorageJSON(d)!
        return AppSettings.fromStorageJSON(enc)
    }

    func testLegacyAppMapsToDefaultSentinel() {
        XCTAssertEqual(decode(jdbImgHost: "app").jdbImgHost, "")
    }

    func testLegacyWebMigratesOnceToCanonicalURL() {
        let s = decode(jdbImgHost: "web")
        XCTAssertEqual(s.jdbImgHost, "https://c0.jdbstatic.com")
        // 第二次读取保留已迁移 URL，不反复覆盖
        let again = AppSettings.fromStorageJSON(AppSettings.encodeStorageJSON(s.storageWithoutSecrets)!)
        XCTAssertEqual(again.jdbImgHost, "https://c0.jdbstatic.com")
    }

    func testCustomHttpHttpsPreserved() {
        for u in ["https://mirror.example.com/base", "http://plain.example.com:8080/base/"] {
            let s = decode(jdbImgHost: u)
            XCTAssertEqual(s.jdbImgHost, u)
            XCTAssertEqual(s.toStorage()["jdb_img_host"] as? String, u)
        }
    }

    func testEmptyMapsToDefaultSentinel() {
        XCTAssertEqual(decode(jdbImgHost: "").jdbImgHost, "")
        XCTAssertEqual(decode(jdbImgHost: "   ").jdbImgHost, "")
    }
}
