// RingCore's `OwnerPrompt` for the app's wizard pages (design v3 WP6c, v3:1614; G1).
//
// `PairingFlow.run` calls `show` for each page and `ask` for each question. The adapter keeps the last page
// and the one open question and tells its listener; the wizard's page model (UI/WizardModel.swift) reads
// them. `ask` returns the owner's answer to that question, or `.cancelled` once run's task is cancelled. An
// answer is taken only for the question still open, by its id: a second tap, or a tap on a page that has
// been replaced (the key page once the key-entry page is up), changes nothing. P5's warning is shown with
// an open question of its own (`question` nil) and `show` returns once the owner continues: the next page
// would otherwise replace it before it could be read.

import Foundation
import RingCore

public final class OwnerPromptAdapter: OwnerPrompt, @unchecked Sendable {
    /// A page `run` showed.
    public struct Shown: Equatable, Sendable {
        public let step: PairingStep
        public let message: String
        /// Phone time when it was shown (the waiting page's delay).
        public let atMs: UInt64
    }

    /// The question `run` asked and the owner has not answered yet.
    public struct Open: Sendable {
        public let id: Int
        /// nil: the page `show` keeps up until the owner continues (`waitsForOwner`).
        public let question: OwnerQuestion?
    }

    /// Pages `show` returns from only once the owner continues: P5's warning, read before part 2 (review item 7).
    static let waitsForOwner: Set<PairingStep> = [.p5]

    private let clock: RingClock
    private let lock = NSLock()
    // All below is guarded by `lock`.
    private var shown: Shown?
    private var open: (id: Int, question: OwnerQuestion?, answer: CheckedContinuation<OwnerAnswer, Never>)?
    private var lastId = 0
    private var changed: @Sendable () -> Void = {}
    private var asking: @Sendable (OwnerQuestion) -> Void = { _ in }
    private var showing: @Sendable (PairingStep) async -> Void = { _ in }

    public init(clock: RingClock) { self.clock = clock }

    /// `handler` runs after each page, question and answer, outside the lock.
    func onChange(_ handler: @escaping @Sendable () -> Void) { lock.withLock { changed = handler } }

    /// `handler` runs when `run` asks a question, before the question is open.
    func beforeAsking(_ handler: @escaping @Sendable (OwnerQuestion) -> Void) { lock.withLock { asking = handler } }

    /// `handler` runs when `run` shows a page, before it is shown; `show` waits for it.
    func beforeShowing(_ handler: @escaping @Sendable (PairingStep) async -> Void) { lock.withLock { showing = handler } }

    public var lastShown: Shown? { lock.withLock { shown } }

    public var question: Open? { lock.withLock { open.map { Open(id: $0.id, question: $0.question) } } }

    /// Forgets the last page, before a new run. A run's questions are all answered before it returns.
    func clear() { lock.withLock { shown = nil } }

    public func show(step: PairingStep, message: String) async {
        let before = lock.withLock { showing }
        await before(step)
        let now = clock.nowMs()
        let handler = lock.withLock {
            shown = Shown(step: step, message: message, atMs: now)
            return changed
        }
        handler()
        if Self.waitsForOwner.contains(step) { _ = await wait(for: nil) }
    }

    public func ask(_ question: OwnerQuestion) async -> OwnerAnswer { await wait(for: question) }

    private func wait(for question: OwnerQuestion?) async -> OwnerAnswer {
        let (id, before): (Int, @Sendable (OwnerQuestion) -> Void) = lock.withLock {
            lastId += 1
            return (lastId, asking)
        }
        if let question { before(question) }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (answer: CheckedContinuation<OwnerAnswer, Never>) in
                // A cancel before the question is open is seen here; one after it, by the handler below.
                let handler: (@Sendable () -> Void)? = lock.withLock {
                    if Task.isCancelled { return nil }
                    open = (id, question, answer)
                    return changed
                }
                if let handler { handler() } else { answer.resume(returning: .cancelled) }
            }
        } onCancel: {
            self.take(id)?.resume(returning: .cancelled)
        }
    }

    /// The owner's answer to question `id`. False, and nothing changes, unless that question is still open.
    @discardableResult
    public func answer(_ id: Int, _ answer: OwnerAnswer) -> Bool {
        guard let waiting = take(id) else { return false }
        waiting.resume(returning: answer)
        lock.withLock { changed }()
        return true
    }

    private func take(_ id: Int) -> CheckedContinuation<OwnerAnswer, Never>? {
        lock.withLock {
            guard let current = open, current.id == id else { return nil }
            open = nil
            return current.answer
        }
    }
}
