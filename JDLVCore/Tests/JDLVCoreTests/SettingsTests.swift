import XCTest
@testable import JDLVCore

/// T13：AppSettings 现行 PG/远程设置模型（旧本地数据源/影子索引字段已移除）
final class SettingsTests: XCTestCase {
    func testKeyTableShapeAndRemoteDefaults() {
        XCTAssertEqual(AppSettings.KS.count, 26)
        XCTAssertEqual(AppSettings.KI.count, 22)
        XCTAssertEqual(AppSettings.KB.count, 19)
        let all = Set(AppSettings.KS).union(AppSettings.KI).union(AppSettings.KB)
        XCTAssertEqual(all.count, 67)
        XCTAssertTrue(AppSettings.KS.contains("jdb_img_host"))
        XCTAssertTrue(AppSettings.KS.contains("remote_port"))
        XCTAssertFalse(AppSettings.KS.contains("db_src"))
        XCTAssertFalse(AppSettings.KS.contains("local_host"))
        let s = AppSettings()
        XCTAssertEqual(s.remoteHost, "")
        XCTAssertEqual(s.remotePort, "5432")
        XCTAssertEqual(s.remoteJdb, "javdb")
        XCTAssertEqual(s.remoteSht, "sehuatang")
        XCTAssertEqual(s.jdbImgHost, "") // T10：空 = CdnRewrite 默认 base_url
        XCTAssertFalse(s.allowInsecureHTTP)
        XCTAssertFalse(s.dbSsl)
        XCTAssertEqual(s.proxyPort, "7890")
        XCTAssertEqual(s.connectTimeout, 8)
        XCTAssertEqual(s.queryTimeout, 8)
        XCTAssertEqual(s.semThreshold, 10)
        XCTAssertEqual(s.homePer, 24)
    }

    func testQueryTimeoutAndHomePerLadders() {
        func qt(_ v: Int) -> Int { var s = AppSettings(); s.queryTimeout = v; return s.normalized().queryTimeout }
        XCTAssertEqual(qt(4), 4); XCTAssertEqual(qt(8), 8); XCTAssertEqual(qt(15), 15); XCTAssertEqual(qt(30), 30)
        XCTAssertEqual(qt(0), 8); XCTAssertEqual(qt(20), 8); XCTAssertEqual(qt(60), 8)
        func hp(_ v: Int) -> Int { var s = AppSettings(); s.homePer = v; return s.normalized().homePer }
        XCTAssertEqual(hp(12), 12); XCTAssertEqual(hp(18), 18); XCTAssertEqual(hp(24), 24); XCTAssertEqual(hp(36), 36)
        XCTAssertEqual(hp(7), 24); XCTAssertEqual(hp(99), 24)
    }

    func testViewModeAndProxyBackfill() {
        XCTAssertEqual(AppSettings.fromStorage(["big": true]).viewMode, 1)
        XCTAssertEqual(AppSettings.fromStorage(["big": false]).viewMode, 0)
        XCTAssertEqual(AppSettings.fromStorage(["view_mode": 2, "big": true]).viewMode, 2)
        XCTAssertTrue(AppSettings.fromStorage(["proxy_cdn": true]).proxyCdnJdb)
        XCTAssertTrue(AppSettings.fromStorage(["proxy_cdn": true]).proxyCdnSht)
        XCTAssertFalse(AppSettings.fromStorage(["proxy_cdn": false]).proxyCdnJdb)
        let split = AppSettings.fromStorage(["proxy_cdn": true, "proxy_cdn_jdb": false])
        XCTAssertFalse(split.proxyCdnJdb)
        XCTAssertTrue(split.proxyCdnSht)
    }

    func testRemote3306PortMigratesTo5432AndCustomPreserved() {
        var d = AppSettings().toStorage()
        d["remote_port"] = "3306"
        XCTAssertEqual(AppSettings.fromStorage(d).remotePort, "5432")
        d["remote_port"] = "6543"
        XCTAssertEqual(AppSettings.fromStorage(d).remotePort, "6543")
    }

    func testFloatTimesTenTaxonomyAndJSONRoundTrip() {
        let s0 = AppSettings()
        let d0 = s0.toStorage()
        XCTAssertEqual(d0["rd_line_height"] as? Int, 20)
        XCTAssertEqual(d0["rd_paragraph"] as? Int, 10)
        let enc = AppSettings.encodeStorageJSON(d0)!
        let s1 = AppSettings.fromStorageJSON(enc)
        XCTAssertEqual(s1.rdLineHeight, 2.0, accuracy: 0.001)
        XCTAssertEqual(s1.rdParagraph, 1.0, accuracy: 0.001)
        XCTAssertEqual(s1.taxonomyTs, 0)
        let encoded2 = try! JSONSerialization.data(withJSONObject: d0, options: [.sortedKeys])
        XCTAssertFalse(String(data: encoded2, encoding: .utf8)!.isEmpty)
    }

    func testStorageWithoutSecretsRemovesPasswords() {
        var s = AppSettings()
        let synthetic = String(repeating: "x", count: 10)
        s.remotePass = synthetic
        s.lockSecret = synthetic
        let pub = s.storageWithoutSecrets
        XCTAssertNil(pub["remote_pass"])
        XCTAssertNil(pub["lock_secret"])
        XCTAssertEqual(s.toStorage()["remote_pass"] as? String, synthetic)
    }

    func testDerivedGettersAndSetupRequired() {
        var s = AppSettings()
        XCTAssertTrue(s.setupRequired)
        XCTAssertEqual(s.host, s.remoteHost)
        XCTAssertEqual(s.port, s.remotePort)
        XCTAssertEqual(s.user, s.remoteUser)
        XCTAssertEqual(s.pass, s.remotePass)
        XCTAssertEqual(s.jdbDb, s.remoteJdb)
        XCTAssertEqual(s.shtDb, s.remoteSht)
        s.remoteHost = "db.example.com"; s.remoteUser = "ro"; s.remotePass = "pw"
        XCTAssertFalse(s.setupRequired)
    }

    func testShtFilterKeysMemoryRoundTripAndMissingCompatible() {
        var s = AppSettings()
        s.shtMain = "m"; s.shtCat = "c"; s.shtType = "t"
        let d = s.toStorage()
        XCTAssertEqual(d["sht_main"] as? String, "m")
        XCTAssertEqual(d["sht_cat"] as? String, "c")
        XCTAssertEqual(d["sht_type"] as? String, "t")
        let back = AppSettings.fromStorage(d)
        XCTAssertEqual(back.shtMain, "m"); XCTAssertEqual(back.shtCat, "c"); XCTAssertEqual(back.shtType, "t")
        let missing = AppSettings.fromStorage(["remote_host": "x"])
        XCTAssertEqual(missing.shtMain, ""); XCTAssertEqual(missing.shtCat, ""); XCTAssertEqual(missing.shtType, "")
    }
}
