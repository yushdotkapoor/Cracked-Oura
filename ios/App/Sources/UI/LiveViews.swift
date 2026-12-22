#if canImport(SwiftUI) && canImport(UIKit) && canImport(Charts)
// LIVE-1: the Ring tab's "Live heart rate" and "Motion" screens, drawn from LiveModel (tested on Linux). LIVE-5: live runs
// whenever the app is in front (OuraRingApp tells the model the phase); these views only show it and say which of them is open. Compiled only with Apple's SDK.

import RingCore
import SwiftUI

/// LIVE-4: the live heart rate card (LiveCardFace), on the Ring menu's screen and at the top of every heart rate metric
/// page. The pulse on each valid beat; "Try again" only when live will not start again by itself. Hidden unless the app is in front, so the app switcher's snapshot
/// shows no reading (as the dashboard's screens).
struct LiveHeartRateCard: View {
    let model: LiveModel
    @StateObject private var redraw: Redraw
    @Environment(\.scenePhase) private var scenePhase

    init(model: LiveModel) {
        self.model = model
        _redraw = StateObject(wrappedValue: Redraw(owned: model.onChange(for:_:)))
    }

    var body: some View {
        let page = model.heartRate
        let face = LiveCardFace(page)
        GlowCard(tone: Theme.Palette.hr, hero: true) {
            Text(verbatim: face.title).font(Theme.Typeface.label).foregroundStyle(Theme.Palette.textMuted)
            if let bpm = face.bpm {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                    Image(systemName: "heart.fill")
                        .font(.title)
                        .foregroundStyle(Theme.Palette.hr)
                        .scaleEffect(page.pulses % 2 == 0 ? 1 : 1.2)
                        .animation(.easeOut(duration: 0.15), value: page.pulses)
                        .accessibilityHidden(true)
                    Text(verbatim: bpm)
                        .font(Theme.Typeface.valueLarge)
                        .foregroundStyle(Theme.Palette.text)
                    Text(verbatim: "bpm").font(Theme.Typeface.label).foregroundStyle(Theme.Palette.textMuted)
                }
                .accessibilityElement(children: .combine)
            }
            if let line = face.line {
                Text(verbatim: line).font(Theme.Typeface.insight).foregroundStyle(Theme.Palette.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let button = face.button {
                Button { model.resume(.heartRate) } label: { Text(verbatim: button) }.buttonStyle(.borderedProminent)
            }
        }
        .privacySensitive()
        .opacity(scenePhase == .active ? 1 : 0)
    }
}

/// The Ring menu's "Live heart rate" screen. LIVE-5 review F5: the card shows only while the dashboard is unlocked, as
/// on Today and the heart rate metric pages (`LiveCardFace.unlocked`).
struct LiveHeartRateView: View {
    let model: LiveModel
    let dashboard: DashboardModel
    @StateObject private var redraw: Redraw

    init(model: LiveModel, dashboard: DashboardModel) {
        self.model = model
        self.dashboard = dashboard
        _redraw = StateObject(wrappedValue: Redraw(dashboard.onChange))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                if LiveCardFace.unlocked(dashboard.state) {
                    LiveHeartRateCard(model: model)
                } else {
                    Text(verbatim: LiveCardFace.lockedLine).font(Theme.Typeface.insight).foregroundStyle(Theme.Palette.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(verbatim: "Live while the app is open. The ring sends one beat at a time; nothing is stored.")
                    .font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Theme.Space.page)
        }
        .background(Theme.Palette.background)
        // GEST-6: heart rate goes first here if the ring sends one stream at a time.
        .onAppear { model.heartRateScreen(open: true) }
        .onDisappear { model.heartRateScreen(open: false) }
    }
}

struct MotionView: View {
    let model: LiveModel
    @StateObject private var redraw: Redraw
    /// Hidden unless the app is in front, so the app switcher's snapshot shows no reading (as the dashboard's screens).
    @Environment(\.scenePhase) private var scenePhase
    @State private var naming = false
    @State private var name = ""
    @State private var lit: String?
    /// GEST-3: the gesture whose Shortcut is being set.
    @State private var editing: ShortcutEdit?

    init(model: LiveModel) {
        self.model = model
        _redraw = StateObject(wrappedValue: Redraw(model.onChange))
    }

    var body: some View {
        let page = model.motionPage
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                GlowCard(tone: Theme.Palette.accent) {
                    SectionHeader("Live x, y, z")
                    MotionTrace(trace: page.trace).frame(height: 140)
                    HStack(spacing: Theme.Space.m) {
                        ForEach(Array(MotionTrace.axes.enumerated()), id: \.offset) { _, axis in
                            Label {
                                Text(verbatim: axis.name)
                            } icon: {
                                Circle().fill(axis.color).frame(width: 8, height: 8)
                            }
                            .font(Theme.Typeface.caption)
                            .foregroundStyle(Theme.Palette.textMuted)
                        }
                    }
                }
                if let message = page.message {
                    Text(verbatim: message).font(Theme.Typeface.insight).foregroundStyle(Theme.Palette.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if page.running {
                    Button("Stop") { model.stop() }.buttonStyle(.bordered)
                } else {
                    Button("Start") { model.resume(.motion) }.buttonStyle(.borderedProminent)
                }
                SectionHeader("Gestures")
                GlowCard {
                    ForEach(page.gestures, id: \.name) { row in
                        VStack(alignment: .leading, spacing: Theme.Space.xs) {
                            HStack {
                                Text(verbatim: row.name).font(Theme.Typeface.label).foregroundStyle(Theme.Palette.text)
                                Spacer()
                                if let confidence = row.lastConfidence {
                                    Text(verbatim: "\(Int((confidence * 100).rounded()))% match")
                                } else if row.builtIn {
                                    Text(verbatim: "built-in")
                                }
                                if row.seen > 0 { Text(verbatim: "×\(row.seen)") }
                            }
                            Text(verbatim: row.shortcut.map { "Shortcut: \($0)" } ?? "No Shortcut")
                        }
                        .font(Theme.Typeface.caption)
                        .foregroundStyle(Theme.Palette.textMuted)
                        .padding(Theme.Space.xs)
                        .background(lit == row.name ? Theme.Palette.accent.opacity(0.3) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
                        .animation(.easeOut(duration: 0.3), value: lit)
                        // GEST-3: a tap sets the gesture's Shortcut.
                        .contentShape(Rectangle())
                        .onTapGesture { editing = ShortcutEdit(row) }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityHint(Text(verbatim: "Sets the Shortcut this gesture runs"))
                        .contextMenu {
                            if !row.builtIn { Button("Forget this gesture", role: .destructive) { model.forget(row.name) } }
                        }
                    }
                }
                if let teaching = page.teaching {
                    TintedBanner(tint: Theme.Palette.accent, icon: "hand.raised") {
                        Text(verbatim: teaching).foregroundStyle(Theme.Palette.text)
                        Button("Cancel") { model.cancelTeaching() }
                    }
                } else {
                    Button("Teach a gesture") {
                        name = ""
                        naming = true
                    }
                    .disabled(!page.running)
                }
                NavigationLink("Record gestures", value: AppNavigation.RingPage.recordGestures)   // GEST-1
                Toggle("Run Shortcuts", isOn: Binding(get: { page.runShortcuts }, set: { model.setRunShortcuts($0) }))
                    .tint(Theme.Palette.accent)
                if let problem = page.notWorking {   // GEST-6
                    Text(verbatim: problem).font(Theme.Typeface.label).foregroundStyle(Theme.Palette.warn)
                        .fixedSize(horizontal: false, vertical: true)
                } else if page.running, page.runShortcuts {
                    Text(verbatim: page.ready ? "Ready for a gesture." : "Not ready: hold your hand still for a moment.")
                        .font(Theme.Typeface.label).foregroundStyle(page.ready ? Theme.Palette.accent : Theme.Palette.textMuted)
                }
                Text(verbatim: "Wave: swing your hand from side to side, firmly, at least three times each way. Flick: from rest, one hard, sharp flick. Double tap: two firm taps on a table, about a quarter second apart. Twist: turn your wrist over and back, as if turning a key. Double clap and Double snap: two quick ones, as you normally would.")
                    .font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: "Tap a gesture to give it a Shortcut. With Run Shortcuts on, gestures work on every screen while the app is open and the dashboard is unlocked. Do the gesture with your hand still before and after. Leave it off while trying or teaching gestures. Turning your hand over and back in daily movement may count as a Twist, and so may a short, gentle wave: give Twist a Shortcut that does no harm if it runs by mistake.")
                    .font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: "Motion is live while this screen is open, and on every screen with Run Shortcuts on and a Shortcut given: that uses more of the ring's battery. Taught gestures stay on this phone. A built-in gesture is not taken for a taught one, unless you taught that same movement. One taught in an earlier version still can be: forget it and teach it again. A single clap or snap usually runs nothing, but a snap can count as a Flick or a Double clap. Letters drawn in the air can't be told apart.")
                    .font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Theme.Space.page)
            .privacySensitive()
            .opacity(scenePhase == .active ? 1 : 0)
        }
        .background(Theme.Palette.background)
        .onChange(of: page.flashes) { _, _ in
            lit = model.motionPage.flash?.name
            Task {
                try? await Task.sleep(for: .milliseconds(600))
                lit = nil
            }
        }
        .alert("Name the gesture", isPresented: $naming) {
            TextField("Name", text: $name)
            Button("Teach") { model.teach(name) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: "Then do it three times, holding still in between.")
        }
        .sheet(item: $editing) { ShortcutSheet(edit: $0, model: model) }
        // LIVE-5: motion runs while the screen is open, whatever the switch says.
        .onAppear { model.motionScreen(open: true) }
        .onDisappear { model.motionScreen(open: false) }
    }
}

/// GEST-3: the Shortcut one gesture runs. `edit` holds the gesture's name for as long as the sheet lives.
private struct ShortcutSheet: View {
    let edit: ShortcutEdit
    let model: LiveModel
    @State private var typed: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    init(edit: ShortcutEdit, model: LiveModel) {
        self.edit = edit
        self.model = model
        _typed = State(initialValue: edit.current)
    }

    var body: some View {
        let blank = typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        NavigationStack {
            Form {
                Section {
                    TextField("Shortcut name", text: $typed).autocorrectionDisabled().textInputAutocapitalization(.never)
                } header: {
                    Text(verbatim: edit.title).textCase(nil)
                } footer: {
                    Text(verbatim: ShortcutEdit.steps)
                }
                Section {
                    Button("Run it now") { model.runShortcut(typed) }.disabled(blank)
                } footer: {
                    Text(verbatim: ShortcutEdit.runNote)
                }
                if !edit.current.isEmpty {
                    Button("Clear", role: .destructive) {
                        edit.save("", to: model)
                        dismiss()
                    }
                }
            }
            .privacySensitive()
            .opacity(scenePhase == .active ? 1 : 0)
            .navigationTitle("Shortcut")   // no gesture's name: the bar is not hidden in the app switcher
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        edit.save(typed, to: model)
                        dismiss()
                    }
                    .disabled(blank)
                }
            }
        }
        .onAppear { model.shortcutSheet(open: true) }
        .onDisappear { model.shortcutSheet(open: false) }
    }
}

/// The last two seconds of x, y and z, ±2 g.
struct MotionTrace: View {
    let trace: [Vec3]
    static let axes: [(name: String, color: Color)] = [("x", Theme.Palette.accent), ("y", Theme.Palette.good), ("z", Theme.Palette.warn)]

    var body: some View {
        Canvas { context, size in
            guard trace.count > 1 else { return }
            for (index, axis) in Self.axes.enumerated() {
                var path = Path()
                for (i, value) in trace.enumerated() {
                    let x = size.width * CGFloat(i) / CGFloat(LiveModel.traceLength - 1)
                    let y = size.height / 2 * (1 - CGFloat(max(-2, min(2, value[index]))) / 2)
                    if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
                }
                context.stroke(path, with: .color(axis.color), lineWidth: 1.5)
            }
        }
        .accessibilityLabel(Text(verbatim: "Live motion trace"))
    }
}
#endif
