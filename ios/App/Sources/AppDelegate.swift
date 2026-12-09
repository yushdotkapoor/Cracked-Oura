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
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        do {
            let services = try AppServices.shared { try Self.liveParts() }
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

    /// The background refresh task: schedules the next one first, then arms where due and uploads.
    private func refresh(_ task: BGTask) {
        scheduleRefresh()
        let upload = services?.wake()
        task.expirationHandler = { upload?.cancel() }
        nonisolated(unsafe) let finished = task
        Task {
            await upload?.value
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
            runTime: { RunTime.begin() })
    }
}

/// One `beginBackgroundTask`, ended once: by the session's end or by its expiry. Both calls are made on the
/// main queue (UIApplication is main-actor isolated); an end that comes before the begin ran ends it there.
final class RunTime: @unchecked Sendable {
    private let lock = NSLock()
    private var id = UIBackgroundTaskIdentifier.invalid
    private var ended = false

    static func begin() -> @Sendable () -> Void {
        let task = RunTime()
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let id = UIApplication.shared.beginBackgroundTask(withName: "ring sync") { task.end() }
                if !task.started(id) { UIApplication.shared.endBackgroundTask(id) }
            }
        }
        return { task.end() }
    }

    private func started(_ begun: UIBackgroundTaskIdentifier) -> Bool {
        lock.withLock {
            guard !ended else { return false }
            id = begun
            return true
        }
    }

    func end() {
        let ending: UIBackgroundTaskIdentifier = lock.withLock {
            ended = true
            defer { id = .invalid }
            return id
        }
        guard ending != .invalid else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(ending) }
        }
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
