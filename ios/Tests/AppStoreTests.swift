import XCTest
import CoreImage
import Combine
@testable import APS

final class AppStoreTests:XCTestCase {
    @MainActor func testPreferencesPersistWithoutAutoStart() {
        let name = "aps.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName:name)!
        defer { defaults.removePersistentDomain(forName:name) }
        let first = AppStore(defaults:defaults,monitorNetwork:false)
        first.setReduceMotion(true)
        XCTAssertTrue(first.save(.http,text:"8090",enabled:true))
        let second = AppStore(defaults:defaults,monitorNetwork:false)
        XCTAssertEqual(second.preferences.httpPort,8090)
        XCTAssertTrue(second.preferences.reduceMotion)
        XCTAssertEqual(second.session.phase,.stopped)
    }
    @MainActor func testInvalidEditDoesNotChangePreferences() {
        let model = AppStore(monitorNetwork:false)
        let before = model.preferences
        XCTAssertFalse(model.save(.http,text:"not-a-port",enabled:true))
        XCTAssertEqual(model.preferences,before)
    }
    @MainActor func testNavigationUsesThreeTabsWithSecondarySettings() {
        let model = AppStore(monitorNetwork:false)
        model.navigate(.connect); model.navigate(.settings)
        XCTAssertEqual(model.selectedTab,.connect)
        model.back(); XCTAssertEqual(model.page,.connect)
    }
    @MainActor func testMissingNetworkDoesNotStart() {
        let model = AppStore(monitorNetwork:false)
        model.confirmStart(host:"192.0.2.10",revision:-1)
        XCTAssertEqual(model.session.phase,.stopped)
    }
    @MainActor private func runningStore() async throws -> AppStore {
        let name = "aps.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName:name)!
        addTeardownBlock { UserDefaults(suiteName:name)?.removePersistentDomain(forName:name) }
        let address = LocalAddress(host:"192.0.2.10",interface:"en0")
        let store = AppStore(defaults:defaults,monitorNetwork:false,readAddresses:{ [address] })
        XCTAssertTrue(store.save(.http,text:String(try unusedPort()),enabled:true))
        XCTAssertTrue(store.save(.socks5,text:String(store.preferences.socksPort),enabled:false))
        store.requestConsent()
        store.confirmStart(host:address.host,revision:store.networkRevision)
        await waitForPhase(.running,in:store)
        return store
    }
    @MainActor private func waitForPhase(_ phase: Phase, in store: AppStore) async {
        let reached = expectation(description:phase.rawValue)
        let observer = store.$session.first { $0.phase == phase }.sink { _ in reached.fulfill() }
        await fulfillment(of:[reached],timeout:12)
        observer.cancel()
    }
    @MainActor func testForegroundReturnDuringStopReopensSamePort() async throws {
        let store = try await runningStore()
        let config = store.session.configuration
        store.setForeground(false,background:true)
        XCTAssertEqual(store.session.phase,.stopping)
        store.setForeground(true,background:false)
        await waitForPhase(.running,in:store)
        XCTAssertNil(store.sheet)
        XCTAssertEqual(store.session.configuration,config)
        store.stop()
        await waitForPhase(.stopped,in:store)
        store.setForeground(false,background:true); store.setForeground(true,background:false)
        XCTAssertEqual(store.session.phase,.stopped)
    }
    @MainActor func testObservedPathChangeWhileAwayRequiresFreshConsentEvenAtSameAddress() async throws {
        let store = try await runningStore()
        store.setForeground(false,background:true)
        await waitForPhase(.stopped,in:store)
        store.refreshNetwork(forceInvalidation:true)
        store.setForeground(true,background:false)
        XCTAssertEqual(store.session.phase,.stopped)
        store.power()
        XCTAssertEqual(store.sheet,.consent("192.0.2.10",store.networkRevision))
    }
    func testQRDecodesCurrentConfiguration() throws {
        let payload = configurationText(host:"192.0.2.10",preferences:Preferences(),kind:.http)
        let image = try XCTUnwrap(ConfigurationQR.image(payload))
        let ciImage = try XCTUnwrap(CIImage(image:image))
        let detector = try XCTUnwrap(CIDetector(ofType:CIDetectorTypeQRCode,context:nil,options:[CIDetectorAccuracy:CIDetectorAccuracyHigh]))
        let feature = try XCTUnwrap(detector.features(in:ciImage).first as? CIQRCodeFeature)
        XCTAssertEqual(feature.messageString,payload)
    }
}
