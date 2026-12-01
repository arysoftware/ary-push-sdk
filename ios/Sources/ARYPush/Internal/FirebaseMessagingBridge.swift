import Foundation

/// What the SDK needs from Firebase Messaging, without linking against it.
///
/// The package deliberately has no dependencies (see `Package.swift`), so it must not import
/// FirebaseMessaging. When the host application links Firebase Messaging, its Objective-C classes
/// are present at runtime and the SDK reads the FCM registration token from them directly: the
/// host no longer has to forward `messaging(_:didReceiveRegistrationToken:)` itself.
protocol FirebaseMessagingBridge: AnyObject {

    /// Firebase Messaging is linked into the application.
    ///
    /// True even before `FirebaseApp.configure()` has run: it decides that FCM, not APNs, is the
    /// token the backend should use, and the FCM token itself follows once Firebase is ready.
    var isLinked: Bool { get }

    /// The current FCM registration token, or `nil` while Firebase is not configured or has not
    /// issued one yet. Never asks the network and never blocks.
    func currentToken() -> String?

    /// Hands Firebase the APNs device token when it does not have one yet.
    ///
    /// Firebase normally receives it through its own app-delegate swizzling; an application that
    /// turned swizzling off would otherwise never get an FCM token on a real device.
    func supplyAPNsTokenIfMissing(_ deviceToken: Data)

    /// Posted by Firebase whenever it issues a token, including the first one. The notification's
    /// `object` is the new token.
    var tokenRefreshedNotification: Notification.Name { get }
}

/// Reaches Firebase Messaging through the Objective-C runtime.
///
/// Every name used here is part of Firebase's public Objective-C API (`FIRMessaging.h`), except
/// `+[FIRApp isDefaultAppConfigured]`, which is checked with `responds(to:)` before use. It exists
/// because `+[FIRMessaging messaging]` before `FirebaseApp.configure()` logs an error in the host
/// application's console; when it is missing the bridge simply waits for the refresh notification.
final class RuntimeFirebaseMessagingBridge: FirebaseMessagingBridge {

    static let shared = RuntimeFirebaseMessagingBridge()

    /// `FIRMessagingRegistrationTokenRefreshedNotification`.
    let tokenRefreshedNotification = Notification.Name("com.firebase.messaging.notif.fcm-token-refreshed")

    private let messagingClass: AnyClass? = NSClassFromString("FIRMessaging")
    private let appClass: AnyClass? = NSClassFromString("FIRApp")

    var isLinked: Bool { messagingClass != nil }

    func currentToken() -> String? {
        guard let messaging = messagingInstance() else { return nil }
        guard let token = messaging.value(forKey: "FCMToken") as? String, !token.isEmpty else {
            return nil
        }
        return token
    }

    func supplyAPNsTokenIfMissing(_ deviceToken: Data) {
        guard let messaging = messagingInstance() else { return }
        if messaging.value(forKey: "APNSToken") as? Data == nil {
            messaging.setValue(deviceToken, forKey: "APNSToken")
            PushLogger.debug("Passed the APNs token to Firebase Messaging")
        }
    }

    /// `[FIRMessaging messaging]`, once Firebase is configured.
    private func messagingInstance() -> NSObject? {
        guard let messagingClass, isFirebaseConfigured else { return nil }
        typealias Messaging = @convention(c) (AnyObject, Selector) -> Unmanaged<NSObject>?
        guard let messaging = Self.classMethod(messagingClass, "messaging", as: Messaging.self) else {
            return nil
        }
        return messaging.function(messagingClass as AnyObject, messaging.selector)?.takeUnretainedValue()
    }

    private var isFirebaseConfigured: Bool {
        guard let appClass else { return false }
        typealias IsConfigured = @convention(c) (AnyObject, Selector) -> Bool
        guard let isConfigured = Self.classMethod(appClass, "isDefaultAppConfigured", as: IsConfigured.self) else {
            return false
        }
        return isConfigured.function(appClass as AnyObject, isConfigured.selector)
    }

    /// A class method's implementation, cast to its C signature, or `nil` when the class lacks it.
    private static func classMethod<Function>(
        _ cls: AnyClass,
        _ name: String,
        as type: Function.Type
    ) -> (function: Function, selector: Selector)? {
        let selector = NSSelectorFromString(name)
        guard let method = class_getClassMethod(cls, selector) else { return nil }
        return (unsafeBitCast(method_getImplementation(method), to: type), selector)
    }
}
