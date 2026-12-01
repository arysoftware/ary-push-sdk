import XCTest
@testable import ARYPush

/// A Firebase Messaging stand-in: the tests decide whether it is linked and which token it holds.
final class FakeFirebaseMessaging: FirebaseMessagingBridge {
    var isLinked = true
    var token: String?
    private(set) var suppliedAPNsTokens: [Data] = []
    let tokenRefreshedNotification = Notification.Name("tests.fake-fcm-token-refreshed")

    func currentToken() -> String? { token }
    func supplyAPNsTokenIfMissing(_ deviceToken: Data) { suppliedAPNsTokens.append(deviceToken) }
}

final class TokenManagerFirebaseTests: XCTestCase {

    private var storage: StorageManager!
    private var firebase: FakeFirebaseMessaging!
    private var useFirebase = true
    private var changes: [(String, PushProvider)] = []
    private var manager: TokenManager!

    private let apnsBytes = Data([0xAB, 0xCD, 0x01])

    override func setUp() {
        super.setUp()
        storage = makeTestStorage()
        firebase = FakeFirebaseMessaging()
        useFirebase = true
        changes = []
        manager = TokenManager(
            storage: storage,
            firebase: { [unowned self] () -> FirebaseMessagingBridge? in
                self.useFirebase ? self.firebase : nil
            }
        ) { [unowned self] token, provider in
            self.changes.append((token, provider))
        }
    }

    func testFirstFCMTokenIsReadFromFirebase() {
        firebase.token = "fcm-1"
        XCTAssertEqual(manager.syncWithFirebase(), "fcm-1")
        XCTAssertEqual(manager.currentToken, "fcm-1")
        XCTAssertEqual(manager.provider, .fcm)
        XCTAssertEqual(changes.map(\.0), ["fcm-1"])
    }

    func testStaleStoredTokenIsReplacedWithFirebasesCurrentToken() {
        firebase.token = "fcm-old"
        manager.syncWithFirebase()
        firebase.token = "fcm-new"   // rotated while the app was not running

        XCTAssertEqual(manager.syncWithFirebase(), "fcm-new")
        XCTAssertEqual(manager.currentToken, "fcm-new")
        XCTAssertEqual(changes.map(\.0), ["fcm-old", "fcm-new"])
    }

    func testUnchangedTokenSendsNothing() {
        firebase.token = "fcm-1"
        manager.syncWithFirebase()
        manager.syncWithFirebase()
        manager.syncWithFirebase()
        XCTAssertEqual(changes.count, 1)
    }

    func testFirebaseWithoutATokenKeepsTheStoredOne() {
        firebase.token = "fcm-1"
        manager.syncWithFirebase()
        firebase.token = nil   // Firebase not configured yet on this launch

        XCTAssertEqual(manager.syncWithFirebase(), "fcm-1")
        XCTAssertEqual(manager.currentToken, "fcm-1")
        XCTAssertEqual(changes.count, 1)
    }

    func testTheAnnouncedTokenWinsOverTheCachedOne() {
        firebase.token = "fcm-cached"
        XCTAssertEqual(manager.syncWithFirebase(announced: "fcm-announced"), "fcm-announced")
        XCTAssertEqual(manager.currentToken, "fcm-announced")
    }

    func testAPNsTokenIsNotSentWhenFirebaseIsLinked() {
        manager.handleAPNsToken(apnsBytes)

        XCTAssertEqual(manager.apnsToken, "abcd01")
        XCTAssertNil(manager.currentToken)
        XCTAssertTrue(changes.isEmpty)
        XCTAssertEqual(firebase.suppliedAPNsTokens, [apnsBytes])
    }

    func testAPNsTokenArrivalPicksUpTheFCMToken() {
        firebase.token = "fcm-1"
        manager.handleAPNsToken(apnsBytes)
        XCTAssertEqual(manager.currentToken, "fcm-1")
        XCTAssertEqual(manager.provider, .fcm)
    }

    func testAnAppThatRegisteredAPNsBeforeMovesToFCM() {
        useFirebase = false
        manager.handleAPNsToken(apnsBytes)
        XCTAssertEqual(manager.provider, .apns)

        useFirebase = true   // updated SDK, Firebase linked
        firebase.token = "fcm-1"
        manager.syncWithFirebase()

        XCTAssertEqual(manager.currentToken, "fcm-1")
        XCTAssertEqual(manager.provider, .fcm)
        XCTAssertEqual(changes.map(\.1), [.apns, .fcm])
    }

    func testWithoutFirebaseTheAPNsTokenIsUsed() {
        useFirebase = false
        manager.handleAPNsToken(apnsBytes)
        XCTAssertEqual(manager.currentToken, "abcd01")
        XCTAssertEqual(manager.provider, .apns)
        XCTAssertEqual(manager.syncWithFirebase(), "abcd01")   // no Firebase: nothing to replace
        XCTAssertEqual(changes.count, 1)
    }

    func testAHostThatStillCallsSetFCMTokenSendsNothingExtra() {
        firebase.token = "fcm-1"
        manager.syncWithFirebase()
        manager.handleFCMToken("fcm-1")   // the app's own MessagingDelegate forwarding
        XCTAssertEqual(changes.count, 1)
    }

    func testRuntimeBridgeWithoutFirebaseIsInert() {
        // The test bundle does not link Firebase: the real bridge must report that and do nothing.
        let bridge = RuntimeFirebaseMessagingBridge()
        XCTAssertFalse(bridge.isLinked)
        XCTAssertNil(bridge.currentToken())
        bridge.supplyAPNsTokenIfMissing(apnsBytes)
    }

    func testTokenSourceDefaultsToAutomatic() {
        XCTAssertEqual(ARYPushConfig().tokenSource, .automatic)
        XCTAssertEqual(ARYPushConfig(tokenSource: .apns).tokenSource, .apns)
    }
}
