import Foundation

private let log = DigiaLogger("analytics")

/// The services that only exist once the SDK is initialized.
///
/// Built once, by `SDKInstance.initialize(_:)`, after `LocalStorageMigrator`
/// has run and the config is known — never before (D1). Collaborators that are
/// needed before `initialize()` (the campaign store, component registry, live
/// test service and network client) are owned by `SDKInstance` instead.
@MainActor
final class SDKServices {
    let identityManager: IdentityManager
    let sessionManager: SessionManager
    let sessionReporter: SessionReporter
    /// The session-and-identity rules; already attached by `init`.
    let sessionIdentityWiring: SessionIdentityWiring
    let analyticsService: AnalyticsService?
    /// Host-app events, on their own queue, cap and upload policy.
    let appEventsService: AppEventsService?
    /// The current user's attributes and server-side context (audience, imports).
    let userContextManager: UserContextManager
    let frequencyManager: FrequencyManager
    let submissionReporter: SubmissionReporter
    let requestHeaders: [String: String]
    /// What every analytics event carries: platform, OS, app and SDK versions.
    let staticContext: [String: Any]

    init(
        config: DigiaConfig,
        storage: LocalStorage,
        networkClient: any NetworkClient,
        clock: @escaping () -> Int64 = SessionManager.systemClock,
        analyticsQueue: any AnalyticsQueueProtocol,
        appEventQueue: any AnalyticsQueueProtocol = MemoryAnalyticsQueue(limit: appEventQueueMaxEvents),
        networkMonitor: any NetworkMonitor = AlwaysOnlineNetworkMonitor(),
        // Its own monitor: a monitor reports to one listener only, so sharing
        // it would leave queued app events deaf to the network coming back.
        appEventNetworkMonitor: any NetworkMonitor = AlwaysOnlineNetworkMonitor(),
        // The survey submission queue's own monitor, for the same reason.
        submissionNetworkMonitor: any NetworkMonitor = AlwaysOnlineNetworkMonitor()
    ) {
        let identityManager = IdentityManager(
            storage: storage.scoped("identity"),
            idGenerator: IdentityManager.systemIdGenerator
        )
        self.identityManager = identityManager
        let sessionManager = SessionManager(
            storage: storage.scoped("session"),
            timeoutMs: Int64(config.analyticsConfig.sessionTimeoutMs),
            clock: clock,
            observeLifecycle: true
        )
        self.sessionManager = sessionManager
        let requestHeaders = SDKRequestHeaders.make(config: config, deviceId: identityManager.deviceId)
        self.requestHeaders = requestHeaders
        let staticContext = AnalyticsService.buildStaticContext(
            wrapperBinding: config.wrapperBinding,
            wrapperVersion: config.wrapperVersion
        )
        self.staticContext = staticContext
        let sessionReporter = SessionReporter(
            sessionId: { [weak sessionManager] in sessionManager?.sessionId ?? "" },
            anonymousId: { [weak identityManager] in identityManager?.deviceId ?? "" },
            userId: { [weak identityManager] in identityManager?.userId },
            context: staticContext,
            networkClient: networkClient,
            storage: storage.scoped("session")
        )
        self.sessionReporter = sessionReporter
        let sessionIdentityWiring = SessionIdentityWiring(
            identityManager: identityManager,
            sessionManager: sessionManager,
            sessionReporter: config.analyticsConfig.enabled ? sessionReporter : nil
        )
        sessionIdentityWiring.attach()
        self.sessionIdentityWiring = sessionIdentityWiring
        // Frequency capping reads the same sessionId the backend sees, so
        // `session` windows track the reported session.
        self.frequencyManager = FrequencyManager(
            storage: storage.scoped("frequency"),
            sessionIdProvider: { [weak sessionManager] in sessionManager?.sessionId },
            // The session's wall clock, so a test that moves it moves cap windows too.
            clock: clock
        )
        self.userContextManager = UserContextManager(
            storage: storage.scoped("user"), networkClient: networkClient, nowMs: clock)
        userContextManager.configure(
            restoredUserId: identityManager.userId, restoredUserHash: identityManager.userHash)
        let ac = config.analyticsConfig
        if ac.enabled {
            let analyticsConfig = DigiaEndpoints.isTestMode
                ? AnalyticsConfig(
                    enabled: ac.enabled,
                    flushIntervalMs: 100,
                    flushBatchSize: 1,
                    maxBatchSize: ac.maxBatchSize,
                    queueMaxEvents: ac.queueMaxEvents,
                    sessionTimeoutMs: ac.sessionTimeoutMs
                )
                : ac
            log.d("Analytics enabled (batchSize=\(analyticsConfig.flushBatchSize), interval=\(analyticsConfig.flushIntervalMs)ms)")
            self.analyticsService = AnalyticsService(
                config: analyticsConfig,
                identityManager: identityManager,
                sessionManager: sessionManager,
                queue: analyticsQueue,
                staticContext: staticContext,
                networkClient: networkClient,
                networkMonitor: networkMonitor
            )
            self.appEventsService = AppEventsService(
                AnalyticsService(
                    config: analyticsConfig,
                    identityManager: identityManager,
                    sessionManager: sessionManager,
                    queue: appEventQueue,
                    staticContext: staticContext,
                    networkClient: networkClient,
                    networkMonitor: appEventNetworkMonitor,
                    maxQueueEvents: appEventQueueMaxEvents
                )
            )
        } else {
            log.i("Analytics disabled in DigiaConfig — no events will be captured")
            self.analyticsService = nil
            self.appEventsService = nil
        }
        self.submissionReporter = SubmissionReporter(
            sessionIdProvider: { [weak sessionManager] in sessionManager?.sessionId },
            queue: SubmissionQueue(
                storage: storage.scoped("survey"),
                networkClient: networkClient,
                networkMonitor: submissionNetworkMonitor
            )
        )
    }

    /// Sends whatever both analytics queues hold now, one request per queue.
    func flushAnalytics() {
        analyticsService?.flush()
        appEventsService?.flush()
    }

    /// Stops everything this container started. Called before it is dropped.
    func tearDown() {
        analyticsService?.clear()
        appEventsService?.clear()
        submissionReporter.queue.dispose()
        sessionManager.stop()
    }
}
