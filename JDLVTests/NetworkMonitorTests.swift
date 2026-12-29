import XCTest
@testable import JDLV
import JDLVCore

/// T13/T15：现行为网络不可达横幅 + 恢复提示；不再有本地索引/影子库离线回退。
@MainActor
final class NetworkMonitorTests: XCTestCase {
    private static var wipedTags: Set<String> = []
    private func freshDefaults(_ tag: String) -> UserDefaults {
        let name = "test_netmon_\(tag)"
        if !Self.wipedTags.contains(tag) { UserDefaults().removePersistentDomain(forName: name); Self.wipedTags.insert(tag) }
        return UserDefaults(suiteName: name)!
    }
    override func tearDown() async throws {
        await MainActor.run {
            AppServices.shared.restored = false
            NetworkMonitor.shared.apply(true, store: SettingsStore(defaults: freshDefaults("teardown")))
            AppBootstrap.network.set(true)
        }
        try await super.tearDown()
    }
    func testOfflineShowsNetworkBannerWithoutEpochBump() async {
        let store = SettingsStore(defaults: freshDefaults("offline"))
        AppServices.shared.restored = false
        NetworkMonitor.shared.apply(true, store: store)
        let e0 = store.dataEpoch
        let n0 = store.netEpoch
        NetworkMonitor.shared.apply(false, store: store)
        XCTAssertTrue(AppServices.shared.networkOffline, "网络离线必须亮网络横幅")
        XCTAssertFalse(AppBootstrap.network.online, "Core hasNetwork 盒必须翻 false")
        XCTAssertEqual(store.netEpoch, n0, "离线不得 bumpNet")
        XCTAssertEqual(store.dataEpoch, e0, "离线不得 bumpData")
        XCTAssertFalse(AppServices.shared.restored, "离线不得置恢复横幅")
    }
    func testRestoreClearsBannerAndBumpsNetOnly() async {
        let store = SettingsStore(defaults: freshDefaults("restore"))
        AppServices.shared.restored = false
        NetworkMonitor.shared.apply(true, store: store)
        let e0 = store.dataEpoch
        NetworkMonitor.shared.apply(false, store: store)
        let n0 = store.netEpoch
        NetworkMonitor.shared.apply(true, store: store)
        XCTAssertFalse(AppServices.shared.networkOffline, "恢复必须复位网络横幅")
        XCTAssertTrue(AppServices.shared.restored, "离线→在线必须显示恢复横幅")
        XCTAssertTrue(AppBootstrap.network.online)
        XCTAssertEqual(store.netEpoch, n0 + 1, "恢复必须 bumpNet")
        XCTAssertEqual(store.dataEpoch, e0, "恢复不得 bumpData/自动重拉")
        AppServices.shared.restored = false
    }
    func testFakeNetworkArgParsing() {
        XCTAssertNil(NetworkMonitor.fakeNetworkArgOrNil(for: []))
        XCTAssertEqual(NetworkMonitor.fakeNetworkArgOrNil(for: ["-JDLV_FAKE_NETWORK", "offline"]), "offline")
        XCTAssertEqual(NetworkMonitor.fakeNetworkArgOrNil(for: ["-JDLV_FAKE_NETWORK", "online"]), "online")
        XCTAssertNil(NetworkMonitor.fakeNetworkArgOrNil(for: ["-JDLV_FAKE_NETWORK"]))
    }
}
