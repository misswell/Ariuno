import XCTest
@testable import Ariuno

@MainActor
final class ProfileUnlockStoreTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "CloudFloatTests.ProfileUnlock.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testStartsLockedWithoutCachedEntitlement() {
        let store = ProfileUnlockStore(defaults: defaults)
        XCTAssertFalse(store.isUnlocked)
        XCTAssertEqual(store.priceText, "¥6 / US$0.99")
    }

    func testReadsCachedEntitlementForOfflineLaunch() {
        defaults.set(true, forKey: ProfileUnlockStore.cachedUnlockKey)
        let store = ProfileUnlockStore(defaults: defaults)
        XCTAssertTrue(store.isUnlocked)
    }

    func testForcedLockedOverridesCachedEntitlement() {
        defaults.set(true, forKey: ProfileUnlockStore.cachedUnlockKey)
        let store = ProfileUnlockStore(defaults: defaults, forcedUnlocked: false)
        XCTAssertFalse(store.isUnlocked)
    }

    func testForcedUnlockedDoesNotPersistToDisk() {
        let store = ProfileUnlockStore(defaults: defaults, forcedUnlocked: true)
        XCTAssertTrue(store.isUnlocked)
        XCTAssertFalse(defaults.bool(forKey: ProfileUnlockStore.cachedUnlockKey))
    }
}
