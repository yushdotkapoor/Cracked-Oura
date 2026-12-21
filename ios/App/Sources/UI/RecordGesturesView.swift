#if canImport(SwiftUI) && canImport(UIKit) && canImport(Charts)
// GEST-1: "Record gestures", drawn from GestureRecorder (tested on Linux). Compiled only with Apple's SDK.

import SwiftUI

struct RecordGesturesView: View {
    let model: GestureRecorder
    @StateObject private var redraw: Redraw
    @Environment(\.scenePhase) private var scenePhase
    @State private var deleting = false
    static let phone = "The phone buzzes on each cue, and the ring must not feel it: keep the phone out of your ring hand. Each step says where the phone goes."

    init(model: GestureRecorder) {
        self.model = model
        _redraw = StateObject(wrappedValue: Redraw(model.onChange))
    }

    var body: some View {
        let page = model.page
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                if page.phase == .ready {
                    note("This records your ring's motion (x, y, z) while you do each gesture on a cue, then a minute each of typing, walking and resting. It is for tuning the gestures. It holds no heart rate, no ring number and no name.")
                    note("Nothing is recorded before you tap Record, and only while a step runs. Finished steps stay on this phone until you tap Send. They go to your own server only, and are deleted there after the tuning.")
                    note(Self.phone)
                }
                if let message = page.message {
                    TintedBanner(tint: Theme.Palette.accent, icon: "info.circle") {
                        Text(verbatim: message).foregroundStyle(Theme.Palette.text).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let label = page.current { step(label, page) } else { note("Every step is done or skipped. Tap a step below to do it again.") }
                if page.phase == .ready || page.phase == .sending {
                    SectionHeader("Steps")
                    GlowCard {
                        ForEach(page.rows, id: \.label) { row in
                            Button { model.select(row.label) } label: {
                                HStack {
                                    Text(verbatim: row.label.title).foregroundStyle(Theme.Palette.text)
                                    Spacer()
                                    Text(verbatim: said(row.state)).foregroundStyle(Theme.Palette.textMuted)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint(Text(verbatim: "Shows this step, to do it or do it again"))
                        }
                    }
                    if page.hasRecording {
                        HStack(spacing: Theme.Space.m) {
                            Button(page.phase == .sending ? "Sending…" : "Send") { Task { await model.send() } }.buttonStyle(.borderedProminent)
                            Button("Delete", role: .destructive) { deleting = true }.buttonStyle(.bordered)
                        }
                    }
                }
            }
            .disabled(page.phase == .sending)
            .padding(Theme.Space.page)
        }
        .background(Theme.Palette.background)
        .confirmationDialog("Delete the recording from this phone?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { model.delete() }
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active { model.interrupt() } }
        .onAppear { model.open() }
        .onDisappear { model.close() }
    }

    @ViewBuilder private func step(_ label: GestureLabel, _ page: GestureRecorder.Page) -> some View {
        GlowCard(tone: Theme.Palette.accent, hero: true) {
            Text(verbatim: label.title).font(Theme.Typeface.valueLarge).foregroundStyle(Theme.Palette.text)
            Text(verbatim: label.prompt).font(.title3).foregroundStyle(Theme.Palette.text).fixedSize(horizontal: false, vertical: true)
            note(label.phonePlace)
            switch page.phase {
            case .ready, .sending:
                note(label.isGesture ? "\(GestureLabel.cues) times, about every 4 seconds: once each time the screen says Now and the phone buzzes. Hold your hand still in between."
                    : "For 1 minute. The screen stays on; keep the app open.")
                HStack(spacing: Theme.Space.m) {
                    Button("Record") { model.record() }.buttonStyle(.borderedProminent)
                    Button("Skip") { model.skip() }.buttonStyle(.bordered)
                }
            case .connecting:
                ProgressView()
                note("Connecting to the ring…")
                Button("Stop") { model.interrupt() }.buttonStyle(.bordered)
            case .recording:
                Text(verbatim: !label.isGesture ? "Keep going" : page.now ? "Now!" : page.cue == 0 ? "Get ready" : "Hold still")
                    .font(.system(.largeTitle, design: .rounded, weight: .bold))
                    .frame(maxWidth: .infinity, minHeight: 140)
                    .foregroundStyle(Theme.Palette.text)
                    .background(page.now ? Theme.Palette.accent.opacity(0.5) : Color.clear, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                note(label.isGesture ? "\(page.cue) of \(GestureLabel.cues)" : "\(page.secondsLeft) s left")
                Button("Stop") { model.interrupt() }.buttonStyle(.bordered)
            }
        }
    }

    private func said(_ state: GestureRecorder.StepState) -> String {
        switch state {
        case .todo: return "Not recorded"
        case .skipped: return "Skipped"
        case .done: return "Recorded"
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text).font(Theme.Typeface.insight).foregroundStyle(Theme.Palette.textMuted).fixedSize(horizontal: false, vertical: true)
    }
}
#endif
