// AppDelegate: the app's life cycle as the arming moments of the background sync (design v3 G5 and WP6d;
// amendment 1 G5-1): launch, the foreground, and the background refresh task, whose earliest begin is the
// rings' earliest `next_attempt_ms`, rescheduled every time it runs. It builds the process's one
// `AppServices` (one CredentialStore, one Uploader).
//
// No `@main` here: the SwiftUI pages (WP6c) are the app's entry point and adopt this delegate with
// `@UIApplicationDelegateAdaptor(AppDelegate.self)`. Compiled only with Apple's SDK; not built on Linux.

#if canImport(UIKit) && canImport(BackgroundTasks) && canImport(UserNotifications) && canImport(Security)
import BackgroundTasks
import Foundation
import RingCore
import UIKit
import UserNotifications

public final class AppDelegate: NSObject, UIApplicationDelegate {
    /// In ios/project.yml's `BGTaskSchedulerPermittedIdentifiers`.
    static let refreshTask = "org.crackedoura.ring.refresh"

    public private(set) var services: AppServices?

    public func application(_ application: UIApplication,
                            didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Registered before launch ends, as BGTaskScheduler requires; handled on the main queue.
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refreshTask, using: .main) { [weak self] task in
            MainActor.assumeIsolated { self?.refresh(task) }
        }
        UNUserNotificationCenter.current().delegate = self   // before launch ends, as the system asks
        do {
            let services = try AppServices.shared {
                guard AppPartsChoice.from(CommandLine.arguments) == .live else { preconditionFailure("-scriptedFakes: OuraRingApp makes AppServices") }
                return try Self.liveParts()
            }
            self.services = services
            services.launch()
        } catch {
            SystemLog().note("background", "the app's storage could not be opened")
        }
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.services?.wake() }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
        return true
    }

    /// The notification permission, asked at the wizard's P5 (AppScreens' `askPermissions`), not at launch
    /// (m-D10): the latch and pause notifications matter only once a ring is being paired.
    nonisolated static func askNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// The background refresh task: schedules the next one first, then arms where due and uploads. Each run, its
    /// expiry and its length are logged, so that M 19 (how often iOS runs it) can be read from the sync log.
    private func refresh(_ task: BGTask) {
        let log = SystemLog()
        let startedAt = Date()
        log.note("background", "refresh task: started")
        scheduleRefresh()
        let upload = services?.wake()
        task.expirationHandler = {
            log.note("background", "refresh task: expired")
            upload?.cancel()
        }
        nonisolated(unsafe) let finished = task
        Task {
            await upload?.value
            let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
            log.note("background", "refresh task: completed after \(ms) ms")
            finished.setTaskCompleted(success: true)
        }
    }

    private func scheduleRefresh() {
        guard let next = services?.coordinator.nextWakeMs() else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshTask)
        request.earliestBeginDate = Date(timeIntervalSince1970: TimeInterval(next) / 1000)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            SystemLog().note("background", "refresh task not scheduled")
        }
    }

    static func liveParts() throws -> AppServices.Parts {
        let files = try DarwinFileStore.applicationSupport()
        let info = Bundle.main.infoDictionary ?? [:]
        let version = "\(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))"
        var system = utsname()
        uname(&system)
        let model = withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return AppServices.Parts(
            files: files, directory: files.root, keychain: KeychainStore(), accounts: SecItemAccountListing(),
            identities: SecIdentityKeychain(), connections: PinnedConnectionFactory(), cipher: AESCipher(),
            digest: CryptoKitDigest(), clock: SystemClock(), zone: SystemTimeZone(), ids: SystemIDSource(),
            notifier: LocalNotifier(), log: SystemLog(),
            appInfo: (app: version, os: "iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)", model: model),
            central: BLECentral.shared,
            runTime: { onExpiry in await RunTime.begin(UIApplication.shared, onExpiry: onExpiry) })
    }
}

/// The background task calls of `RunTime` (BackgroundCoordinator.swift), which awaits the begin on the main
/// actor before the session starts and ends the task once, by the session's end or by this expiry.
extension UIApplication: BackgroundTaskCalls {
    public func beginTask(expiry: @escaping @MainActor @Sendable () -> Void) -> Int {
        beginBackgroundTask(withName: "ring sync") { MainActor.assumeIsolated { expiry() } }.rawValue
    }

    public func endTask(_ id: Int) {
        let task = UIBackgroundTaskIdentifier(rawValue: id)
        if task != .invalid { endBackgroundTask(task) }
    }
}

/// The latch and pause notifications show while the app is in the foreground too (G3: every latch raises
/// one); without this the system drops them then (ios-app-flow-7).
extension AppDelegate: UNUserNotificationCenterDelegate {
    public nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                                   willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}

/// RingCore's local notifications (the kinds `upload_pause`, `drain_pause`, `sync_latch`).
struct LocalNotifier: Notifier {
    func notify(kind: String, text: String) {
        let content = UNMutableNotificationContent()
        content.body = text
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: kind, content: content, trigger: nil))
    }
}
#endif
