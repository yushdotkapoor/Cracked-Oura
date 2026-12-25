// The app's entry point, its four tabs (Today, Sleep and Trends, in TodayView.swift, SleepView.swift and
// TrendsView.swift, and Ring: the status page, which pushes the Server screen and the pairing wizard),
// drawn from the platform-independent models (TodayScreen, AppNavigation, StatusModel, WizardModel,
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
                                     },
                                     haptic: {
                                         DispatchQueue.main.async { MainActor.assumeIsolated { UINotificationFeedbackGenerator().notificationOccurred(.success) } }
                                     },
                                     openURL: { url in
                                         DispatchQueue.main.async { MainActor.assumeIsolated {
                                             // The app may have left the front since the gesture: dropped then, never queued.
                                             guard UIApplication.shared.applicationState == .active else { return }
                                             UIApplication.shared.open(url)
                                         } }
                                     },
                                     health: HealthKitReader())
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
                          go: { navigation.go($0) }, live: screens.live)
                    .navigationDestination(for: MetricRoute.self) { metric($0) }
            }
            .tabBarTheme()
            .tabItem { Label("Today", systemImage: "sun.max") }
            .tag(AppNavigation.Pane.today)
            NavigationStack(path: $navigation.sleepPath) {
                SleepView(dashboard: dashboard, choice: $navigation.night, go: { navigation.go($0) }, connect: { navigation.showServer() })
                    .navigationDestination(for: MetricRoute.self) { metric($0) }
            }
            .tabBarTheme()
            .tabItem { Label("Sleep", systemImage: "moon") }
            .tag(AppNavigation.Pane.sleep)
            NavigationStack(path: $navigation.trendsPath) {
                TrendsView(dashboard: dashboard, weekEnd: $navigation.weekEnd, go: { navigation.go($0) }, connect: { navigation.showServer() })
                    .navigationDestination(for: MetricRoute.self) { metric($0) }
            }
            .tabBarTheme()
            .tabItem { Label("Trends", systemImage: "chart.line.uptrend.xyaxis") }
            .tag(AppNavigation.Pane.trends)
            NavigationStack(path: $navigation.ringPath) {
                StatusView(model: screens.status, sensors: screens.sensors, health: screens.health, open: { navigation.ringPath = [$0] })
                    .navigationTitle("Ring")
                    .navigationBarTitleDisplayMode(.inline)
                    .modifier(RingMenu(sender: screens.syncLog, open: { navigation.ringPath = [$0] }))
                    .navigationDestination(for: AppNavigation.RingPage.self) { page in
                        switch page {
                        case .server: ServerView(model: screens.server).navigationTitle("Server").navigationBarTitleDisplayMode(.inline)
                        case .setup: WizardView(model: screens.wizard).navigationTitle("Ring setup").navigationBarTitleDisplayMode(.inline)
                        case .liveHeartRate: LiveHeartRateView(model: screens.live, dashboard: dashboard).navigationTitle("Live heart rate").navigationBarTitleDisplayMode(.inline)
                        case .motion: MotionView(model: screens.live).navigationTitle("Motion").navigationBarTitleDisplayMode(.inline)
                        case .recordGestures: RecordGesturesView(model: screens.recorder).navigationTitle("Record gestures").navigationBarTitleDisplayMode(.inline)
                        }
                    }
            }
            .tabBarTheme()
            .tabItem { Label("Ring", systemImage: "circle.circle") }
            .tag(AppNavigation.Pane.ring)
        }
        .tint(Theme.Palette.accent)
        .onOpenURL { url in
            if screens.open(url) { navigation.showServer() }
        }
        // GEST-6: typing looks like taps to the ring, on every screen with a field.
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in screens.live.keyboard(shown: true) }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in screens.live.keyboard(shown: false) }
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .active: screens.today.phaseChanged(to: .active)
            case .background: screens.today.phaseChanged(to: .background)
            default: screens.today.phaseChanged(to: .inactive)
            }
            // LIVE-1: live is foreground only. LIVE-5: and on whenever the app is in front. GEST-2: motion runs on for a
            // few seconds behind a Shortcut it opened.
            screens.live.phaseChanged(active: phase == .active, background: phase == .background)
            // HEALTH-1: a task of its own, which no sync waits for. It does nothing until the owner has connected.
            if phase == .active { Task(priority: .utility) { [health = screens.health] in await health.cameToFront() } }
        }
        #if DEBUG
        .task { await fakes?.play(on: screens) { navigation = $0 } }
        #endif
    }

    private var dashboard: DashboardModel { screens.today.dashboard }

    private func metric(_ route: MetricRoute) -> some View {
        MetricView(route: route, dashboard: dashboard, live: screens.live, connect: { navigation.showServer() })
    }
}

extension View {
    /// The tab bar in Theme's colours. A tab's own content sets it: on the TabView it does nothing.
    @MainActor
    func tabBarTheme() -> some View {
        toolbarBackground(Theme.Palette.bg0, for: .tabBar).toolbarBackground(.visible, for: .tabBar)
    }
}

/// The Ring tab's one menu: Server, Ring setup, "Send sync log" (with the alert that says what came of the send), and the
/// live screens "Live heart rate" and "Motion" (LIVE-1).
private struct RingMenu: ViewModifier {
    let sender: SyncLogSender
    let open: (AppNavigation.RingPage) -> Void
    @StateObject private var redraw: Redraw

    init(sender: SyncLogSender, open: @escaping (AppNavigation.RingPage) -> Void) {
        self.sender = sender
        self.open = open
        _redraw = StateObject(wrappedValue: Redraw(sender.onChange))
    }

    func body(content: Content) -> some View {
        content
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Server") { open(.server) }
                        Button("Ring setup") { open(.setup) }
                        Button("Send sync log") { Task { await sender.send() } }.disabled(sender.isSending)
                        Button("Live heart rate") { open(.liveHeartRate) }
                        Button("Motion") { open(.motion) }
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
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

    /// LIVE-4: for a model that drops an observer once its Redraw is gone (LiveModel).
    init(owned hook: (AnyObject, @escaping @Sendable () -> Void) -> Void) {
        hook(self) { [weak self] in Task { @MainActor in self?.objectWillChange.send() } }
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
                if page.kind == .waiting {
                    // `lines` is all the text the page shows (WizardStopTests check it holds the reason).
                    VStack(spacing: Theme.Space.m) {
                        ProgressView()
                        ForEach(Array(page.lines.enumerated()), id: \.offset) { _, line in
                            Text(verbatim: line.text).font(Theme.Typeface.insight).foregroundStyle(Theme.Palette.textMuted)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .padding(Theme.Space.page)
                    .frame(maxWidth: .infinity)
                } else {
                    VStack(alignment: .leading, spacing: Theme.Space.m) {
                        if let title = page.title {
                            Text(verbatim: title).font(Theme.Typeface.title).foregroundStyle(Theme.Palette.text)
                                .accessibilityAddTraits(.isHeader)
                        }
                        ForEach(Array(page.bodyLines.enumerated()), id: \.offset) { _, line in
                            Text(verbatim: line).font(Theme.Typeface.insight).foregroundStyle(Theme.Palette.textMuted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        entry(page)
                        if page.showsProgress { ProgressView().frame(maxWidth: .infinity) }
                        ForEach(Array(page.buttons.enumerated()), id: \.element.action) { index, button in
                            let tap = Button(button.title, role: button.isDestructive ? .destructive : nil) {
                                let text = typed
                                typed = ""
                                Task { await model.perform(button, text: text) }   // the button as drawn: it acts for this page only
                            }
                            if index == 0 { tap.buttonStyle(.borderedProminent) } else { tap.buttonStyle(.bordered) }
                        }
                    }
                    .padding(Theme.Space.page)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .detailPage()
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
            GlowCard {
                Text(scenePhase == .active ? groups.joined(separator: " ") : "Hidden while the app is not in front.")
                    .font(.title3.monospaced())
                    .textSelection(.disabled)
                    .privacySensitive()
            }
        }
    }
}

/// The Ring tab's root: a card for the ring and one for the server, the warnings with their buttons, and the rest
/// under a collapsed "Details" (StatusGroups).
struct StatusView: View {
    let model: StatusModel
    let sensors: SensorsModel
    let health: HealthModel
    /// Pushes a page over this one: the Server screen (a line's "Open Server") or the wizard ("Set up ring").
    let open: (AppNavigation.RingPage) -> Void
    @State private var tick = 0
    @State private var details = false
    /// An action whose `confirmation` the owner is asked first.
    @State private var asking: StatusAction?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            let groups = StatusGroups(model.lines)
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.l) {
                    GlowCard(tone: Theme.Palette.accent) {
                        Label { Text(verbatim: "Ring").font(Theme.Typeface.label) } icon: { Image(systemName: "circle.circle") }
                            .foregroundStyle(Theme.Palette.text)
                        rows(groups.ring)
                        if groups.showsSetup {
                            Text(verbatim: "No ring is paired with this phone.").foregroundStyle(Theme.Palette.textMuted)
                            Button("Set up ring") { open(.setup) }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                    if !groups.showsSetup { SensorsCard(model: sensors) }
                    HealthCard(model: health)
                    if !groups.server.isEmpty {
                        GlowCard {
                            Label { Text(verbatim: "Server").font(Theme.Typeface.label) } icon: { Image(systemName: "server.rack") }
                                .foregroundStyle(Theme.Palette.text)
                            rows(groups.server)
                        }
                    }
                    if !groups.attention.isEmpty {
                        SectionHeader("Needs attention")
                        GlowCard(tone: Theme.Palette.warn) { rows(groups.attention) }
                    }
                    if !groups.details.isEmpty {
                        DisclosureGroup(isExpanded: $details) {
                            rows(groups.details).padding(.top, Theme.Space.s)
                        } label: {
                            SectionHeader("Details")
                        }
                    }
                }
                .padding(Theme.Space.page)
                .frame(maxWidth: .infinity, alignment: .leading)
                .id(tick)   // a tap or a refresh reads the lines again
            }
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
        .detailPage()
        .task {
            await model.refresh()
            tick += 1
        }
    }

    /// The lines, each with its button; a warning has the warning symbol.
    private func rows(_ lines: [StatusLine]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs) {
                        if line.kind == .warning {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.Palette.warn).accessibilityHidden(true)
                        }
                        Text(verbatim: line.text).font(.subheadline)
                            .foregroundStyle(line.kind == .warning ? Theme.Palette.text : Theme.Palette.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let action = line.action {
                        Button(action.title) {
                            if action == .openServer { return open(.server) }
                            if action.confirmation != nil { asking = action; return }
                            model.perform(action)
                            tick += 1
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
    }
}

/// METRICS-1: the ring's three sensors, each with what the ring last reported and a button to switch it. A button, not a
/// Toggle: only a tap can act, and nothing shows a state the ring did not report.
struct SensorsCard: View {
    let model: SensorsModel
    @StateObject private var redraw: Redraw

    init(model: SensorsModel) {
        self.model = model
        _redraw = StateObject(wrappedValue: Redraw(model.onChange))
    }

    var body: some View {
        // Every 30 s as the page: a sync in the background reads the sensors too.
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            let rows = model.rows
            if !rows.isEmpty {
                GlowCard {
                    Label { Text(verbatim: "Sensors").font(Theme.Typeface.label) } icon: { Image(systemName: "waveform.path.ecg") }
                        .foregroundStyle(Theme.Palette.text)
                    Text(verbatim: SensorsModel.costText).font(.subheadline).foregroundStyle(Theme.Palette.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(rows, id: \.sensor) { row in
                        VStack(alignment: .leading, spacing: Theme.Space.xs) {
                            Text(verbatim: row.title).font(Theme.Typeface.label).foregroundStyle(Theme.Palette.text)
                            Text(verbatim: row.state).font(.subheadline).foregroundStyle(Theme.Palette.textMuted)
                                .fixedSize(horizontal: false, vertical: true)
                            if let note = row.note {
                                Text(verbatim: note).font(.subheadline).foregroundStyle(Theme.Palette.text)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            HStack(spacing: Theme.Space.s) {
                                ForEach(row.offers, id: \.self) { on in
                                    Button(on ? "Turn on" : "Turn off") { Task { await model.tap(row.sensor, on: on) } }
                                        .buttonStyle(.bordered)
                                        .accessibilityLabel(Text(verbatim: "\(on ? "Turn on" : "Turn off") \(row.title)"))
                                }
                            }
                            .disabled(model.isAsking)
                        }
                    }
                }
            }
        }
    }
}

/// HEALTH-1: what is read from Apple Health and where it goes, with Connect or Stop sending. It shows no Health value.
struct HealthCard: View {
    let model: HealthModel
    @StateObject private var redraw: Redraw

    init(model: HealthModel) {
        self.model = model
        _redraw = StateObject(wrappedValue: Redraw(model.onChange))
    }

    var body: some View {
        if let card = model.card {
            GlowCard {
                Label { Text(verbatim: "Apple Health").font(Theme.Typeface.label) } icon: { Image(systemName: "heart.text.square") }
                    .foregroundStyle(Theme.Palette.text)
                ForEach([card.what, card.lastSent].compactMap { $0 }, id: \.self) { line in
                    Text(verbatim: line).font(.subheadline).foregroundStyle(Theme.Palette.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let note = card.note {
                    Text(verbatim: note).font(.subheadline).foregroundStyle(Theme.Palette.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if card.isBusy { ProgressView() }
                if card.isConnected {
                    Button("Stop sending") { model.stop() }.buttonStyle(.bordered)
                } else {
                    Button("Connect") { Task { await model.connect() } }.buttonStyle(.borderedProminent).disabled(card.isBusy)
                }
            }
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
        .scrollContentBackground(.hidden)
        .detailPage()
    }
}
#endif
