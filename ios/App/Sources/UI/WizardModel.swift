// The pairing wizard's pages as data (design v3 WP6c and G1; amendment 22 item 5 as amendment 28 §7.5
// changes it; amendment 23 §2; amendment 28 §3.2, §3.4, §7.11). Platform independent and tested on Linux;
// the SwiftUI views (OuraRingApp.swift) draw `page` and pass the owner's taps to `perform`.
//
// - Which page shows. While a run is in flight: RingCore's last page (`OwnerPromptAdapter.lastShown`) with
//   its open question. Once `run` returned: the page of its outcome. Before the first run: the start page.
// - The waiting page (`.syncWait`) is told by its step, never by its text. It has a progress indicator and
//   no button (A28 §7.5). It shows only once it has been up for `waitingDelayMs`: inside `enterPairing()`
//   `pairingWaits` is briefly true even for a grant that does not wait, and that must not flash the page.
// - Leaving the wizard's screen while the waiting page is up (or before run's first page) cancels run's task
//   (A23 §2, A28 §7.5); `run` then returns `.stopped(at: .syncWait, …)`. Whenever it returns that, the
//   arming rule is re-checked once (A28 §7.11).
// - One `PairingFlow`, and a new `run` only after the previous one returned (A23 §2): a start while a run is
//   in flight does nothing, a start waits for the launch's `retryPending` to return, and a `retryPending`
//   while a run is in flight is skipped. The flow is made for the wizard's ring and kept; a new one is made
//   for another serial, after a Start over (which empties the old one's memory anyway), and once its
//   transport reached a ring the wizard did not record (R5 refused its serial), so that Retry scans again.
// - A stop with no wizard of its ring (a mistyped serial stops at P1) also offers "Change the serial".
// - A stop or latch page offers "Abandon this pairing" only while `PairingFlow.abandonAllowed` (no install of
//   the wizard may have reached the ring); it closes the wizard and the start page shows again
//   (ios-core-state-2, ios-app-flow-1), with RingCore's `abandonedAfterResetText` once the ring was reset.
// - P5's page asks iOS for the Bluetooth and notification permissions (`readyPage`), before the reset rather
//   than at R5 (ios-app-flow-3, m-D10).
// - ios-app-flow-4: each run is wrapped in `duringRun` (a background task in the app), and each page of the
//   ring's steps (R5-R16) begins one of its own, as the run's may have expired while the owner was in the
//   Oura app or Settings (R2-R4): a switch away does not suspend R12's 30 s hold or R16 at once. Auto-lock is
//   off (`screenOn`) only while a run is in flight at one of those steps, whichever tab is up.
// - Stop and latch pages show RingCore's text as given and no advice of their own (A28 §3.4); a latch page
//   without RingCore's text shows `PairingFlow.noForgetText` while our key may be on the ring. While the
//   sync latch is set they show its reason and offer "Clear the stop" in place of Retry (P1's key restore
//   keeps Retry too where it can change the outcome: it sends nothing to the ring); "Start over" is
//   offered only where `PairingFlow.startOver()` allows it, so never on R12's or R13's latch, and on a
//   latched page in either order with "Clear the stop": a Start over keeps the latch, and the run it leads
//   to starts once the stop is cleared (A28 §3.2).
// - A stop is not retried by the wizard itself: WP6d's connect already waits for a background cleanup.
// - R5 records the ring's Bluetooth identifier in the wizard state (v3 R5's `peripheral_id`; R8 and R12 need
//   it) when bond question 1 is asked: by then R5 has connected and checked the serial. A take-over records it
//   at RA5's page (amendment 29 §5.10 item 6), and RA3's page asks for the Bluetooth permission as P5's does.
// - Take over (amendment 29 §5.2): the start page offers it while no wizard is open, for the serial typed
//   there; for a ring this phone already syncs (an entry and no sync latch) only after a confirmation page.
//   Retry of a take-over's stop takes over again.
//
// Logged (category "pairing"): starts, ends by kind and step, the owner's leaving and the latch cleared.
// Never a serial, a key or an identifier.

import Foundation
import RingCore

public struct WizardPage: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// Before a run: the ring's serial and Start.
        case start
        /// A page of run's, or the moment before its first one: a progress indicator.
        case working
        /// `.syncWait`: a progress indicator and no button.
        case waiting
        case question
        case finished
        case stopped
        case latched
    }

    public enum Action: Equatable, Sendable {
        case start, yes, no, submit, cancel, retry, startOver, clearStop, done, abandon
        /// Amendment 29 §5.2: the start page's Take over, and its confirmation for a ring this phone syncs.
        case takeOver, confirmTakeOver
    }

    /// What the owner types or reads on the page.
    public enum Entry: Equatable, Sendable {
        case none
        /// The ring's serial (the start page).
        case serial
        /// A key typed in (P4's re-entry, P2's existing key). Nothing on this page shows the key.
        case key
        /// The key, shown as groups of four hex characters (P4).
        case keyGroups([String])
    }

    /// A button, and the page it was built for (review item 15): the model's epoch, the question the page
    /// asks and the sync latch it showed. `perform` acts on these alone, so a tap acts on the page it was
    /// drawn on however late it arrives; a button no page of the model's stamped does nothing.
    public struct Button: Equatable, Sendable {
        public let action: Action
        public let title: String
        fileprivate(set) var epoch: Int?
        fileprivate(set) var questionId: Int?
        fileprivate(set) var latch: Pause?

        init(action: Action, title: String) {
            self.action = action
            self.title = title
        }

        /// Drawn with the destructive role: it gives up a pairing's progress, or takes a ring from the app syncing it.
        public var isDestructive: Bool { [.abandon, .startOver, .confirmTakeOver].contains(action) }
    }

    public var kind: Kind
    public var step: PairingStep?
    /// RingCore's text for the page (its page, its stop reason, or its latch page), exactly as given.
    public var text = ""
    /// The question in the app's words (question pages only).
    public var prompt = ""
    public var entry = Entry.none
    /// The sync latch's reason while it is set (stop and latch pages).
    public var latchReason: String?
    /// The question the page answers; an answer for another one is ignored.
    public var questionId: Int?
    public var buttons: [Button] = []
    /// The start page's serial: the open wizard's, when there is one.
    public var serial: String?

    /// The line the view shows above the text while the latch is set: its reason, in the status screen's
    /// words, unless RingCore's text on the page already gives it (its R10 latch page).
    public var latchLine: String? {
        guard let latchReason, !text.contains(latchReason) else { return nil }
        return "Ring sync is stopped: \(latchReason)."
    }
    /// Every line of text the view shows, in order (`strong`: in its headline font): the latch line,
    /// RingCore's text, the question.
    public var lines: [(text: String, strong: Bool)] {
        [(latchLine ?? "", true), (text, false), (prompt, true)].filter { !$0.text.isEmpty }
    }
    /// The page's large title: its first strong line; nil when it has none.
    public var title: String? { lines.first { $0.strong }?.text }
    /// The lines under the title, in order, in body text.
    public var bodyLines: [String] {
        let skip = lines.firstIndex { $0.strong }
        return lines.indices.filter { $0 != skip }.map { lines[$0].text }
    }
    public var showsProgress: Bool { kind == .working || kind == .waiting }
    public var actions: [Action] { buttons.map(\.action) }
    public func button(_ action: Action) -> Button? { buttons.first { $0.action == action } }

    static let starting = WizardPage(kind: .working)
}

extension WizardModel {
    /// A serial the start page accepts: the server's rule, 1 to 32 ASCII letters and digits (v3 A1).
    public static func isSerial(_ text: String) -> Bool {
        ServerClient.isSerial(text.trimmingCharacters(in: .whitespaces))
    }
}

/// The flow for one ring, and the Bluetooth identifier of the ring its transport reached, once known.
public struct WizardFlow: Sendable {
    public let flow: PairingFlow
    public let peripheralId: @Sendable () -> String?
    /// False once the flow's transport has reached a ring the wizard did not record (R5 refused its serial):
    /// the next run gets a new flow, which scans again. Called with the model's lock held, as `makeFlow`.
    public let reusable: @Sendable () -> Bool
    /// The flow's transport and first drain's engine, when AppScreens made it (tests).
    var transport: RingTransport?
    var drain: DrainEngine?

    public init(flow: PairingFlow, peripheralId: @escaping @Sendable () -> String?,
                reusable: @escaping @Sendable () -> Bool = { true }) {
        self.flow = flow
        self.peripheralId = peripheralId
        self.reusable = reusable
    }
}

public final class WizardModel: @unchecked Sendable {
    /// How long the waiting page must be up before it shows.
    public static let waitingDelayMs: UInt64 = 500

    private let prompt: OwnerPromptAdapter
    private let state: StateStore
    private let clock: RingClock
    private let log: Log
    private let makeFlow: @Sendable (String) -> WizardFlow
    private let recheckArming: @Sendable () -> Void
    private let duringRun: @Sendable () async -> @Sendable () async -> Void
    private let screenOn: @Sendable (Bool) -> Void
    /// Each `screenOn` call is made, and its value read, under this lock, so that the last one made is the latest.
    private let screenLock = NSLock()

    /// Lock order: this one, then the adapter's (which calls out only with its own lock released).
    private let lock = NSLock()
    // All below is guarded by `lock`.
    private var flow: (serial: String, made: WizardFlow)?
    private var running = false
    private var runSerial: String?
    private var leaving: Leave?
    /// The last run's outcome, until the next start or Done; its page is made from it and the state at each
    /// read, so a stop cleared elsewhere (the status screen) is gone from it too. `startedOver`: Start over
    /// was tapped on this page while the latch was set, so clearing the stop runs (A28 §3.2: either order).
    /// `takeOver`: the run was a take-over, and so is its Retry.
    private var result: (serial: String, outcome: PairingOutcome, lastShown: OwnerPromptAdapter.Shown?, startedOver: Bool,
                         takeOver: Bool)?
    /// The serial of a take-over waiting for the owner's confirmation (amendment 29 §5.2).
    private var confirming: String?
    /// What `PairingFlow.abandon` said, on the start page until the next run (audit wizard-3).
    private var notice: String?
    /// `retryPending` calls in flight, and the start waiting for them to return (A23 §2: one flow, one use).
    private var retries = 0
    private var retriesEnded: [CheckedContinuation<Void, Never>] = []
    /// Which outcome the page is about: moved on when a run claims, when it ends, and on Done. An owner's
    /// action carries the epoch of the page it was drawn on (its button's); whatever it would change, at
    /// once or after a pause (an `await`, or its thread descheduled), it drops once the epoch has moved, as a
    /// stale answer is dropped by its question's id.
    private var epoch = 0
    private var changed: @Sendable () -> Void = {}
    /// The end of the background task the current ring step's page began.
    private var stepEnd: (@Sendable () async -> Void)?
    /// Runs this model started (tests).
    private(set) var runsStarted = 0

    /// `makeFlow` makes the flow for a serial; it is called with this model's lock held and must not call
    /// the model. `recheckArming` is WP6d's `coordinator.recheckArming()`. `readyPage` runs when P5's page is
    /// shown; `duringRun` begins a background task (around a run, and at each ring step's page) and returns its
    /// end. `screenOn` is told, after each change, whether auto-lock must be off (`keepsScreenOn`).
    public init(prompt: OwnerPromptAdapter, state: StateStore, clock: RingClock, log: Log,
                makeFlow: @escaping @Sendable (String) -> WizardFlow, recheckArming: @escaping @Sendable () -> Void,
                readyPage: @escaping @Sendable () -> Void = {},
                duringRun: @escaping @Sendable () async -> @Sendable () async -> Void = { {} },
                screenOn: @escaping @Sendable (Bool) -> Void = { _ in }) {
        self.prompt = prompt
        self.state = state
        self.clock = clock
        self.log = log
        self.makeFlow = makeFlow
        self.recheckArming = recheckArming
        self.duringRun = duringRun
        self.screenOn = screenOn
        prompt.onChange { [weak self] in self?.notify() }
        prompt.beforeAsking { [weak self] question in
            if case .pairingPromptSeen = question { self?.recordPeripheral() }
        }
        prompt.beforeShowing { [weak self] step in
            if step == .p5 || step == .ra3 { readyPage() }
            if step == .ra5 { self?.recordPeripheral() }
            await self?.stepTime(step)
        }
    }

    /// The ring's steps: a background task of their own at each page, and auto-lock off while one is up.
    static let ringSteps: Set<PairingStep> = [.r5, .r6, .r7, .r8, .r9, .r10, .r11, .r12, .r13, .r14, .r15, .r16,
                                              .ra4, .ra5, .ra6, .ra7, .ra8]

    /// Amendment 29 §5.2: the page before a take-over of a ring this phone already syncs.
    static let confirmTakeOverText = "This phone already syncs this ring. Take over only to repair it: after a server restore, or when the docs say so. " + PairingFlow.noForgetText

    /// Auto-lock is off only while a run is in flight at one of the ring's steps (R5-R16). On P1-P5 (the key's
    /// pages included), the start, stop and finished pages, and once the run has ended, it is on.
    static func keepsScreenOn(running: Bool, step: PairingStep?) -> Bool {
        running && step.map(ringSteps.contains) == true
    }

    /// Whether auto-lock must be off now.
    public var keepsScreenOn: Bool {
        let running = lock.withLock { self.running }
        return Self.keepsScreenOn(running: running, step: prompt.lastShown?.step)
    }

    /// Begins a background task for a ring step's page, then ends the one the previous page began.
    private func stepTime(_ step: PairingStep) async {
        let begun = Self.ringSteps.contains(step) ? await duringRun() : nil
        let previous: (@Sendable () async -> Void)? = lock.withLock {
            defer { stepEnd = begun }
            return stepEnd
        }
        await previous?()
    }

    /// `handler` runs after every change of `page` but the waiting page's delay (the view redraws on a
    /// timer while `page.kind` may become `.waiting`).
    public func onChange(_ handler: @escaping @Sendable () -> Void) { lock.withLock { changed = handler } }

    private func notify() {
        lock.withLock { changed }()
        screenLock.withLock { screenOn(keepsScreenOn) }
    }

    // MARK: The page

    public var page: WizardPage { page(nowMs: clock.nowMs()) }

    /// The page, its buttons stamped with what it was built from: the epoch, its question and the latch.
    func page(nowMs: UInt64) -> WizardPage {
        // `self.`: Swift 6.3 resolves a name in a `let`'s own initializer to that `let`, not the property.
        let (running, result, epoch, notice, confirming) = lock.withLock {
            (self.running, self.result, self.epoch, self.notice, self.confirming)
        }
        var page: WizardPage
        var latch: Pause?
        if running {
            page = runPage(nowMs: nowMs)
        } else if let result {
            let now = try? state.read()
            latch = now?.syncLatch
            page = Self.outcomePage(result.outcome, serial: result.serial, lastShown: result.lastShown, state: now,
                                    startedOver: result.startedOver)
        } else if let confirming {
            page = WizardPage(kind: .question, text: Self.confirmTakeOverText,
                              buttons: [WizardPage.Button(action: .confirmTakeOver, title: "Take over"),
                                        WizardPage.Button(action: .done, title: "Cancel")],
                              serial: confirming)
        } else {
            page = startPage()
            page.text = notice ?? ""
        }
        for index in page.buttons.indices {
            page.buttons[index].epoch = epoch
            page.buttons[index].questionId = page.questionId
            page.buttons[index].latch = latch
        }
        return page
    }

    private func runPage(nowMs: UInt64) -> WizardPage {
        if let open = prompt.question {
            var page = Self.questionPage(open, text: prompt.lastShown?.message ?? "")
            page.step = prompt.lastShown?.step
            return page
        }
        guard let shown = prompt.lastShown else { return .starting }
        guard shown.step == .syncWait else { return WizardPage(kind: .working, step: shown.step, text: shown.message) }
        guard nowMs >= shown.atMs, nowMs - shown.atMs >= Self.waitingDelayMs else { return .starting }
        return WizardPage(kind: .waiting, step: .syncWait, text: shown.message)
    }

    private func startPage() -> WizardPage {
        let open = (try? state.read())?.wizard?.serial
        var buttons = [WizardPage.Button(action: .start, title: open == nil ? "Start" : "Continue")]
        if open == nil { buttons.append(WizardPage.Button(action: .takeOver, title: "Take over")) }
        return WizardPage(kind: .start, entry: .serial, buttons: buttons, serial: open)
    }

    static func questionPage(_ open: OwnerPromptAdapter.Open, text: String) -> WizardPage {
        let yes = WizardPage.Button(action: .yes, title: "Yes"), no = WizardPage.Button(action: .no, title: "No")
        let check = [WizardPage.Button(action: .submit, title: "Check"), WizardPage.Button(action: .cancel, title: "Cancel")]
        var page = WizardPage(kind: .question, text: text, questionId: open.id)
        guard let question = open.question else {   // a page that waits for the owner (P5)
            page.buttons = [WizardPage.Button(action: .yes, title: "Continue")]
            return page
        }
        switch question {
        case .confirmReset, .confirmOuraAppCutOff, .confirmForgotten:
            page.prompt = "Done?"
            page.buttons = [WizardPage.Button(action: .yes, title: "Done"), WizardPage.Button(action: .no, title: "Not done")]
        case .pairingPromptSeen:
            page.prompt = "Did iOS show a Bluetooth pairing request, and did you tap Pair?"
            page.buttons = [yes, no]
        case .pairingPromptSeenAgain:
            page.prompt = "Did iOS show a pairing request again?"
            page.buttons = [yes, no]
        case .showKey(let groups):
            page.prompt = "This is the ring's key."
            page.entry = .keyGroups(groups)
            page.buttons = [WizardPage.Button(action: .yes, title: "I wrote it down"), WizardPage.Button(action: .no, title: "Cancel")]
        case .enterKey:
            page.prompt = "Type the key you wrote down."
            page.entry = .key
            page.buttons = check
        case .enterExistingKey(let fingerprint):
            page.prompt = "Your server holds a key for this ring (fingerprint \(fingerprint)). Type that key from your written copy."
            page.entry = .key
            page.buttons = check
        case .approveBundling(fetchRefused: true):
            page.prompt = "The ring refused to send its full history (2f 02 00 41). Turning bundling on should fix that. Send the command that turns it on (2f 02 03 01)?"
            page.buttons = [WizardPage.Button(action: .yes, title: "Turn it on"), WizardPage.Button(action: .no, title: "Leave it off")]
        case .approveBundling(fetchRefused: false):
            page.prompt = "The ring reports bundling off. Send the command that turns it on (2f 02 03 01)?"
            page.buttons = [WizardPage.Button(action: .yes, title: "Turn it on"), WizardPage.Button(action: .no, title: "Leave it off")]
        }
        return page
    }

    /// The page of a run's outcome: RingCore's text, the latch while it is set, and the buttons it allows.
    static func outcomePage(_ outcome: PairingOutcome, serial: String, lastShown: OwnerPromptAdapter.Shown?,
                            state: AppState?, startedOver: Bool = false) -> WizardPage {
        var page: WizardPage
        switch outcome {
        case .finished:
            // R17's closing page, or a take-over's (RA9).
            let closing = lastShown.flatMap { [.r17, .ra9].contains($0.step) ? $0 : nil }
            page = WizardPage(kind: .finished, step: closing?.step ?? .r17, text: closing?.message ?? "")
            page.buttons = [WizardPage.Button(action: .done, title: "Done")]
            return page
        case .stopped(let step, let reason):
            page = WizardPage(kind: .stopped, step: step, text: reason)
            page.latchReason = state?.syncLatch?.reason
        case .latched(let reason):
            // RingCore's latch page (R10, R12, R13) holds the reason; another last page is not about the latch.
            let own = lastShown.map { $0.message.contains(reason) } == true
            page = WizardPage(kind: .latched, step: lastShown?.step, text: own ? lastShown?.message ?? "" : "")
            page.latchReason = state.map { $0.syncLatch?.reason } ?? reason
            // wizard-2: RingCore's stop texts say it; a latch without RingCore's page says it here.
            if !page.text.contains("Forget This Device"), let w = state?.wizard, w.serial == serial, PairingFlow.keyMayBeOnTheRing(w) {
                page.text = page.text.isEmpty ? PairingFlow.noForgetText : page.text + " " + PairingFlow.noForgetText
            }
        }
        // While the latch is set nothing connects, so no Retry; Start over is allowed and keeps the latch, and
        // the two taps go in either order (A28 §3.2). R12's and R13's latch (acked, authOk) never offer it.
        let latched = page.latchReason != nil
        page.buttons = [WizardPage.Button(action: latched ? .clearStop : .retry, title: latched ? "Clear the stop" : "Retry")]
        // Amendment 29 §5.5: a take-over whose stop closed its wizard (RA1's closing stops, RA6's latches) offers
        // no Retry; an RA1 stop before the wizard opened keeps it.
        if !latched, let step = page.step, PairingFlow.isTakeOver(step),
           state?.wizard.map({ $0.serial == serial && $0.part == "adopt" }) != true {
            var closed = true
            if step == .ra1 { closed = false }
            if case .stopped(.ra1, let reason) = outcome { closed = PairingFlow.closesTakeOver(.ra1, reason) }
            if closed { page.buttons = [] }
        }
        // P1's key restore (a P2 stop with no wizard of this ring) sends nothing to the ring, so it keeps Retry
        // while the latch is set where Retry can change the outcome (a mistyped key, no server, no escrow yet):
        // not once the key is back, nor while R11's report is pending (WP-P C).
        if latched, case .stopped(.p2, let reason) = outcome, state?.wizard?.serial != serial,
           ![PairingFlow.keyRestoredText, PairingFlow.restoreUnverifiedText].contains(reason) {
            page.buttons.insert(WizardPage.Button(action: .retry, title: "Retry"), at: 0)
        }
        if !startedOver, startOverAllowed(state?.wizard, serial: serial) {
            page.buttons.append(WizardPage.Button(action: .startOver, title: "Start over"))
        }
        if let w = state?.wizard, w.serial == serial, PairingFlow.abandonAllowed(w) {
            page.buttons.append(WizardPage.Button(action: .abandon, title: "Abandon this pairing"))
        }
        // No wizard of this ring: nothing of it to keep, so the serial may have been mistyped (review item 6).
        if !latched, state?.wizard?.serial != serial {
            page.buttons.append(WizardPage.Button(action: .done, title: "Change the serial"))
        }
        return page
    }

    /// `PairingFlow.startOver()` changes the wizard (a1 G1-2, U:18, A28 §3.1): an open wizard in part
    /// "reset", our key not acknowledged and not authenticated, and not an outstanding install with a
    /// `.keyed` probe. Mirrors its guards, so that no page offers a Start over it would refuse. It resets the
    /// open wizard whatever its ring, so only a page of that ring (`serial`) offers it: a run for another
    /// ring stops at P1 and must not reset the saved one.
    static func startOverAllowed(_ w: WizardState?, serial: String) -> Bool {
        guard let w, w.serial == serial, w.part == "reset", w.installState != .acked, !w.authOk else { return false }
        let outstanding = (w.installState == .sent || w.installState == .unknown) && w.installAttempts >= 1
        return !(outstanding && w.probeClass == ProbeClass.keyed.rawValue)
    }

    // MARK: The owner's taps

    /// A button of a page `page` returned, as drawn (review item 15): it acts for that page only. An answer
    /// to a question no longer open does nothing (the adapter drops it by its id); any other button does
    /// nothing once its page's epoch has moved on, or once the page the state makes now no longer offers it
    /// (checked in the action's own claim: a latch set since takes Retry away without moving the epoch); a
    /// Clear clears only the latch it was drawn with. `text` is what the page's entry holds.
    public func perform(_ button: WizardPage.Button, text: String = "") async {
        guard let mine = button.epoch else { return }
        switch button.action {
        case .yes, .no, .submit, .cancel:
            guard let questionId = button.questionId else { return }
            let action = button.action
            let answer: OwnerAnswer = action == .yes ? .yes : action == .no ? .no : action == .submit ? .text(text) : .cancelled
            prompt.answer(questionId, answer)
        case .start:
            await start(serial: text.trimmingCharacters(in: .whitespaces), epoch: mine, tapped: .start)
        case .takeOver:
            await takeOver(serial: text.trimmingCharacters(in: .whitespaces), epoch: mine)
        case .confirmTakeOver:
            guard let serial = lock.withLock({ epoch == mine ? confirming : nil }) else { return }
            await start(serial: serial, epoch: mine, tapped: .confirmTakeOver, takeOver: true)
        case .retry:
            // A run that stopped in a take-over retries as one, so a Retry never enters P1 (amendment 29 §5.5).
            guard let (serial, takeOver) = lock.withLock({ epoch == mine ? result.map { ($0.serial, $0.takeOver || Self.inTakeOver($0)) } : nil })
            else { return }
            await start(serial: serial, epoch: mine, tapped: .retry, takeOver: takeOver)
        case .startOver:
            await startOver(epoch: mine)
        case .abandon:
            abandon(epoch: mine)
        case .clearStop:
            await clearStop(epoch: mine, shown: button.latch)
        case .done:
            lock.withLock {
                guard epoch == mine, offered(.done) else { return }
                result = nil
                confirming = nil
                epoch += 1
            }
            notify()
        }
    }

    /// The wizard's screen went away. Cancels run's task while the waiting page is up or no page of run's
    /// has come yet: the owner left while a sync was finishing.
    public func leave() {
        guard let leave = lock.withLock({ running ? leaving : nil }), prompt.question == nil else { return }
        let shown = prompt.lastShown
        guard shown == nil || shown?.step == .syncWait else { return }
        log.note("pairing", "wizard: the owner left the waiting page")
        leave.fire()
    }

    // MARK: Runs

    /// Whether the page the model and the current state make offers `action`. With the lock held: like
    /// `makeFlow`, it reads the state (the store never calls the model).
    private func offered(_ action: WizardPage.Action) -> Bool {
        guard !running else { return false }
        if result == nil, confirming != nil { return action == .confirmTakeOver || action == .done }
        guard let result else { return action == .start || (action == .takeOver && (try? state.read())?.wizard == nil) }
        return Self.outcomePage(result.outcome, serial: result.serial, lastShown: result.lastShown, state: try? state.read(),
                                startedOver: result.startedOver).actions.contains(action)
    }

    private static func inTakeOver(_ result: (serial: String, outcome: PairingOutcome, lastShown: OwnerPromptAdapter.Shown?,
                                              startedOver: Bool, takeOver: Bool)) -> Bool {
        if case .stopped(let step, _) = result.outcome { return PairingFlow.isTakeOver(step) }
        return result.lastShown.map { PairingFlow.isTakeOver($0.step) } ?? false
    }

    /// Take over (amendment 29 §5.2): at once, unless this phone already syncs the ring (an entry and no sync
    /// latch); then the confirmation page first.
    private func takeOver(serial: String, epoch mine: Int) async {
        guard ServerClient.isSerial(serial) else { return }
        let now = try? state.read()
        guard now?.rings[serial] != nil, now?.syncLatch == nil else {
            return await start(serial: serial, epoch: mine, tapped: .takeOver, takeOver: true)
        }
        let asked: Bool = lock.withLock {
            guard epoch == mine, offered(.takeOver) else { return false }
            confirming = serial
            epoch += 1
            return true
        }
        if asked { notify() }
    }

    /// One `run` for `serial`, unless one is in flight or, for an owner's action, its page's `epoch` has
    /// moved on or the page no longer offers the `tapped` button. Returns once it has returned and its
    /// page is up. `takeOver`: the run opens a take-over when no wizard is open.
    func start(serial: String, epoch from: Int? = nil, tapped: WizardPage.Action? = nil, takeOver: Bool = false) async {
        guard ServerClient.isSerial(serial) else { return }
        var stale = false
        let leave: Leave? = lock.withLock {
            guard !running else { return nil }
            guard from == nil || from == epoch, tapped.map(offered) ?? true else {
                stale = true
                return nil
            }
            running = true
            epoch += 1
            runsStarted += 1
            runSerial = serial
            result = nil
            notice = nil
            confirming = nil
            prompt.clear()
            let leave = Leave()
            leaving = leave
            return leave
        }
        guard let leave else {
            log.note("pairing", stale ? "wizard: start dropped, its page is gone" : "wizard: start ignored, a run is in flight")
            return
        }
        notify()
        await retriesReturned()
        let run: PairingFlow = lock.withLock {
            if let kept = flow, kept.serial == serial, kept.made.reusable() { return kept.made.flow }
            let made = makeFlow(serial)
            flow = (serial, made)
            return made.flow
        }
        log.note("pairing", "wizard: run started")
        let endRun = await duringRun()
        let outcome = await withTaskGroup(of: PairingOutcome?.self) { group -> PairingOutcome in
            group.addTask { await run.run(serial: serial, takeOver: takeOver) }
            group.addTask {
                await leave.wait()
                return nil
            }
            var ended = PairingOutcome.stopped(at: .syncWait, reason: "")
            for await next in group {
                guard let next else {
                    group.cancelAll()   // the owner left: run's task is cancelled, and its outcome is next
                    continue
                }
                ended = next
                group.cancelAll()
                break
            }
            return ended
        }
        let lastStep: (@Sendable () async -> Void)? = lock.withLock {
            defer { stepEnd = nil }
            return stepEnd
        }
        await lastStep?()
        await endRun()
        if case .stopped(at: .syncWait, _) = outcome { recheckArming() }
        let shown = prompt.lastShown
        lock.withLock {   // `running` kept every other writer out since the claim: this run's epoch is current
            result = (serial, outcome, shown, false, takeOver)
            epoch += 1
            leaving = nil
            running = false
        }
        log.note("pairing", "wizard: run ended (\(Self.describe(outcome)))")
        notify()
    }

    /// "Start over" (`PairingFlow.startOver()`), then a run from where it leads; while the latch is set, the
    /// run waits for "Clear the stop" (run connects only once the latch is cleared).
    private func startOver(epoch mine: Int) async {
        let claim: (serial: String, flow: PairingFlow)? = lock.withLock {
            guard !running, epoch == mine, offered(.startOver), let serial = result?.serial, let made = flow, made.serial == serial
            else { return nil }
            return (serial, made.made.flow)
        }
        guard let claim else { return }
        do {
            // Only the page's own ring: the serial is checked inside the update that resets it (review item 16).
            try claim.flow.startOver(serial: claim.serial)
        } catch {
            log.note("pairing", "wizard: start over refused")
            return
        }
        // A new flow from what the state now holds: a Start over to R2 clears the ring's identifier.
        lock.withLock { if epoch == mine { flow = nil } }
        log.note("pairing", "wizard: start over")
        let now = try? state.read()
        guard now?.syncLatch == nil, now != nil else {
            lock.withLock { if epoch == mine { result?.startedOver = true } }
            notify()
            return
        }
        await start(serial: claim.serial, epoch: mine)
    }

    /// "Abandon this pairing" (`PairingFlow.abandon(serial:)`), which RingCore refuses unless no install of the
    /// wizard may have reached the ring; then the start page, and a new flow for whatever is started next.
    private func abandon(epoch mine: Int) {
        let claim: (serial: String, flow: PairingFlow)? = lock.withLock {
            guard !running, epoch == mine, offered(.abandon), let serial = result?.serial, let made = flow, made.serial == serial
            else { return nil }
            return (serial, made.made.flow)
        }
        guard let claim else { return }
        let said: String?
        do {
            said = try claim.flow.abandon(serial: claim.serial)
        } catch {
            log.note("pairing", "wizard: abandon refused")
            return notify()
        }
        lock.withLock {
            flow = nil
            result = nil
            notice = said
            epoch += 1
        }
        log.note("pairing", "wizard: abandoned")
        notify()
    }

    /// "Clear the stop": `StateStore.clearLatch(shown:)` for the latch the page showed, after which the same
    /// outcome's page has no latch, or the run of a Start over tapped while the latch was set. A latch set
    /// since (a background drain's) is not the one the owner cleared: it stays, and the page shows it.
    private func clearStop(epoch mine: Int, shown: Pause?) async {
        guard let shown, let done = lock.withLock({ running || epoch != mine ? nil : result }) else { return }
        do {
            try state.clearLatch(shown: shown)
        } catch GuardError.notAllowed {
            return notify()
        } catch {
            log.note("pairing", "wizard: the stop could not be cleared")
            return
        }
        log.note("pairing", "wizard: the stop was cleared")
        if done.startedOver { return await start(serial: done.serial, epoch: mine) }
        notify()
    }

    /// `PairingFlow.retryPending(serial:)` for WP6d's `AppServices.setRetryPending`, on the app's one flow
    /// (made for `serial` when there is none yet). Skipped while a run is in flight (A23 §2: a new use of
    /// the flow only after the previous one returned); the background retries after its next session.
    public func retryPending(serial: String) async {
        let flow: PairingFlow? = lock.withLock {
            if running { return nil }
            retries += 1
            if let made = self.flow { return made.made.flow }   // `self.`: see page(nowMs:)
            let made = makeFlow(serial)
            self.flow = (serial, made)
            return made.flow
        }
        guard let flow else { return log.note("pairing", "wizard: pending retries skipped, a run is in flight") }
        await flow.retryPending(serial: serial)
        let waiting: [CheckedContinuation<Void, Never>] = lock.withLock {
            retries -= 1
            guard retries == 0 else { return [] }
            defer { retriesEnded = [] }
            return retriesEnded
        }
        waiting.forEach { $0.resume() }
    }

    /// Returns once no `retryPending` is in flight. Bounded: RingCore bounds each at `retryPendingBoundMs`,
    /// and none starts while `running` is set.
    private func retriesReturned() async {
        await withCheckedContinuation { (wake: CheckedContinuation<Void, Never>) in
            let now: Bool = lock.withLock {
                guard retries > 0 else { return true }
                retriesEnded.append(wake)
                return false
            }
            if now { wake.resume() }
        }
    }

    /// Bond question 1 is about to be asked: R5 has connected and checked the serial. The ring's
    /// identifier goes into the wizard state (`peripheral_id`).
    private func recordPeripheral() {
        guard let current = lock.withLock({ () -> (serial: String, made: WizardFlow)? in
            guard running, let serial = runSerial, let made = flow, made.serial == serial else { return nil }
            return (serial, made.made)
        }) else { return }
        let serial = current.serial
        guard let id = current.made.peripheralId() else {
            log.note("pairing", "wizard: the ring's Bluetooth identifier is not known at R5")
            return
        }
        do {
            try state.update { s in
                guard var w = s.wizard, w.serial == serial, w.peripheralId != id else { return }
                w.peripheralId = id
                s.wizard = w
            }
            log.note("pairing", "wizard: the ring's Bluetooth identifier recorded")
        } catch {
            log.note("pairing", "wizard: the ring's Bluetooth identifier could not be saved")
        }
    }

    static func describe(_ outcome: PairingOutcome) -> String {
        switch outcome {
        case .finished: return "finished"
        case .stopped(let step, _): return "stopped at \(step.rawValue)"
        case .latched: return "latched"
        }
    }
}

/// The owner left the waiting page. `wait` returns once `fire` was called, or when its task is cancelled.
final class Leave: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiter: CheckedContinuation<Void, Never>?

    func fire() {
        let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
            fired = true
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume()
    }

    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (wake: CheckedContinuation<Void, Never>) in
                let now: Bool = lock.withLock {
                    if fired || Task.isCancelled { return true }
                    waiter = wake
                    return false
                }
                if now { wake.resume() }
            }
        } onCancel: {
            let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
                defer { waiter = nil }
                return waiter
            }
            waiting?.resume()
        }
    }
}
