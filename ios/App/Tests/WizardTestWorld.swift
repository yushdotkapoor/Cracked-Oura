// The wizard screens' test world: the real PairingFlow, StateStore, SessionGate and DrainEngine behind
// WizardModel and OwnerPromptAdapter, with WP5c's scripted fakes. The fakes (SimClock, XorCipher, MemoryKeys,
// UIRing, UIServer) are in Sources/UI/Debug/ScriptedRing.swift, which the debug app's `-scriptedFakes` parts
// use too (review item 12); the SimExecutor, from RingCore/Tests/RingCoreTests/DrainSim.swift, is here.
// Every task runs on the SimExecutor and the SimClock, so a run is deterministic and takes no real time.
// The SimExecutor is a TaskExecutor, which iOS has from 18 (macOS 15); the tests build for iOS 17
// (ios/project.yml), so it is gated for that, and on an older OS `WizardWorld()` skips its test.
// The world runs on the DEBUG-only fakes, so it and the tests that use it build in debug builds only
// (review item 18); `swift build -c release --build-tests -Xswiftc -enable-testing` runs the others.

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

// MARK: - The simulation (DrainSim.swift)

/// Runs the jobs of the tasks `start` makes, and of their child tasks, on the test's thread in `runUntilIdle`.
final class SimExecutor: @unchecked Sendable {
    /// Whether this OS has `TaskExecutor`.
    static var isAvailable: Bool {
        if #available(macOS 15, iOS 18, tvOS 18, watchOS 11, visionOS 2, *) { return true }
        return false
    }

    private let lock = NSLock()
    private var jobs: [UnownedJob] = []

    /// Starts `body` in a task whose jobs this executor runs.
    func start(_ body: @escaping @Sendable () async -> Void) {
        guard #available(macOS 15, iOS 18, tvOS 18, watchOS 11, visionOS 2, *) else { preconditionFailure("no TaskExecutor") }
        Task(executorPreference: self) { await body() }
    }

    func runUntilIdle() {
        guard #available(macOS 15, iOS 18, tvOS 18, watchOS 11, visionOS 2, *) else { preconditionFailure("no TaskExecutor") }
        while let job = lock.withLock({ jobs.isEmpty ? nil : jobs.removeFirst() }) {
            job.runSynchronously(on: asUnownedTaskExecutor())
        }
    }
}

@available(macOS 15, iOS 18, tvOS 18, watchOS 11, visionOS 2, *)
extension SimExecutor: TaskExecutor {
    func enqueue(_ job: consuming ExecutorJob) {
        let unowned = UnownedJob(job)
        lock.withLock { jobs.append(unowned) }
    }
}

/// The store's files, where a test runs `body` just before the `n`th next read of state.json: a change by
/// another thread between two of the model's reads. `body` must not use the store reading (its lock is held).
/// `failNextWrite()`: the next commit of state.json fails, as on a full disk.
final class HookedFiles: FileStore, @unchecked Sendable {
    let base: FileStore
    private let lock = NSLock()
    private var hook: (reads: Int, body: () -> Void)?
    private var failing = false

    func failNextWrite() { lock.withLock { failing = true } }

    init(base: FileStore) { self.base = base }

    func beforeRead(_ n: Int, _ body: @escaping () -> Void) { lock.withLock { hook = (n, body) } }

    func read(_ path: String) throws -> [UInt8]? {
        let run: (() -> Void)? = lock.withLock {
            guard path.hasSuffix("/state.json"), let now = hook else { return nil }
            hook = now.reads > 1 ? (now.reads - 1, now.body) : nil
            return now.reads > 1 ? nil : now.body
        }
        run?()
        return try base.read(path)
    }

    func writeDurably(_ path: String, _ data: [UInt8]) throws {
        let fail: Bool = lock.withLock {
            guard failing, path.hasSuffix("/state.json.tmp") else { return false }
            failing = false
            return true
        }
        if fail { throw CocoaError(.fileWriteOutOfSpace) }
        try base.writeDurably(path, data)
    }
    func rename(_ from: String, _ to: String) throws { try base.rename(from, to) }
    func remove(_ path: String) throws { try base.remove(path) }
    func list(_ directory: String) throws -> [String] { try base.list(directory) }
    func syncDirectory(_ directory: String) throws { try base.syncDirectory(directory) }
    func size(_ path: String) throws -> Int { try base.size(path) }
}

#if DEBUG   // the scripted fakes (Sources/UI/Debug) exist in debug builds only (review item 18)
// MARK: - The world

/// The app around the wizard's screens: the model, the adapter, the real flow (one per serial, made by the
/// model), the store, the gate and an engine for R16, over a scripted ring and server.
final class WizardWorld: @unchecked Sendable {
    static let start: UInt64 = 1_800_000_000_000
    let serial = "RING0001"
    let peripheralId = "4b1d8a5e-0c3f-4e7a-9b21-6d5f0e2c7a19"
    let executor = SimExecutor()
    let clock = SimClock(nowMs: WizardWorld.start)
    let root: String
    let files: DarwinFileStore
    /// `store`'s files; `files` with a hook.
    let hooks: HookedFiles
    let store: StateStore
    let gate = SessionGate()
    let keys: KeyStore
    let log = RecordingLog()
    /// The model's own log (not the flows'): `log`, after `ModelLog.hold`.
    let modelLog: ModelLog
    let ring: UIRing
    let server: UIServer
    let prompt: OwnerPromptAdapter
    private(set) var model: WizardModel!
    private let lock = NSLock()
    private var _flows: [PairingFlow] = []
    private var _engines: [DrainEngine] = []
    private var _rechecks = 0
    private var _pages: [WizardPage] = []
    private var _flowMadeAt: [Int] = []
    private var _readyPages = 0
    /// The background tasks `duringRun` began, by number: true while live (not ended, not expired).
    private var _runTimes: [Bool] = []
    private var _screenOn: [Bool] = []
    /// What the transport reports as the ring's identifier (nil: not yet known).
    var reportsPeripheral = true
    /// Runs each time the model reads the ring's identifier from the flow (R5, before it records it).
    var onPeripheralRead: (() -> Void)?

    var flows: [PairingFlow] { lock.withLock { _flows } }
    /// The R16 engine of each flow, in order.
    var engines: [DrainEngine] { lock.withLock { _engines } }
    var rechecks: Int { lock.withLock { _rechecks } }
    /// For each flow, how many lines `log` held when it was made.
    var flowMadeAt: [Int] { lock.withLock { _flowMadeAt } }
    /// P5's `readyPage` calls.
    var readyPages: Int { lock.withLock { _readyPages } }
    /// The background tasks begun, and those live now.
    var runTimesBegun: Int { lock.withLock { _runTimes.count } }
    var liveRunTimes: Int { lock.withLock { _runTimes.filter { $0 }.count } }
    /// Every task begun so far runs out of time, as iOS ends one in the background.
    func expireRunTimes() { lock.withLock { _runTimes = _runTimes.map { _ in false } } }
    /// What `screenOn` was told, in order, with repeats left out.
    var screenOn: [Bool] { lock.withLock { _screenOn } }
    /// Every page the model offered, in order: each change, and each page the loop saw.
    var pages: [WizardPage] { lock.withLock { _pages } }

    /// `keys`: the scripted fakes' by default; a test of the shipped store passes a KeychainStore.
    init(keys: KeyStore = MemoryKeys()) throws {
        self.keys = keys
        guard SimExecutor.isAvailable else { throw XCTSkip("the wizard's simulation needs TaskExecutor (iOS 18, macOS 15)") }
        PairingFlow.processEnded()   // each world is a new process: no run of an earlier test holds the slot
        root = NSTemporaryDirectory() + "ouraring-wizard-" + UUID().uuidString.lowercased()
        files = try DarwinFileStore(root: root + "/Ring")
        hooks = HookedFiles(base: files)
        store = StateStore(files: hooks, directory: files.root, notifier: SilentNotifier())
        ring = UIRing(clock: clock, serial: serial)
        server = UIServer(clock: clock)
        server.rings[serial] = RingInfo(serial: serial, state: "authorised", cutoverUtcMs: nil, resumeCursorMs: 0,
                                        recordsTotal: 0, keyEscrowed: false, keyFingerprint: nil, keyVerified: false,
                                        confirmedCopies: 0)
        server.backupLastOkMs = Self.start - 3_600_000
        prompt = OwnerPromptAdapter(clock: clock)
        modelLog = ModelLog(base: log)
        model = WizardModel(prompt: prompt, state: store, clock: clock, log: modelLog,
                            makeFlow: { [unowned self] _ in makeFlow() },
                            recheckArming: { [unowned self] in lock.withLock { _rechecks += 1 } },
                            readyPage: { [unowned self] in lock.withLock { _readyPages += 1 } },
                            duringRun: { [unowned self] in
                                let id = lock.withLock {
                                    _runTimes.append(true)
                                    return _runTimes.count - 1
                                }
                                return { [unowned self] in lock.withLock { _runTimes[id] = false } }
                            },
                            screenOn: { [unowned self] on in lock.withLock { if _screenOn.last != on { _screenOn.append(on) } } })
        model.onChange { [unowned self] in note(model.page) }
    }

    deinit { try? FileManager.default.removeItem(atPath: root) }

    /// An engine of this ring over the same transport, store, keys and gate (AppServices.engine's parts).
    func makeEngine() -> DrainEngine {
        DrainEngine(DrainDependencies(
            transport: ring, cipher: XorCipher(), digest: CryptoKitDigest(), clock: clock, zone: TestZone(),
            ids: SystemIDSource(), state: store, keys: keys, sink: NoSink(), notifier: SilentNotifier(), log: log,
            appInfo: (app: "1.0 (1)", os: "iOS 17.5", model: "iPhone15,2"), gate: gate))
    }

    private func makeFlow() -> WizardFlow {
        let engine = makeEngine()
        let flow = PairingFlow(transport: ring, cipher: XorCipher(), digest: CryptoKitDigest(), clock: clock, zone: TestZone(),
                               server: server, keys: keys, owner: prompt, state: store, drain: engine,
                               notifier: SilentNotifier(), log: log, gate: gate,
                               keyedProbeReply: .refused)   // explicit: .unknown or .battery stops before R2 (WP-P B)
        let at = log.lines.count
        lock.withLock {
            _flows.append(flow)
            _engines.append(engine)
            _flowMadeAt.append(at)
        }
        return WizardFlow(flow: flow, peripheralId: { [unowned self] in
            onPeripheralRead?()
            return reportsPeripheral ? peripheralId : nil
        })
    }

    private func note(_ page: WizardPage) {
        lock.withLock { if _pages.last != page { _pages.append(page) } }
    }

    /// The page up now, noted in `pages`.
    @discardableResult
    func look() -> WizardPage {
        let page = model.page
        note(page)
        return page
    }

    var state: AppState { try! store.read() }
    var wizard: WizardState? { state.wizard }

    // MARK: Driving

    /// Starts `body` on the simulation; `drive` runs it.
    @discardableResult
    func spawn(_ body: @escaping @Sendable () async -> Void) -> ResultFlag {
        let done = ResultFlag()
        executor.start {
            await body()
            done.set()
        }
        executor.runUntilIdle()
        return done
    }

    /// The owner taps a button of the page now up (none: nothing happens).
    @discardableResult
    func tap(_ action: WizardPage.Action, text: String = "") -> ResultFlag { perform(model.page.button(action), text: text) }

    /// The owner taps `button` as the view drew it, on a page that may no longer be up (none: nothing happens).
    @discardableResult
    func perform(_ button: WizardPage.Button?, text: String = "") -> ResultFlag {
        guard let button else {
            let nothing = ResultFlag()
            nothing.set()
            return nothing
        }
        return spawn { [model] in await model!.perform(button, text: text) }
    }

    /// Runs the simulation until `condition` holds, answering each question with `owner` (default: the
    /// owner of WP5c's ScriptedOwner: yes to every confirmation, no to the second pairing prompt, the key
    /// typed back as shown). Returns false when nothing is left to run first.
    @discardableResult
    func drive(until condition: () -> Bool, owner: ((WizardPage) -> (WizardPage.Action, String)?)? = nil,
               maxSteps: Int = 2_000_000) -> Bool {
        var groups: [String] = []
        for _ in 0 ..< maxSteps {
            executor.runUntilIdle()
            let page = model.page
            note(page)
            if condition() { return true }
            if page.kind == .question {
                if case .keyGroups(let shown) = page.entry { groups = shown }
                if let (action, text) = owner?(page) ?? Self.defaultAnswer(page, groups: groups) {
                    tap(action, text: text)
                    continue
                }
            }
            guard clock.advance() else { return condition() }
        }
        return false
    }

    static func defaultAnswer(_ page: WizardPage, groups: [String]) -> (WizardPage.Action, String)? {
        if page.prompt == "Did iOS show a pairing request again?" { return (.no, "") }
        if page.entry == .key { return (.submit, groups.joined(separator: " ")) }
        return (.yes, "")
    }

    /// Taps Start (or the page's `action`) and drives the run to its end.
    @discardableResult
    func run(_ action: WizardPage.Action = .start, owner: ((WizardPage) -> (WizardPage.Action, String)?)? = nil,
             file: StaticString = #filePath, line: UInt = #line) -> WizardPage {
        let done = tap(action, text: action == .start ? serial : "")
        XCTAssertTrue(drive(until: { done.isSet }, owner: owner), "the run never ended", file: file, line: line)
        return model.page
    }

    /// The steps of the pages run showed, in order, once each time they came up.
    var steps: [PairingStep] {
        pages.compactMap { [.working, .question, .waiting].contains($0.kind) ? $0.step : nil }
            .reduce(into: []) { if $0.last != $1 { $0.append($1) } }
    }

    func setWizard(_ change: (inout WizardState) -> Void) throws {
        try store.update { s in
            var w = s.wizard!
            change(&w)
            s.wizard = w
        }
    }
}
#endif

/// The model's log. `hold(line)` stops the next action of the model that notes `line`, on that action's
/// own thread, until `release()`: a test runs the simulation meanwhile, as if that thread had paused there.
final class ModelLog: Log, @unchecked Sendable {
    private let base: Log
    private let lock = NSLock()
    private var held: String?
    private let reached = DispatchSemaphore(value: 0)
    private let gate = DispatchSemaphore(value: 0)

    init(base: Log) { self.base = base }

    func note(_ category: String, _ message: String) {
        let line = "[\(category)] \(message)"
        let hold: Bool = lock.withLock {
            guard held == line else { return false }
            held = nil
            return true
        }
        if hold {
            reached.signal()
            _ = gate.wait(timeout: .now() + 10)   // bounded: a test that never releases fails, it does not hang
        }
        base.note(category, message)
    }

    func hold(_ line: String) { lock.withLock { held = line } }
    /// Waits (at most 10 s) until an action is held.
    func waitHeld() -> Bool { reached.wait(timeout: .now() + 10) == .success }
    func release() { gate.signal() }
}

/// Runs `body` on its own thread, off the simulation (an action a test holds with `ModelLog.hold`).
func offSimulation(_ body: @escaping @Sendable () async -> Void) -> ResultFlag {
    let done = ResultFlag()
    Task.detached {
        await body()
        done.set()
    }
    return done
}

extension ResultFlag {
    /// Waits (at most 10 s, wall clock) until it is set.
    func waitSet() -> Bool {
        let deadline = Date() + 10
        while !isSet, Date() < deadline { usleep(1_000) }
        return isSet
    }
}

final class ResultFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    var isSet: Bool { lock.withLock { done } }
    func set() { lock.withLock { done = true } }
}
