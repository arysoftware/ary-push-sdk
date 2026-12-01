import Foundation
import UIKit
import UserNotifications

/// The engine behind the ``ARYPush`` facade.
///
/// Everything stateful lives here exactly once. The facade is a thin, nil-safe wrapper so that
/// the public API can never be the thing that owns state, and so that a host application calling
/// an API before initialization gets a logged warning rather than a crash.
///
/// Two independent halves meet in this class and are deliberately not allowed to depend on each
/// other: the **push engine** (APNs, presentation, events) and **backend synchronisation**
/// (queue, REST). Nothing in the push path awaits the sync path, which is why a backend outage
/// cannot stop a notification being received, displayed or opened.
final class PushCore {

    static let platform = "ios"

    private static let lock = NSLock()
    private static var core: PushCore?

    /// The live core, or nil when the SDK has never been initialized in this process.
    static var instance: PushCore? {
        lock.lock()
        defer { lock.unlock() }
        return core
    }

    static var isInitialized: Bool { instance != nil }

    private(set) var config: ARYPushConfig

    let storage: StorageManager
    let device: DeviceInfoProvider
    let installationManager: InstallationManager
    let permissionManager: PermissionManager
    let notificationPreference: NotificationPreference
    let dispatcher: NotificationEventDispatcher
    let appState: AppStateTracker

    private let deduplication: DeduplicationManager
    private let queue: PendingOperationQueue
    private let connectivity: ConnectivityMonitor

    private(set) var syncManager: SyncManager!
    private(set) var tokenManager: TokenManager!
    private(set) var userManager: UserManager!
    private(set) var tagManager: TagManager!
    private(set) var topicManager: TopicManager!
    private(set) var eventManager: EventManager!

    private var backend: PushBackend = NoopPushBackend.shared
    private var restClient: RestClient?
    private var notificationProxy: NotificationCenterDelegateProxy?
    private var foregroundObserver: NSObjectProtocol?
    private var firebaseTokenObserver: NSObjectProtocol?

    /// Firebase Messaging, reached at runtime. Replaceable in tests.
    static var firebaseBridge: FirebaseMessagingBridge = RuntimeFirebaseMessagingBridge.shared

    /// Firebase Messaging when the configuration and the application call for FCM tokens.
    var firebaseForTokens: FirebaseMessagingBridge? {
        configLock.lock()
        let source = config.tokenSource
        configLock.unlock()
        let bridge = Self.firebaseBridge
        return source == .automatic && bridge.isLinked ? bridge : nil
    }

    private let configLock = NSLock()

    /// True from an early start that expects the host's configuration to follow, until it does.
    ///
    /// The Flutter plugin starts the SDK before Dart runs, so that a tap which launched the app
    /// is not lost, and Dart's `initialize()` only reconfigures it a moment later. A link opened
    /// in between would be routed without the host's `universalLinkDomains`, and so sent to
    /// Safari; it is held here instead. Main thread only.
    private var awaitingHostConfiguration = false
    private var heldLaunchURL: URL?

    /// How long a held link waits for the host's configuration before it is opened regardless,
    /// so an application that never calls `initialize()` from Dart still gets its link.
    static let hostConfigurationTimeout: TimeInterval = 5

    private init(config: ARYPushConfig, storage: StorageManager, bundle: Bundle) {
        self.config = config
        self.storage = storage
        self.device = DeviceInfoProvider(bundle: bundle)
        self.installationManager = InstallationManager(storage: storage)
        self.permissionManager = PermissionManager(storage: storage)
        self.notificationPreference = NotificationPreference(storage: storage)
        self.dispatcher = NotificationEventDispatcher(storage: storage)
        self.appState = AppStateTracker()
        self.deduplication = DeduplicationManager(
            storage: storage,
            maxSize: config.deduplicationCacheSize
        )
        self.queue = PendingOperationQueue(storage: storage)

        var requestSync: (() -> Void)?
        self.connectivity = ConnectivityMonitor { requestSync?() }

        self.syncManager = SyncManager(
            queue: queue,
            storage: storage,
            isOnline: { [connectivity] in connectivity.isOnline },
            retryManager: RetryManager(config: config.retry),
            backendProvider: { [weak self] in self?.backend ?? NoopPushBackend.shared },
            installationProvider: { [weak self] in self?.buildInstallation() },
            environmentProvider: { [weak self] in self?.environmentKey }
        )
        requestSync = { [weak self] in self?.syncManager.requestSync() }

        self.tokenManager = TokenManager(
            storage: storage,
            firebase: { [weak self] in self?.firebaseForTokens }
        ) { [weak self] token, provider in
            self?.syncManager.enqueueTokenUpdate(token: token, provider: provider)
        }
        self.userManager = UserManager(storage: storage) { [weak self] userId in
            guard let self else { return }
            if let userId {
                self.syncManager.enqueueIdentify(userId: userId)
            } else {
                self.syncManager.enqueueLogout()
            }
        }
        self.tagManager = TagManager(
            storage: storage,
            debounce: config.tagSyncDebounce,
            onTagsChanged: { [weak self] tags in self?.syncManager.enqueueTagUpdate(tags) },
            onTagsRemoved: { [weak self] keys, all in
                self?.syncManager.enqueueTagRemoval(keys: keys, all: all)
            }
        )
        self.topicManager = TopicManager(storage: storage) { [weak self] topics in
            self?.syncManager.enqueueTopicUpdate(topics)
        }
        self.eventManager = EventManager { [weak self] event in
            self?.syncManager.enqueueEvent(event)
        }
    }
}

// MARK: - Lifecycle

extension PushCore {

    /// Creates the core, or reconfigures the existing one.
    ///
    /// Idempotent and thread-safe, which matters more than it sounds: a silent notification, a
    /// notification tap and the host application's own `didFinishLaunching` can all reach this
    /// within milliseconds of each other on a cold start. Exactly one core, one set of listeners,
    /// one installation id and one event stream must come out of that race.
    @discardableResult
    static func initialize(
        config: ARYPushConfig?,
        explicit: Bool,
        storage: StorageManager = StorageManager(),
        bundle: Bundle = .main
    ) -> PushCore {
        lock.lock()
        if let existing = core {
            lock.unlock()
            if explicit, let config {
                existing.reconfigure(config)
            } else {
                PushLogger.debug("initialize() called again; existing instance reused")
            }
            return existing
        }

        let effective = config ?? InfoPlistConfigReader.read(bundle: bundle)
        let created = PushCore(config: effective, storage: storage, bundle: bundle)
        core = created
        lock.unlock()

        created.start()
        return created
    }

    /// Guarantees a core exists, without requiring the host application to have run yet.
    ///
    /// This is what makes silent notifications and terminated-state taps work: iOS starts the
    /// process for the SDK's own callbacks, and none of them can assume host code has executed.
    /// Configuration comes from `Info.plist` in that case.
    @discardableResult
    static func ensureInitialized() -> PushCore {
        instance ?? initialize(config: nil, explicit: false)
    }

    /// Starts the SDK from `Info.plist` now, and holds any notification link until the host's
    /// own configuration arrives through ``ARYPush/initialize(_:)``.
    ///
    /// For a bridge -- the Flutter plugin -- that must start the SDK before the host's code has
    /// run, and knows the host will configure it moments later.
    @MainActor
    static func initializeAwaitingHostConfiguration() {
        let core = initialize(config: nil, explicit: false)
        core.awaitingHostConfiguration = true
        DispatchQueue.main.asyncAfter(deadline: .now() + hostConfigurationTimeout) { [weak core] in
            guard let core, core.awaitingHostConfiguration else { return }
            PushLogger.warn("No configuration from the host yet; opening any held notification link")
            core.hostConfigurationArrived()
        }
    }

    /// Ends the wait for the host's configuration and opens a link held during it.
    @MainActor
    private func hostConfigurationArrived() {
        awaitingHostConfiguration = false
        guard let url = heldLaunchURL else { return }
        heldLaunchURL = nil
        PushLogger.info("Opening the notification link held until the app's configuration arrived")
        route(url)
    }

    /// Drops the singleton. Test-only: production code has no reason to tear the SDK down.
    static func resetForTesting() {
        lock.lock()
        let existing = core
        core = nil
        lock.unlock()
        existing?.shutdown()
    }

    /// Brings the SDK up.
    ///
    /// Ordering is chosen so the cheap, always-correct work happens immediately (logger,
    /// delegates, installation id) and everything that can block (network, permission queries)
    /// is deferred. `initialize()` must never make an application's launch slower.
    private func start() {
        PushLogger.configure(enabled: config.enableLogging, level: config.logLevel)
        PushLogger.info("Initialization started")

        applyBackend(config)
        connectivity.start()
        installProxies()
        observeForeground()
        observeFirebaseToken()

        // Before anything is synchronised: a stored token Firebase has since replaced must not
        // be sent again.
        if firebaseForTokens != nil {
            tokenManager.syncWithFirebase()
        }

        let installationId = installationManager.installationId
        PushLogger.info("Installation ID loaded")

        permissionManager.status { [weak self] status in
            guard let self else { return }
            PushLogger.info("Permission status: \(status.rawValue)")

            if self.permissionManager.recordStatusChange(status) {
                self.syncManager.enqueuePermissionUpdate(
                    enabled: self.notificationPreference.effective(osAuthorized: status.isAuthorized)
                )
            }

            if status.isAuthorized, self.config.autoRegisterForRemoteNotifications {
                // Registering before authorization is pointless: iOS will not issue a token.
                Task { @MainActor in self.tokenManager.registerForRemoteNotifications() }
            }

            self.syncManager.registerInstallationIfChanged()
            self.syncManager.requestSync()

            if self.config.autoRequestPermission, status == .notDetermined {
                self.requestPermission(options: self.config.authorizationOptions) { _ in }
            }
        }

        PushLogger.info("Initialization complete (installation=\(installationId))")
    }

    /// Applies a configuration supplied after the SDK was already running.
    ///
    /// The common cause is an application that lets `Info.plist` bring the SDK up and then calls
    /// `initialize(_:)` once it knows which environment it is in. Managers and listeners are
    /// preserved; only configuration-derived components are rebuilt.
    func reconfigure(_ newConfig: ARYPushConfig) {
        configLock.lock()
        let previous = config
        config = newConfig
        configLock.unlock()

        PushLogger.configure(enabled: newConfig.enableLogging, level: newConfig.logLevel)
        PushLogger.info("Reconfigured")
        Task { @MainActor in self.hostConfigurationArrived() }

        let backendChanged = previous.backend?.normalizedBaseURL != newConfig.backend?.normalizedBaseURL
            || previous.backend?.applicationId != newConfig.backend?.applicationId
            || previous.backend?.projectId != newConfig.backend?.projectId
            || previous.customBackend !== newConfig.customBackend
            || previous.authProvider !== newConfig.authProvider

        if backendChanged {
            applyBackend(newConfig)
            // Not forced: the environment is part of the registration hash, so a new server or
            // project registers on its own, while reconfiguring into the environment this
            // installation is already registered with -- what a Flutter application does on
            // every launch -- sends nothing.
            syncManager.registerInstallationIfChanged()
        }
        syncManager.requestSync()
    }

    /// Identity of the backend in use, or `nil` when there is none to synchronise with.
    ///
    /// Only what decides where the installation is stored counts: base URL, project and
    /// application. The bearer token is deliberately excluded, so rotating it re-registers nothing.
    private var environmentKey: String? {
        if backend === NoopPushBackend.shared { return nil }
        configLock.lock()
        let backendConfig = config.backend
        configLock.unlock()
        guard let backendConfig else { return Self.customBackendEnvironment }
        return [
            backendConfig.normalizedBaseURL,
            backendConfig.projectId ?? "",
            backendConfig.applicationId ?? ""
        ].joined(separator: "|")
    }

    /// Environment of a host-supplied ``PushBackend``, which has no URL or project to name.
    private static let customBackendEnvironment = "custom"

    /// Chooses the backend for a configuration.
    ///
    /// A custom backend wins; a REST configuration builds a transport; anything else runs
    /// server-less. A transport that cannot be built degrades to ``NoopPushBackend`` rather than
    /// failing initialization, because a bad base URL must not cost the application its push.
    private func applyBackend(_ target: ARYPushConfig) {
        restClient?.close()
        restClient = nil

        if let custom = target.customBackend {
            backend = custom
            PushLogger.info("Using a host-supplied PushBackend implementation")
            return
        }

        guard let backendConfig = target.backend else {
            backend = NoopPushBackend.shared
            PushLogger.info("No backend configured; running without server synchronisation")
            return
        }

        let client = URLSessionRestClient(
            backendConfig: backendConfig,
            networkConfig: target.network,
            retryConfig: target.retry,
            authProvider: target.authProvider,
            device: device,
            installationIdProvider: { [storage] in
                // Read without creating: header construction must never be what generates the
                // installation id.
                storage.string(StorageManager.Keys.installationId)
            }
        )
        restClient = client
        backend = RestPushBackend(
            client: client,
            config: backendConfig,
            installationProvider: { [weak self] in self?.buildInstallation() }
        )
    }

    /// Re-samples OS-owned state every time the application comes forward.
    ///
    /// Neither "the user switched notifications off in Settings" nor "the host installed its own
    /// notification delegate" has a callback, so both are checked here instead of assumed.
    private func observeForeground() {
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshOnForeground()
        }
    }

    /// Follows Firebase's token announcements, so a new FCM token -- the first one, or a rotation
    /// -- reaches the backend without the host forwarding it.
    private func observeFirebaseToken() {
        let bridge = Self.firebaseBridge
        guard bridge.isLinked else { return }
        firebaseTokenObserver = NotificationCenter.default.addObserver(
            forName: bridge.tokenRefreshedNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let self, self.firebaseForTokens != nil else { return }
            self.tokenManager.syncWithFirebase(announced: notification.object as? String)
            self.syncManager.registerInstallationIfChanged()
        }
    }

    /// Flushes pending work and releases resources. Used by tests and by Flutter engine teardown.
    func shutdown() {
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
            self.foregroundObserver = nil
        }
        if let firebaseTokenObserver {
            NotificationCenter.default.removeObserver(firebaseTokenObserver)
            self.firebaseTokenObserver = nil
        }
        tagManager.flushNow()
        connectivity.stop()
        backend.close()
        restClient?.close()
        dispatcher.clearListeners()
        PushLogger.info("SDK shut down")
    }
}

// MARK: - Delegate installation

private extension PushCore {

    func installProxies() {
        if config.proxyNotificationCenterDelegate {
            installNotificationCenterProxy()
        } else {
            PushLogger.info(
                "Notification delegate proxying is disabled; forward willPresent and didReceive "
                    + "to ARYPush yourself. See docs/IOS.md."
            )
        }

        guard config.proxyApplicationDelegate else {
            PushLogger.info(
                "App delegate proxying is disabled; forward the remote-notification callbacks to "
                    + "ARYPush yourself. See docs/IOS.md."
            )
            return
        }

        let proxy = AppDelegateProxy.shared
        proxy.onAPNsToken = { [weak self] token in self?.handleAPNsToken(token) }
        proxy.onRegistrationFailure = { [weak self] error in
            self?.tokenManager.handleRegistrationFailure(error)
        }
        proxy.onRemoteNotification = { [weak self] userInfo in
            self?.handleRemoteNotification(userInfo: userInfo)
        }
        Task { @MainActor in proxy.install() }
    }

    func installNotificationCenterProxy() {
        let center = UNUserNotificationCenter.current()
        let existing = center.delegate

        if let existing, existing === notificationProxy { return }

        let proxy = NotificationCenterDelegateProxy(
            previous: existing,
            onWillPresent: { [weak self] notification in
                self?.handleWillPresent(notification) ?? []
            },
            onDidReceive: { [weak self] response in
                self?.handleDidReceive(response)
            }
        )
        notificationProxy = proxy
        center.delegate = proxy

        if existing != nil {
            PushLogger.info(
                "An existing notification delegate was found and is being forwarded to; its "
                    + "notifications, deep links and analytics continue to work unchanged"
            )
        }
    }

    /// Re-captures a delegate the host installed after the SDK started.
    ///
    /// A host that assigns `UNUserNotificationCenter.current().delegate` in a view controller,
    /// or after an async setup step, would otherwise silently displace the proxy and stop the
    /// SDK from seeing anything.
    func recaptureNotificationDelegateIfNeeded() {
        guard config.proxyNotificationCenterDelegate, let proxy = notificationProxy else { return }
        let current = UNUserNotificationCenter.current().delegate
        guard current !== proxy else { return }

        PushLogger.warn(
            "The notification delegate was replaced after initialization; re-installing the "
                + "forwarding proxy so both the SDK and the host keep receiving callbacks"
        )
        proxy.setPreviousDelegate(current)
        UNUserNotificationCenter.current().delegate = proxy
    }
}

// MARK: - Notification handling

extension PushCore {

    /// Decides how a foreground notification is presented.
    ///
    /// Returning an empty option set is how the SDK suppresses its own banner; the proxy still
    /// unions this with whatever the host delegate asks for, so the host can never be silenced.
    ///
    /// Deduplication decides only whether the *event* is dispatched, never whether the banner
    /// shows. A push carrying `content-available` reaches `didReceiveRemoteNotification` first,
    /// which marks it seen, so gating the banner on it made exactly those notifications vanish
    /// whenever the application was open. iOS asks here once per notification it would display,
    /// so answering it every time cannot show one twice.
    func handleWillPresent(_ notification: UNNotification) -> UNNotificationPresentationOptions {
        let parsed = NotificationParser.parse(notification: notification, wasForeground: true)
        let isNew = deduplication.markSeenIfNew(parsed.id)

        switch config.foregroundDisplay {
        case .suppress:
            PushLogger.debug("Foreground policy is suppress; message \(parsed.id) dropped")
            return []
        case .eventOnly:
            if isNew { dispatch(received: parsed, foreground: true) }
            return []
        case .show:
            if isNew { dispatch(received: parsed, foreground: true) }
            guard notificationPreference.enabledByUser else {
                PushLogger.debug("Notifications are turned off in the app; message \(parsed.id) not shown")
                return []
            }
            PushLogger.info("Foreground notification intercepted. Displaying native banner.")
            return Self.foregroundPresentationOptions
        }
    }

    /// Handles a notification tap, including one that launched the process.
    func handleDidReceive(_ response: UNNotificationResponse) {
        let actionId = response.actionIdentifier == UNNotificationDefaultActionIdentifier
            ? nil
            : response.actionIdentifier

        // A dismissal is not an open. Reporting it as one would inflate engagement and, worse,
        // send the user somewhere they did not ask to go.
        guard response.actionIdentifier != UNNotificationDismissActionIdentifier else {
            PushLogger.debug("Notification dismissed, not opened")
            return
        }
        PushLogger.info("Notification tap intercepted. Parsing link keys.")

        let parsed = NotificationParser.parse(
            notification: response.notification,
            wasForeground: appState.isForeground,
            actionId: actionId
        )

        // Opens are deduplicated separately from receipts, and keyed on the action, so tapping
        // the body and then an action button are two events but a redelivered response is not.
        guard deduplication.markSeenIfNew("open:\(parsed.id):\(actionId ?? "")") else { return }

        dispatcher.dispatchOpened(parsed)
        eventManager.trackNotificationOpened(id: parsed.id, actionId: actionId)
        openLaunchURL(parsed)
    }

    /// Opens the notification's destination, if it has one.
    ///
    /// A payload carrying `url`, `deep_link`, `link` or `launch_url` is opened automatically;
    /// anything else leaves navigation to the host, exactly as before.
    ///
    /// A link on one of the application's own Universal Link hosts is delivered to it directly,
    /// because iOS sends an app's own Universal Link to Safari when that app is the one opening
    /// it. Everything else goes to the system: a scheme the application registers comes back to
    /// it, another app's Universal Link opens that app, and a plain web link opens in Safari.
    private func openLaunchURL(_ notification: PushNotification) {
        // Only a tap on the notification itself opens the link. An action button means something
        // specific the host defined -- "Track", "Snooze", "Dismiss" -- and sending every one of
        // them to the same URL would be wrong; those stay purely host-handled through the event.
        guard notification.actionId == nil else { return }
        guard let raw = notification.launchURL else { return }
        guard let url = URL(string: raw), url.scheme?.isEmpty == false else {
            // Without a scheme there is nothing for iOS to resolve, and guessing one would send
            // the user somewhere the payload never asked for.
            PushLogger.warn("Notification launch URL is not an absolute URL; ignoring it")
            return
        }

        Task { @MainActor in
            if self.awaitingHostConfiguration {
                PushLogger.info("Holding the notification link until the app's configuration arrives")
                self.heldLaunchURL = url
                return
            }
            self.route(url)
        }
    }

    /// Sends `url` to the application itself when it is one of its own Universal Links, and to
    /// the system otherwise. Reads the configuration at the moment of routing, not of the tap.
    @MainActor
    private func route(_ url: URL) {
        PushLogger.info("Attempting internal AppLink/Universal Link routing for URL: \(url.absoluteString)")

        let ownDomains = config.universalLinkDomains + InfoPlistConfigReader.universalLinkDomains()
        if Self.isUniversalLink(url, ownedBy: ownDomains), Self.continueInApplication(url) {
            return
        }

        // No canOpenURL check first: it answers false for any scheme missing from
        // LSApplicationQueriesSchemes -- including the application's own -- so it blocked
        // exactly the deep links this exists to open. open() reports failure itself.
        UIApplication.shared.open(url, options: [:]) { opened in
            if opened {
                PushLogger.debug("Notification link opened by the system")
            } else {
                PushLogger.warn("Nothing on this device could open the notification link")
            }
        }
    }

    /// Whether `url` is an https or http link on one of `domains`, where `*.example.com` also
    /// matches `example.com` and every subdomain of it.
    static func isUniversalLink(_ url: URL, ownedBy domains: [String]) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host?.lowercased(), !host.isEmpty
        else { return false }

        return domains.contains { entry in
            var domain = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            // Accept the entitlement's own spelling, "applinks:example.com", as well.
            if domain.hasPrefix("applinks:") { domain.removeFirst("applinks:".count) }
            guard !domain.isEmpty else { return false }
            if domain.hasPrefix("*.") {
                let base = String(domain.dropFirst(2))
                return host == base || host.hasSuffix("." + base)
            }
            return host == domain
        }
    }

    /// Hands a Universal Link to the application exactly as iOS would for a tap in another app:
    /// as a web-browsing `NSUserActivity` through `continue userActivity`.
    ///
    /// Exactly one delegate is called, the one iOS itself would call: the scene delegate in a
    /// scene-based application, the app delegate otherwise. Calling both delivered the link twice,
    /// because Flutter's app delegate hands it to plugins such as app_links and still answers
    /// false, and its scene delegate then hands it to them again. A scene delegate cannot report
    /// back, so implementing the callback is taken as handling it.
    ///
    /// - Returns: false when nothing in the application takes the link, so the caller can still
    ///   open it in the browser rather than drop it.
    @MainActor
    static func continueInApplication(_ url: URL) -> Bool {
        let activity = NSUserActivity(activityType: NSUserActivityTypeBrowsingWeb)
        activity.webpageURL = url
        let application = UIApplication.shared

        let scenes = application.connectedScenes
        let scene = scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive }
            ?? scenes.first
        if let scene, let delegate = scene.delegate {
            guard delegate.responds(to: #selector(UISceneDelegate.scene(_:continue:))) else {
                PushLogger.warn(
                    "The scene delegate does not handle continue userActivity; opening the link in the browser"
                )
                return false
            }
            delegate.scene?(scene, continue: activity)
            PushLogger.debug("Universal Link delivered to the scene delegate")
            return true
        }

        if let delegate = application.delegate,
           delegate.responds(
               to: #selector(UIApplicationDelegate.application(_:continue:restorationHandler:))
           ),
           delegate.application?(application, continue: activity, restorationHandler: { _ in }) == true {
            PushLogger.debug("Universal Link delivered to the app delegate")
            return true
        }

        PushLogger.warn(
            "Nothing in the application handles continue userActivity; opening the link in the browser"
        )
        return false
    }

    /// Handles a silent or background remote notification.
    func handleRemoteNotification(userInfo: [AnyHashable: Any]) {
        let foreground = appState.isForeground
        let parsed = NotificationParser.parse(userInfo: userInfo, wasForeground: foreground)

        guard deduplication.markSeenIfNew(parsed.id) else { return }
        guard config.foregroundDisplay != .suppress || !foreground else { return }

        dispatch(received: parsed, foreground: foreground)
    }

    /// Applies the in-app notification switch.
    ///
    /// The choice is stored first, so it holds even if the backend is unreachable; the backend is
    /// then told through the durable queue -- the toggle endpoint when what it should know actually
    /// changed, and a registration update, which carries `notificationsEnabled` too.
    func setNotificationsEnabled(_ enabled: Bool) {
        let osAuthorized = storage.string(StorageManager.Keys.lastPermissionState)
            .map { PushPermissionStatus(rawValue: $0)?.isAuthorized ?? false } ?? false
        let before = notificationPreference.effective(osAuthorized: osAuthorized)
        guard notificationPreference.setEnabledByUser(enabled) else {
            PushLogger.debug("Notifications already \(enabled ? "enabled" : "disabled") in the app")
            return
        }
        PushLogger.info("Notifications \(enabled ? "enabled" : "disabled") in the app")
        let after = notificationPreference.effective(osAuthorized: osAuthorized)
        if after != before {
            syncManager.enqueuePermissionUpdate(enabled: after)
        }
        syncManager.registerInstallationIfChanged()
    }

    /// Records the APNs device token and re-registers when it changed.
    func handleAPNsToken(_ deviceToken: Data) {
        tokenManager.handleAPNsToken(deviceToken)
        syncManager.registerInstallationIfChanged()
    }

    /// Records an FCM token supplied by a host application that uses Firebase Messaging.
    func handleFCMToken(_ token: String) {
        tokenManager.handleFCMToken(token)
        syncManager.registerInstallationIfChanged()
    }

    private func dispatch(received notification: PushNotification, foreground: Bool) {
        dispatcher.dispatchReceived(notification)
        eventManager.trackNotificationReceived(id: notification.id, foreground: foreground)
    }

    /// Presentation options for a foreground notification.
    ///
    /// `.banner` and `.list` on iOS 14+, `.alert` before that; `.alert` is deprecated but is the
    /// only option older systems understand.
    static var foregroundPresentationOptions: UNNotificationPresentationOptions {
        if #available(iOS 14.0, *) {
            return [.banner, .list, .sound, .badge]
        } else {
            return [.alert, .sound, .badge]
        }
    }
}

// MARK: - Operations

extension PushCore {

    func requestPermission(
        options: UNAuthorizationOptions,
        completion: @escaping (PushPermissionStatus) -> Void
    ) {
        permissionManager.request(options: options) { [weak self] status in
            guard let self else {
                completion(status)
                return
            }

            if self.permissionManager.recordStatusChange(status) {
                self.syncManager.enqueuePermissionUpdate(
                    enabled: self.notificationPreference.effective(osAuthorized: status.isAuthorized)
                )
            }

            if status.isAuthorized {
                // A device that just became reachable is worth registering immediately.
                Task { @MainActor in self.tokenManager.registerForRemoteNotifications() }
                self.syncManager.registerInstallationIfChanged()
            }
            completion(status)
        }
    }

    /// Adds this installation to a segment, or removes it, completing on the main actor exactly
    /// once with whether the server accepted the change.
    ///
    /// Deliberately not queued: this is an explicit request whose outcome the caller wants to
    /// know, and a durable queue would have to report success before the server had agreed.
    func setSegmentSubscription(
        _ segmentId: String,
        subscribe: Bool,
        completion: @escaping (Bool) -> Void
    ) {
        let installation = buildInstallation()
        let currentBackend = backend
        Task {
            let result = subscribe
                ? await currentBackend.subscribeToSegment(segmentId: segmentId, installation: installation)
                : await currentBackend.unsubscribeFromSegment(segmentId: segmentId, installation: installation)
            let accepted = result.isSuccess
            if accepted {
                PushLogger.info(
                    subscribe ? "Subscribed to segment \(segmentId)" : "Unsubscribed from segment \(segmentId)"
                )
            } else {
                PushLogger.warn(
                    "Could not \(subscribe ? "subscribe to" : "unsubscribe from") segment \(segmentId)"
                )
            }
            await MainActor.run { completion(accepted) }
        }
    }

    /// Reads the project's segment list from the backend.
    ///
    /// Deliberately not cached: the list changes on the server, and a stale cached list is worse
    /// than a fresh call the caller chose to make.
    func fetchSegments(completion: @escaping ([Segment]) -> Void) {
        let installationId = installationManager.installationId
        let currentBackend = backend
        Task {
            let result = await currentBackend.getSegments(installationId: installationId)
            if !result.isSuccess {
                PushLogger.warn("Segment lookup failed; reporting an empty list")
            }
            let segments = result.value ?? []
            await MainActor.run { completion(segments) }
        }
    }

    /// Assembles the record the backend stores for this device.
    func buildInstallation() -> Installation {
        configLock.lock()
        let current = config
        configLock.unlock()

        let collect = current.collectDeviceInfo
        let authorized = storage.string(StorageManager.Keys.lastPermissionState)
            .map { PushPermissionStatus(rawValue: $0)?.isAuthorized ?? false } ?? false

        return Installation(
            id: installationManager.installationId,
            applicationId: current.backend?.applicationId,
            platform: PushCore.platform,
            provider: tokenManager.provider,
            pushToken: tokenManager.currentToken,
            userId: userManager.userId,
            appVersion: device.appVersion,
            appBuild: device.appBuild,
            sdkVersion: device.sdkVersion,
            osVersion: collect ? device.osVersion : nil,
            deviceModel: collect ? device.deviceModel : nil,
            locale: collect ? device.locale : nil,
            timezone: collect ? device.timezone : nil,
            notificationsEnabled: notificationPreference.effective(osAuthorized: authorized)
        )
    }

    /// Re-checks state the OS can change behind the SDK's back.
    ///
    /// Called when the application becomes active: the user may have switched notifications off
    /// in Settings, and the host may have installed its own notification delegate in the
    /// meantime. Neither event has a callback, so both are sampled.
    func refreshOnForeground() {
        recaptureNotificationDelegateIfNeeded()
        if firebaseForTokens != nil {
            tokenManager.syncWithFirebase()
            syncManager.registerInstallationIfChanged()
        }
        permissionManager.status { [weak self] status in
            guard let self else { return }
            if self.permissionManager.recordStatusChange(status) {
                self.syncManager.enqueuePermissionUpdate(
                    enabled: self.notificationPreference.effective(osAuthorized: status.isAuthorized)
                )
                self.syncManager.registerInstallationIfChanged()
            }
            self.syncManager.requestSync()
        }
    }
}
