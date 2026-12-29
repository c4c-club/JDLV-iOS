import XCTest
@testable import JDLV
import JDLVCore

//
//  CdnFallbackTests.swift —— T10 图床 base_url 模型、迁移与毒丸解码。
//
//  覆盖：
//  - 唯一默认 base_url：旧链接（含 /rhe951l4q/ 前缀）截断为白名单路径后拼 base_url；
//  - 自定义 base_url（尾 / 与无 / 等价；http(s) 原样保留；空保存回默认）；
//  - 不带协议前缀特判、头像也统一走 base_url；
//  - SHT / EXTERNAL 原样直通，绝不拼 base_url；
//  - 自定义 host（含 host:port）被 kindOf/isJdbImgUrl 识别为 jdb，毒丸解码+魔数验证仍生效；
//  - FailedURLCache 30s 负缓存（拦截/过期惰性放行/clear 手动重试放行）。
//
//  transport/404/毒丸失败只走当前 URL（不再自动切换硬编码备用域名）由
//  T10 ImagePipeline 无备用分支保证；真机/远程库网络走查不在 Windows 环境执行。

final class CdnFallbackTests: XCTestCase {

    override func setUp() {
        super.setUp()
        CdnRewrite.settingsProvider = { CdnSettings() }
    }

    private func withBase(_ base: String) {
        CdnRewrite.settingsProvider = { CdnSettings(jdbImgHost: base) }
    }

    func testDefaultBaseBuildsCanonicalCoverURL() {
        XCTAssertEqual(
            CdnRewrite.jdbImgUrl("/covers/g0/g09qA.jpg"),
            "https://tp.spfcas.com/rhe951l4q/covers/g0/g09qA.jpg")
        XCTAssertEqual(
            CdnRewrite.jdbImgUrl("https://tp.spfcas.com/rhe951l4q/covers/g0/g09qA.jpg"),
            "https://tp.spfcas.com/rhe951l4q/covers/g0/g09qA.jpg")
    }

    func testDefaultBaseStripsLegacyPrefixBeforeRewriting() {
        XCTAssertEqual(
            CdnRewrite.jdbImgUrl("https://c0.jdbstatic.com/covers/ab/abc.jpg"),
            "https://tp.spfcas.com/rhe951l4q/covers/ab/abc.jpg")
        XCTAssertEqual(
            CdnRewrite.jdbImgUrl("https://tp.spfcas.com/rhe951l4q/avatars/ab/abc.jpg"),
            "https://tp.spfcas.com/rhe951l4q/avatars/ab/abc.jpg")
    }

    func testCustomBaseWithAndWithoutTrailingSlashAreEqual() {
        withBase("https://mirror.example.com")
        let a = CdnRewrite.jdbImgUrl("/covers/ab/abc.jpg")
        let b = CdnRewrite.jdbImgUrl("https://c0.jdbstatic.com/covers/ab/abc.jpg")
        XCTAssertEqual(a, "https://mirror.example.com/covers/ab/abc.jpg")
        XCTAssertEqual(a, b)
        withBase("https://mirror.example.com/")
        XCTAssertEqual(CdnRewrite.jdbImgUrl("/covers/ab/abc.jpg"), a)
    }

    func testCustomBaseDoesNotAutoAppendPrefixForSpfcasLikeHost() {
        withBase("https://tp.spfcas.com")
        XCTAssertEqual(CdnRewrite.jdbImgUrl("/covers/ab/abc.jpg"), "https://tp.spfcas.com/covers/ab/abc.jpg")
        XCTAssertFalse(CdnRewrite.isJdbImgUrl("https://evil-spfcas.example.net/covers/x.jpg"))
    }

    func testAvatarsFollowBaseURLNotLegacyHost() {
        withBase("https://mirror.example.com/base")
        XCTAssertEqual(
            CdnRewrite.jdbImgUrl("https://c0.jdbstatic.com/avatars/ab/abc.jpg"),
            "https://mirror.example.com/base/avatars/ab/abc.jpg")
    }

    func testEmptyOrLegacySettingFallsBackToDefault() {
        withBase("")
        XCTAssertEqual(CdnRewrite.jdbImgUrl("/covers/a/b.jpg"), "https://tp.spfcas.com/rhe951l4q/covers/a/b.jpg")
        withBase("app")
        XCTAssertEqual(CdnRewrite.jdbImgUrl("/covers/a/b.jpg"), "https://tp.spfcas.com/rhe951l4q/covers/a/b.jpg")
        withBase("web")
        XCTAssertEqual(CdnRewrite.jdbImgUrl("/covers/a/b.jpg"), "https://c0.jdbstatic.com/covers/a/b.jpg")
    }

    func testShtImageIsPassedThroughUnchanged() {
        withBase("https://mirror.example.com/base")
        let sht = "https://tu.djhdhs.us/attachments/1.jpg"
        XCTAssertEqual(CdnRewrite.jdbImgUrl(sht), sht)
        XCTAssertEqual(CdnRewrite.kindOf(sht), .sht)
        XCTAssertFalse(CdnRewrite.isJdbImgUrl(sht))
    }

    func testExternalImageIsPassedThroughUnchanged() {
        withBase("https://mirror.example.com/base")
        let ext = "https://instagram.com/a.jpg"
        XCTAssertEqual(CdnRewrite.jdbImgUrl(ext), ext)
        XCTAssertEqual(CdnRewrite.kindOf(ext), .external)
        XCTAssertFalse(CdnRewrite.isJdbImgUrl(ext))
    }

    func testCustomHostIncludingPortIsRecognizedAsJdb() {
        withBase("https://img.example.com:8443/base/")
        XCTAssertEqual(CdnRewrite.kindOf("https://img.example.com:8443/base/covers/a.jpg"), .jdbOther)
        XCTAssertTrue(CdnRewrite.isJdbImgUrl("https://img.example.com:8443/base/covers/a.jpg"))
        XCTAssertTrue(CdnRewrite.isJdbImgUrl("https://img.example.com:8443/avatars/a.jpg"))
        // 不同端口不是当前生效 base_url，避免误伤
        XCTAssertFalse(CdnRewrite.isJdbImgUrl("https://img.example.com:9443/base/covers/a.jpg"))
    }

    func testCustomHostPoisonDecodeAndMagicStillWork() {
        withBase("https://img.example.com/base")
        let plain = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46])
        let d: UInt8 = 0x5A
        var poison = Data([d])
        poison.append(contentsOf: plain.map { $0 ^ d })
        XCTAssertEqual(CdnRewrite.deobfuscateAuto(poison), plain)
        XCTAssertTrue(CdnRewrite.isImageMagic(CdnRewrite.deobfuscateAuto(poison)))
        XCTAssertFalse(CdnRewrite.isImageMagic(Data("not-an-image".utf8)))
    }

    // MARK: - 步骤 3：负缓存

    func testNegativeCacheBlocksFor30sThenReleases() {
        let c = FailedURLCache()
        let t0 = Date()
        c.mark("u1", at: t0)
        XCTAssertTrue(c.isBlocked("u1", now: t0.addingTimeInterval(29)), "TTL 内拦截")
        XCTAssertFalse(c.isBlocked("u1", now: t0.addingTimeInterval(31)), "TTL 30s 后放行")
    }

    func testNegativeCacheClearAllowsManualRetry() {
        let c = FailedURLCache()
        c.mark("u2")
        XCTAssertTrue(c.isBlocked("u2"))
        c.clear("u2")
        XCTAssertFalse(c.isBlocked("u2"), "clear（手动重试 retryKey）后放行")
    }

    func testNegativeCacheUnknownUrlNotBlocked() {
        let c = FailedURLCache()
        XCTAssertFalse(c.isBlocked("never-failed"))
    }
}
