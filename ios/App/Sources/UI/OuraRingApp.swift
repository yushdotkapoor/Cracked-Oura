// The app's entry point, its five tabs (Today, Sleep and Trends, in TodayView.swift, SleepView.swift and
// TrendsView.swift, Status and Ring) and the Server screen Status
// pushes, drawn from the platform-independent models (TodayScreen, AppNavigation, StatusModel, WizardModel,
// ServerModel; tested on Linux). The views hold no logic of their own: they draw the model's page and pass the
// owner's taps back. Compiled only with Apple's SDK; not built on Linux.

#if canImport(SwiftUI) && canImport(UIKit)
import Foundation
import RingCore
import SwiftUI
import UIKit

@main
struct OuraRingApp: App {
    /// WP6d's life cycle: launch, foreground and the background refresh task.
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private let screens: AppScreens?
    #if DEBUG
    /// The scripted run, which may play the app to one of the screenshots (ScriptedScreens.swift).
    private var fakes: ScriptedFakes?
    #endif

    init() {
        switch AppPartsChoice.from(CommandLine.arguments) {
        case .live:
            // AppServices.shared: the same one instance AppDelegate gets (one CredentialStore, one Uploader).
            if let services = try? AppServices.shared({ try AppDelegate.liveParts() }) {
                screens = AppScreens(services: services, dashboard: DashboardModel(services: services, tokens: KeychainDashboardTokens()),
                                     pkcs12: SecPKCS12Importer(), holding: BundleHolding.appDefault(),
                                     cleaner: BundleFileCleaner.appDefault(),
                                     askPermissions: { AppDelegate.askNotificationPermission() },
                                     keepScreenOn: { on in
                                         DispatchQueue.main.async { MainActor.assumeIsolated { UIApplication.shared.isIdleTimerDisabled = on } }
                                     })
            } else {
                screens = nil
            }
        #if DEBUG
        case .scripted:
            fakes = Self.scripted()
            screens = fakes.map { fakes in fakes.screens(services: AppServices.shared { fakes.parts }, pkcs12: SecPKCS12Importer()) }
        #endif
        }
        screens?.launch()
    }

    #if DEBUG
    /// `-scriptedFakes` ("OuraRing (scripted fakes)" scheme): the scripted ring and server, in a new temporary
    /// directory. `shared` is made in `init` from these parts and AppDelegate gets the same instance; if its launch
    /// ran first, its parts closure stops the app before any live part is made, and so does `screens(services:)`.
    private static func scripted() -> ScriptedFakes? {
        let clock = SimClock(nowMs: SystemClock().nowMs())
        let root = NSTemporaryDirectory() + "ouraring-scripted-" + UUID().uuidString.lowercased()
        guard let fakes = try? ScriptedFakes(root: root, clock: clock, log: SystemLog(), screen: .from(CommandLine.arguments),
                                             run: { body in Task { await body() } })
        else { return nil }
        _ = clock.runInRealTime()
        return fakes
    }
    #endif

    var body: some Scene {
        WindowGroup {
            Group {
                if let screens {
                    #if DEBUG
                    RootView(screens: screens, fakes: fakes)
                    #else
                    RootView(screens: screens)
                    #endif
                } else {
                    Text("The app's storage could not be opened. Unlock the phone, then close the app in the app switcher and open it again.").padding()
                }
            }
            .preferredColorScheme(.dark)   // v1 is dark only: Theme has no light colours
        }
    }
}

/// The tabs. Selecting Today is what loads the dashboard and asks for Face ID; the app's phase locks it.
private struct RootView: View {
    let screens: AppScreens
    #if DEBUG
    let fakes: ScriptedFakes?
    #endif
    @State private var navigation = AppNavigation()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView(selection: $navigation.pane) {
            NavigationStack(path: $navigation.todayPath) {
                TodayView(screen: screens.today, follow: { navigation.follow($0) }, connect: { navigation.showServer() },
                          go: { navigation.go($0) })
                    .navigationDestination(for: MetricRoute.self) { metric($0) }
            }
            .tabItem { Label("Today", systemImage: "sun.max") }
            .tag(AppNavigation.Pane.today)
            NavigationStack(path: $navigation.sleepPath) {
                SleepView(dashboard: dashboard, choice: $navigation.night, go: { navigation.go($0) }, connect: { navigation.showServer() })
                    .navigationDestination(for: MetricRoute.self) { metric($0) }
            }
            .tabItem { Label("Sleep", systemImage: "bed.double") }
            .tag(AppNavigation.Pane.sleep)
            NavigationStack(path: $navigation.trendsPath) {
                TrendsView(dashboard: dashboard, weekEnd: $navigation.weekEnd, go: { navigation.go($0) }, connect: { navigation.showServer() })
                    .navigationDestination(for: MetricRoute.self) { metric($0) }
            }
            .tabItem { Label("Trends", systemImage: "chart.line.uptrend.xyaxis") }
            .tag(AppNavigation.Pane.trends)
            NavigationStack(path: $navigation.statusPath) {
                StatusView(model: screens.status)
                    .navigationTitle("Status")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) { Button("Server") { navigation.showServer() } }
                    }
                    .modifier(SendSyncLog(sender: screens.syncLog))
                    .navigationDestination(for: AppNavigation.StatusPage.self) { _ in
                        ServerView(model: screens.server).navigationTitle("Server").navigationBarTitleDisplayMode(.inline)
                    }
            }
            .tabItem { Label("Status", systemImage: "waveform.path.ecg") }
            .tag(AppNavigation.Pane.status)
            WizardView(model: screens.wizard)
                .tabItem { Label("Ring", systemImage: "circle.circle") }
                .tag(AppNavigation.Pane.ring)
        }
        .onOpenURL { url in
            navigation.showServer()
            screens.server.receive(url)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .active: screens.today.phaseChanged(to: .active)
            case .background: screens.today.phaseChanged(to: .background)
            default: screens.today.phaseChanged(to: .inactive)
            }
        }
        #if DEBUG
        .task { await fakes?.play(on: screens) { navigation = $0 } }
        #endif
    }

    private var dashboard: DashboardModel { screens.today.dashboard }

    private func metric(_ route: MetricRoute) -> some View {
        MetricView(route: route, dashboard: dashboard, connect: { navigation.showServer() })
    }
}

/// The Status screen's "Send sync log", and the alert that says what came of it.
private struct SendSyncLog: ViewModifier {
    let sender: SyncLogSender
    @StateObject private var redraw: Redraw

    init(sender: SyncLogSender) {
        self.sender = sender
        _redraw = StateObject(wrappedValue: Redraw(sender.onChange))
    }

    func body(content: Content) -> some View {
        content
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Send sync log") { Task { await sender.send() } }.disabled(sender.isSending)
                }
            }
            .alert("Sync log", isPresented: Binding(get: { sender.said != nil }, set: { if !$0 { sender.dismiss() } }),
                   presenting: sender.said) { _ in
                Button("OK") {}
            } message: { Text(verbatim: $0) }
    }
}

/// Redraws a view when its model says it changed. On the main actor, so the hook (any thread) can hold it.
@MainActor final class Redraw: ObservableObject {
    init(_ hook: (@escaping @Sendable () -> Void) -> Void) {
        hook { [weak self] in Task { @MainActor in self?.objectWillChange.send() } }
    }
}

struct WizardView: View {
    let model: WizardModel
    @StateObject private var redraw: Redraw
    @State private var typed = ""
    /// P4's key is hidden unless the app is in front, so the app switcher's snapshot does not hold it
    /// (ios-app-security-5).
    @Environment(\.scenePhase) private var scenePhase

    init(model: WizardModel) {
        self.model = model
        _redraw = StateObject(wrappedValue: Redraw(model.onChange))
    }

    var body: some View {
        // The waiting page appears only once the run has waited 500 ms: the timeline redraws to show it.
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let page = model.page
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // `lines` is all the text the page shows (WizardStopTests check it holds the reason).
                    ForEach(Array(page.lines.enumerated()), id: \.offset) { _, line in
                        Text(line.text).font(line.strong ? .headline : .body)
                    }
                    entry(page)
                    if page.showsProgress { ProgressView() }
                    ForEach(page.buttons, id: \.action) { button in
                        Button(button.title) {
                            let text = typed
                            typed = ""
                            Task { await model.perform(button, text: text) }   // the button as drawn: it acts for this page only
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        // Leaving the waiting page cancels the run (A23:27); on any other page this does nothing.
        .onDisappear { model.leave() }
    }

    @ViewBuilder
    private func entry(_ page: WizardPage) -> some View {
        switch page.entry {
        case .none:
            EmptyView()
        case .serial:
            TextField("Ring serial", text: $typed)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .onAppear { if typed.isEmpty, let serial = page.serial { typed = serial } }
        case .key:
            // Not echoed (review item 11); `typed` is cleared on the tap, before the answer is passed on.
            SecureField("Key", text: $typed)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.body.monospaced())
                .textFieldStyle(.roundedBorder)
                .privacySensitive()
        case .keyGroups(let groups):
            Text(scenePhase == .active ? groups.joined(separator: " ") : "Hidden while the app is not in front.")
                .font(.title3.monospaced())
                .textSelection(.disabled)
                .privacySensitive()
        }
    }
}

struct StatusView: View {
    let model: StatusModel
    @State private var tick = 0
    /// An action whose `confirmation` the owner is asked first.
    @State private var asking: StatusAction?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            List(Array(model.lines.enumerated()), id: \.offset) { _, line in
                VStack(alignment: .leading, spacing: 8) {
                    Label {
                        Text(line.text)
                    } icon: {
                        if line.kind == .warning { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                    }
                    if let action = line.action {
                        Button(action.title) {
                            if action.confirmation != nil { asking = action; return }
                            model.perform(action)
                            tick += 1
                        }
                    }
                }
            }
            .id(tick)   // a tap or a refresh reads the lines again
            .confirmationDialog(asking?.title ?? "", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
                                titleVisibility: .visible, presenting: asking) { action in
                Button(action.title) {
                    model.perform(action)
                    tick += 1
                }
                Button("Cancel", role: .cancel) {}
            } message: { action in
                Text(verbatim: action.confirmation ?? "")
            }
            .refreshable {
                await model.refresh()
                tick += 1
            }
        }
        .task {
            await model.refresh()
            tick += 1
        }
    }
}

struct ServerView: View {
    let model: ServerModel
    @StateObject private var redraw: Redraw
    @State private var passphrase = ""

    init(model: ServerModel) {
        self.model = model
        _redraw = StateObject(wrappedValue: Redraw(model.onChange))
    }

    var body: some View {
        Form {
            if let message = model.message { Text(message) }
            if let host = model.hosts.host {
                Text("Connect to your server at \(host)?").font(.headline)
                Button("Connect") { model.hosts.answer(true) }
                Button("Cancel", role: .cancel) { model.hosts.answer(false) }
            } else if model.isImporting {
                ProgressView()
            } else if model.bundleWaiting {
                SecureField("Bundle passphrase", text: $passphrase)
                Button("Import") {
                    let typed = passphrase
                    passphrase = ""
                    Task { await model.importBundle(passphrase: typed) }
                }
                Button("Delete the bundle", role: .destructive) { model.discard() }
            } else {
                Text("Open a pairing bundle (.ouraring) with this app: AirDrop it to the phone, or use \"Open in\" from Files.")
            }
        }
    }
}
#endif
