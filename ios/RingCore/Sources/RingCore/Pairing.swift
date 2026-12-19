// The pairing wizard's logic (design v3 G1 with amendment 1 G1-1, G1-2; amendment 3 C3-G4 (the WP5c block),
// C3-G6, C3-A2; amendment 14 G-3, G-4, G-5, G-6; amendment 15 G-5; amendment 16 G-5; the Project Agent's
// rulings S1 and S2 on amendment 15; amendments 22, 25, 26 and 28 as amendment 28 §2's WP5c row reads them).
//
// `PairingFlow` runs the steps P1 to P5 and R1 to R17 behind injected protocols; the app supplies the pages
// (`OwnerPrompt`). Every step persists what it learned through `StateStore.update` before it moves on, and
// `run` resumes from that state as G1's interruption table says:
//
//   P1-P5   the first step whose flag is not set
//   R1-R4   R1 while `owner_reset_confirmed` is not set (refused while `KEYED_PROBE_REPLY` is not `.refused`:
//           a stop before R1, no ring command); else, while no install of this wizard was sent, the first of
//           R3 and R4 the owner has not confirmed since R2 (ios-app-flow-2); else R5
//   R5-R8   R5, with `bond_proven`, `probe_class` and `reset_evidence` cleared (a `KEYED` probe is kept: the
//           wizard then stops without touching the ring until "Start over"; unless an install of this wizard
//           was sent before, amendment 25: then R6's probe runs again)
//   R9      `install_state` "sent" is "unknown": reconnect, probe, decide (a1 G1-2)
//   R10     R10 (the install was acknowledged)
//   R11     R11; once R12 passed, `retryPending` also retries it
//   R12     R12
//   R13-R15 R13 (nothing persisted tells R13, R14 and R15 apart; all three are safe to repeat)
//   R16     R16 when this flow saw R16 fail since it was made (the owner's "Retry"), else R13; R13 with the
//           bundling page offered when this flow saw R16's fetch refused (`2f 02 00 41`, v3:1142)
//
// "Abandon this pairing" (`abandon`) closes the wizard only while no install of it may have reached the ring
// (`abandonAllowed`; v3 G1's "Owner abandons" column for P1 to R8). P1 refuses a ring this phone already
// holds an entry of, and retries its pending registration instead (ios-core-state-2); if the phone lacks that
// ring's key, P1 only puts the server's escrowed key back from the owner's copy (`restoreKey`): nothing is
// sent to the ring and no wizard is opened.
//
// Our key may be on the ring once an install of this wizard was sent (`install_sent_before`, amendment 25 as
// amendment 28 changes it). While the flag is true a `.keyed` probe at R6 or R8 does not stop: the
// acknowledgement is inferred and R10 authenticates once, without R7 or R8's server checks; "Start over"
// leads to R5; a "no" to bond question 1 goes on to R6 (R7 still precedes every install); and no page or
// stop advises a reset or Forget This Device (§3.2's text replaces such advice), except R9's stop once every
// install was refused outright (`everyInstallRefused`, audit wizard-1); every other stop says not to use
// Forget This Device (`warnedAgainstForget`, audit wizard-2). Only a result 01 or 03
// (after the block, or refusing the nonce request) clears the flag; it latches and sets "refused", and Start
// over then leads to R2.
//
// The wizard sends every command through its own `CommandSender` with `SendContext(inPairing: true, wizard:)`
// carrying the wizard state as last committed, so the Allowlist checks each install and authentication frame
// against the persisted conditions. It reads each connection's notification stream from one task (`RingLink`)
// and holds no connection between the scopes below; each scope ends with `transport.disconnect()` and the end
// of its reader:
//
//   R5-R6            first connection after "Forget This Device"
//   R7-R10           the bond proof's reconnect (twice at most), then R8, R9 and R10 on the same link
//   R9 (unknown)     reconnect after a lost install, probe, then R8-R10 on that link
//   R12-R15          the reconnect test, then R13, R14 and R15 on the same link; it ends before R16 (a14 G-6)
//
// The wizard holds the ring's connection from the first of these scopes it opens in a run (R5, or the
// resumed step) to the hand-over before R16 (amendment 17 G-5 rule 6). Meanwhile `gate.pairingSerial` names
// the ring (set through `setPairingSerial(_:)` and the `onAppExecutor` hop, T G-5 rules 6 and 10, amendment 23 §4
// point 4), so that the app does not cancel the wizard's link after a skipped background session (rule 4);
// it is nil from the hand-over on and after every exit. An exit while the wizard holds the connection leaves
// exactly one `transport.disconnect()` after the last connect or page: the end of the scope it leaves, or of a
// scope that ended after the last page (`closedSincePage`); only when neither applies, one call of its own.
// After the hand-over the wizard makes no transport call on any path, so its exit never cuts a background
// session (review-amend16 G5-D).
//
// The session gate (G-5 rule 8, amendment 23 §2): `run` awaits `gate.enterPairing()` at its start, so the
// wizard touches no ring while a session runs. While that call waits the owner sees `finishingSyncText` with
// step `.syncWait` (amendment 22 item 5), decided from the gate's `pairingWaits`. After `.withdrawn` (the
// owner left that page and the app cancelled `run`'s task) `run` returns `.stopped(at: .syncWait, …)` with
// no `leavePairing()` and nothing sent. After `.entered` it calls `leavePairing()` exactly once: at once
// after R16's session, before R17's page or the "Retry" page (amendment 15 G-5; A28 §7.10), or on its exit.
// A task cancelled after the grant shows, persists and writes nothing more and stops at the last step it
// showed (A28 §7.10). One wizard runs at a time in the process, whatever the number of `PairingFlow` values
// (amendment 23 §2). A "Retry" of R16 is a new call of `run`, which again awaits `enterPairing()` first and
// then runs only R16.
//
// Logging follows G2 "Logging": tags, counts, lengths, status codes, never a key, nonce, block or serial.

// Not in the J test build (RING_J_TEST, design v3 J): it can neither pair nor sync.
#if !RING_J_TEST
import Foundation

/// The process's one wizard slot: `state.json` holds one wizard and the app has one gate, so at most one
/// `PairingFlow.run` runs in the process, whichever `PairingFlow` value it is called on.
final class WizardSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false

    /// Takes the slot; false when a wizard runs.
    func take() -> Bool {
        lock.withLock {
            if taken { return false }
            taken = true
            return true
        }
    }

    func release() { lock.withLock { taken = false } }

    var isTaken: Bool { lock.withLock { taken } }
}

/// How a call of `PairingFlow.run` ended (C3-G4).
public enum PairingOutcome: Equatable, Sendable {
    case finished
    /// The wizard stopped before `at` was complete. `reason` is the page text; the next `run` resumes.
    case stopped(at: PairingStep, reason: String)
    /// The sync latch was set (G3); only the owner clears it.
    case latched(reason: String)
}

public final class PairingFlow: @unchecked Sendable {
    // The bounds the design gives, and two it does not (marked).
    /// Not in the design: a connect of the wizard, which at R5 may include the owner tapping "Pair".
    static let connectTimeoutMs: UInt64 = 60_000
    /// A reply to a read, the probe, the nonce and the authentication result (G2: 5 s).
    static let replyTimeoutMs: UInt64 = 5_000
    /// R9: "send `24 10 <key>` and wait 5 s".
    static let installTimeoutMs: UInt64 = 5_000
    /// Not in the design: each of R7's read-only probes.
    static let readOnlyProbeTimeoutMs: UInt64 = 2_000
    /// R7 and R12: "disconnect, wait 5 s, connect".
    static let reconnectPauseMs: UInt64 = 5_000
    /// R12: "hold the link 30 s".
    static let holdMs: UInt64 = 30_000
    /// R14: the quiet window after `12 09` (v3 G "Replies used below").
    static let clockSettleMs: UInt64 = 1_000
    /// Not in the design: how often the wizard looks at the gate until `enterPairing()` has either set it or
    /// is seen waiting for a session (the waiting page, amendment 17 rule 8).
    static let gateLookMs: UInt64 = 50
    /// P1 and R1: `backup.last_ok_at_ms` under 48 hours old.
    static let backupMaxAgeMs: UInt64 = 48 * 3_600_000
    /// `retryPending` gives up after 10 s (C3-G4).
    static let retryPendingBoundMs: UInt64 = 10_000
    /// R9 never sends a third install without "Start over" (a1 G1-2; the Allowlist's `install_attempts <= 2`).
    static let maxInstalls = 2
    /// R7: "if step 2 fails twice, the wizard stops before the install".
    static let bondProofAttempts = 2
    /// R10, R12, R13: "a second authentication with no 00 latches" (v3 G1, G3).
    static let authFailuresToLatch = 2

    static let partPrepare = "prepare"
    static let partReset = "reset"
    /// A take-over of a ring that holds our key (amendment 29 §5).
    static let partAdopt = "adopt"
    /// The Keychain account of a typed key until RA6's 00 (amendment 29 §5.6 point 3).
    static func pendingKeyAccount(_ serial: String) -> String { serial + ".pending" }
    /// WP-CR's drain pause after a controlled reset; RA6's commit clears it (amendment 29 §5.3).
    static let resetSentPause = "reset_sent"

    /// R12's failure page (v3:1000).
    public static let reconnectFailureText = "The key is installed and saved on this phone, on the server and in your written copy. The phone could not reconnect to the ring. Do not use Forget This Device. Put the ring on its charger next to the phone and tap Retry. If this keeps failing, the ring may no longer accept this phone, and no way to reset a Ring 5 without a working connection is known."
    static let startOverToR2Text = "Tap Start over. Turn the Oura app's Bluetooth access back on, reset the ring in the Oura app again, then repeat the steps."
    /// a1:390's text while the sync latch is set: `run` connects only after `clearLatch` (the PA's ruling 3).
    static let latchedStartOverToR2Text = "Clear the stop on this page, then tap Start over. Turn the Oura app's Bluetooth access back on, reset the ring in the Oura app again, then repeat the steps."
    static let keyedText = "The ring answered that it holds a key, so it is not reset. Nothing more was sent to the ring. " + startOverToR2Text
    /// Amendment 22 item 1: the page in a state where the probe said `KEYED` while an install of this wizard
    /// was outstanding. It never advises a reset.
    static let keyedAfterOurInstallText = "The ring holds a key and this app sent one. Tap Retry to check that it is ours. " + noForgetText
    /// Also the resumed page after R10's authentication was refused, which sets "refused" too (gap-g5-1).
    static let refusedCause = "The ring refused the key, at its install or at the authentication that checks it; it may hold another key. No authentication is attempted until you start over."
    static let refusedText = refusedCause + " " + startOverToR2Text
    /// R9's refusal stop while `everyInstallRefused` (audit wizard-1, the PA's ruling): no install changed the
    /// ring, so the reset advice §3.2 forbids is given (`withoutResetAdvice` leaves this text).
    static let everyInstallRefusedText = "The ring refused this app's key, so the key is not on the ring. Tap Start over to send it again, or tap Abandon this pairing and set the ring up again with the Oura app: a reset ring accepts that, and so does one whose reset did not take. After Start over, Abandon this pairing comes back only if the ring refuses the key outright again."
    static let ambiguousBatteryText = "The ring answered the reset check with its battery level. Until the answer of a ring that holds a key has been measured (test J3), that answer cannot tell a reset ring from one with a key, so the pairing stops here. Nothing more was sent to the ring."
    static let twoInstallsText = "Two installs were sent and the ring still reports that it is reset. Nothing more will be sent. Tap Start over to repeat the steps from the first connection. " + noForgetText
    static let saveFailedText = "The app could not save the pairing state. Nothing more was sent to the ring; try again."
    static let notResetBeforeInstallText = "Nothing has been changed on the ring."
    /// R5-R8's stops: the owner reset the ring at R2, so "nothing has been changed" would mislead (v3:936,
    /// :990-991; audit wizard-3). With the flag true §3.2's rewrite replaces it, as it holds "set the ring up again".
    static let resetNotPairedText = "This app has not changed the ring, but you reset it in the Oura app, so it stays open to any phone in range: tap Retry to finish the pairing now, or set the ring up again with the Oura app."
    /// The start page after "Abandon this pairing" once the owner reset the ring at R2 (v3:990-991).
    public static let abandonedAfterResetText = "The pairing was abandoned. If the ring's reset took, it is open to any phone in range: set the ring up again with the Oura app, or start the pairing again here."
    /// wizard-2: ends every stop while our key may be on the ring (`keyMayBeOnTheRing`), unless it says so already.
    public static let noForgetText = "Do not use Forget This Device."
    /// Amendment 28 §3.2: what a page or stop says, while `install_sent_before` is true, where the text in force
    /// would advise a reset or Forget This Device, or say that nothing has been changed on the ring.
    static let flagText = "This app has sent its key to the ring, so the ring may hold it now. Do not reset the ring in the Oura app and do not use Forget This Device. Tap Start over: the app connects again and checks once which key the ring holds."
    /// §3.2's form on a stop that set the sync latch where Start over is allowed (R10, `"refused"`).
    static let flagLatchedText = "This app has sent its key to the ring, so the ring may hold it now. Do not reset the ring in the Oura app and do not use Forget This Device. Clear the stop on this page, then tap Start over: the app connects again and checks once which key the ring holds."
    /// The advice §3.2 forbids while the flag is true (its test 4's phrases, and "nothing has been changed").
    static let resetAdvice = ["reset the ring in the Oura app", "set the ring up again", "set up again with the Oura app",
                              "Forget This Device", "forget the ring", "Nothing has been changed"]
    /// Amendment 17 G-5 rule 8: shown while `enterPairing()` waits for a running session, with step `syncWait`
    /// (amendment 22 item 5); the app tells the page by that step.
    public static let finishingSyncText = "Finishing a sync with your ring…"
    /// The outcome's text when the owner left the waiting page: `.stopped(at: .syncWait, …)`, at the start of
    /// `run` and before a Retry of R16 (amendment 28 §7.5).
    static let leftText = "You left while a sync was finishing. Nothing more was sent to the ring."
    /// A28 §7.10: the stop after the run's task was cancelled once the gate was entered.
    static let interruptedText = "The pairing was interrupted. Tap Retry to go on."
    /// A connect that failed because Bluetooth is off or not allowed for this app (ios-app-flow-3).
    static let bluetoothOffText = "Bluetooth is off, or this app is not allowed to use it. In iOS Settings, turn Bluetooth on and allow it for this app, then tap Retry."
    /// R12's: the key is on the ring, so R12's warning stays (and §3.2's rewrite leaves it, as R12's failure text).
    /// Every stop once an install was sent ends so too (`warnedAgainstForget`).
    static let bluetoothOffAtR12Text = bluetoothOffText + " " + noForgetText
    /// P1 for a ring this phone already holds an entry of (ios-core-state-2).
    static let alreadyPairedText = "This phone already holds this ring's pairing, so there is nothing to set up again. It syncs by itself; go back to the Ring page to see how."
    static let alreadyPairedPendingText = "This phone already holds this ring's pairing, so there is nothing to set up again. Its registration with your server is still pending: the app tried it again just now, and retries it at every launch and after every sync. Check that your server can be reached, then tap Retry."
    /// The reset part refused while `KEYED_PROBE_REPLY` is not `.refused` (WP-O review; K5 for `.battery`).
    static let keyedProbeNotRefusedText = "This build does not pair: KEYED_PROBE_REPLY must be .refused (test J3, docs/dev/ring-device-tests.md) for the app to tell a reset ring from one that still holds a key. Nothing was sent to the ring; the key and its copies are kept."
    /// The restore refused: R11's report failed (any failure), so the server's copy was never confirmed as the
    /// key the ring holds, and with the key gone `retryPending` cannot confirm it.
    public static let restoreUnverifiedText = "This ring's key is not put back: your server's copy was never confirmed as the key the ring holds (the phone's report of it did not get through), and with the key gone from this phone that cannot be finished here. Retry and Clear the stop will not bring the key back. Nothing was changed. Keep this ring's entry and your written copy of the key for the recovery planned after the switch-over."
    /// P1 for a ring this phone holds an entry of but not its key (the absent-key latch): the restore's ends.
    public static let keyRestoredText = "This ring's key is back on this phone. Nothing was sent to the ring. Go back to the Ring page and clear the stop there: the ring syncs again at its next connect."
    static let noEscrowToRestoreText = "This phone holds this ring's pairing but not its key, and your server holds no copy of it, so the app cannot put it back. Nothing was changed. No new key can be used: the ring holds the old one."
    /// R16's session ended with the extended fetch refused (`2f 02 00 41`, v3:1142, design-app-2).
    static let fetchRefusedText = "The ring refused to send its history (2f 02 00 41); it may need bundling turned on. The key is installed. Tap Retry: the app connects again and asks before it turns bundling on. " + noForgetText
    /// R17's closing page, with the actions that cut this phone off from the keyed ring (audit runbook-2/3).
    static let r17Text = "The ring is set up. Its key is saved on this phone, on your server and in your written copy. " + neverListText
    /// The never-list in force (amendment 29 §11: no item lifts in WP-R5), on R17's and RA9's closing pages.
    static let neverListText = "Keep the Oura app without Bluetooth access: with it, the Oura app could replace the ring's key with its own. This phone is now the only way to reach the ring, and no way back is known if the phone loses its pairing with the ring. So never: use Forget This Device for the ring; use Reset All Settings, Reset Network Settings or Erase All Content and Settings (Settings > General > Transfer or Reset iPhone, and its Reset menu); delete this app; or build it with another team or bundle id. Do not force-quit this app: iOS then stops waking it for the ring until you open it again."

    // Take over (amendment 29 §5.5; WP-R5's interim texts).
    /// RA3's page, after RA1's last-upload line (audit 1 B-F1: RA1's page does not wait, RA3's does).
    static let takeOverIntroText = "If another phone of yours still syncs this ring, tap Not done and stop here."
    /// RA1's 404: a take-over needs a registered ring, so never the first pairing's `cli ring authorise` (audit 1 C-2).
    static let takeOverUnknownRingText = "Your server does not know this serial. Check it for typos and tap Change the serial. If it is right, stop and ask: a take-over needs a ring that is registered on your server."
    /// RA2's 400 `bad_body`: the server predates the take-over; the stop closes it, so syncs go on (audit 1 D-2).
    static let takeOverOldServerText = "Your server is older than this app. Update the server (deploy/update.sh), then tap Change the serial and Take over again. Nothing was sent to the ring."
    static let takeOverEndedText = "Ownership of this ring was ended on your server; it cannot be taken over."
    /// The start of RA1's texts for a ring in another state than "registered".
    static let takeOverStatePrefix = "Your server lists this ring as "
    static let takeOverResetPrefix = "Your server records that this ring was reset ("
    static let takeOverAuthorisedText = "Your server lists this ring as not registered. If this phone synced this ring before, wait for its next sync, which registers it again, and try again; otherwise see docs/disaster-restore.md."
    static let takeOverNoEscrowText = "Your server holds no copy of this ring's key (docs/disaster-restore.md). Nothing was sent to the ring."
    /// RA1 under a drain pause other than `reset_sent` (audit 1 B-F2).
    static let takeOverPausedText = "Ring sync is paused (go back to the Ring page to see why). Clear the pause there first: tap Resume, or, if the line has no button, wait until the uploads have caught up. Then tap Retry. Nothing was sent to the ring."
    static let takeOverKeyMismatchText = "Your server holds another key than this one. Nothing was sent to the ring."
    static let takeOverPrepareText = "Put the ring on its charger next to this phone. In Settings, turn off Bluetooth for the Oura app, then close the Oura app in the app switcher. " + secondIconText + " Keep any other Oura ring out of range. Do not use Forget This Device."
    /// RA3's Not done: a stop before the ring is touched.
    static let takeOverCutOffText = "Nothing was sent to the ring. If another phone of yours still syncs this ring, tap Abandon this pairing and stop here. Otherwise turn off the Oura app's Bluetooth in Settings and close it in the app switcher, then tap Retry. Do not use Forget This Device."
    /// Not done once Abandon is refused (an RA6 with no result, `abandonAllowed`): the page offers no Abandon (review 7a11f2d5 finding 2).
    static let takeOverCutOffNoAbandonText = "Nothing more was sent to the ring. If another phone of yours still syncs this ring, stop here and ask: this take-over can no longer be abandoned. Otherwise turn off the Oura app's Bluetooth in Settings and close it in the app switcher, then tap Retry. Do not use Forget This Device."
    static let takeOverIdentifierText = "The ring did not answer at the address this phone knows. Put it on its charger next to this phone and tap Retry: the phone then searches for it."
    /// The only Cracked Oura to delete is a second icon, never the app in use (audit 1 C-7, item 13).
    static let secondIconText = "If a second Cracked Oura icon is on this phone (an install under another team or bundle id), delete that one, never the app you are using now."
    static let takeOverScanText = "The phone could not connect to the ring. Put it on its charger next to the phone. Close the Oura app in the app switcher: its link can hide the ring, and so can a second copy of Cracked Oura. " + secondIconText + " Then tap Retry."
    static let takeOverNotYourRingText = "This is not your ring (its serial differs). Nothing more was sent to it. Move any other Oura ring to another room, then tap Retry."
    static let takeOverResetAnswerText = "A device answered as a reset ring. Unless you reset the ring yourself, another device near you may be posing as your ring. Nothing was sent to it. Put the ring on its charger next to this phone, away from other devices, and tap Retry."
    static let takeOverLostText = "The link was lost while the key was checked. Put the ring next to the phone and tap Retry."
    static let takeOverDrainText = "The first reading of the ring did not finish. Put the ring on its charger next to this phone and tap Retry."
    /// RA8's session skipped on a drain pause (its START sets `outbox_full`, review 7a11f2d5 finding 3): the charger does not help.
    static let takeOverDrainPausedText = "Ring sync is paused (go back to the Ring page to see why). Clear the pause there: tap Resume, or, if the line has no button, wait until the uploads have caught up. Then tap Retry. Nothing is lost."
    static let takeOverDoneText = "This phone now syncs the ring. If another phone synced it, keep that phone, untouched, until this one has synced overnight in the background and shows Batches waiting: 0."
    /// P1 for a ring the server lists as registered (§7.2's interim text).
    static let registeredAtP1Text = "This ring is already set up and registered on your server. If this phone synced it before and lost its data, use Take over."
    static let doNotResetText = "Do not reset the ring: this version cannot set a reset ring up again. Stop and ask."
    /// Recovery list A (the ring refused this phone), as WP-R5 words it, with audit 1's B-F3/C-8 wording: the
    /// retirement setup.md 8.2 gives (certificate and ring token), and the buttons a take-over has.
    static let recoveryListA = "What to do: 0. If a phone that synced this ring is lost or out of your hands, retire it first as docs/setup.md 8.2 says. 1. The phone that set the ring up still syncs it: keep it. 2. Clear the stop, then tap Take over again, on the powered charger, with Bluetooth turned off and on. At most twice. 3. " + doNotResetText + " 4. If nothing works, the data up to the last sync is safe on the server. Set up a new ring."
    /// Recovery list B (the ring holds another key), as WP-R5 words it.
    static let recoveryListB = "What to do: retire any device you do not hold as docs/setup.md 8.2 says. " + doNotResetText
    /// Said on the pages where the app must stay in front (ios-app-flow-4).
    static let keepOpenText = "Keep this app open and the phone unlocked until this step is done."

    private let transport: RingTransport
    private let cipher: BlockCipher
    private let digest: RingDigest
    private let clock: RingClock
    private let zone: TimeZoneProvider
    private let server: ServerAPI
    private let keys: KeyStore
    private let owner: OwnerPrompt
    private let state: StateStore
    private let drain: DrainEngine
    private let notifier: Notifier
    private let log: Log
    private let gate: SessionGate
    private let keyedProbeReply: KeyedProbeReply
    /// Internal so that tests can replace its encoder to show a guard refusal.
    let sender: CommandSender

    /// The process's wizard slot (one `run` at a time across every `PairingFlow`).
    static let slot = WizardSlot()

    /// Tests only: the app's process ended (a crash), and with it the run that held the slot. A test that
    /// launches the app again in the same process calls this, as the new process starts with a free slot.
    static func processEnded() { slot.release() }

    private let lock = NSLock()
    /// True from this run's `.entered` until its one `leavePairing()` (rule 8, amendment 23 §2).
    private var entered = false
    /// The last step this run showed after the grant; the step of the stop after a cancel (A28 §7.10).
    private var lastShown: PairingStep?
    /// True once this run's `enterPairing()` returned: the waiting page stops looking.
    private var gateAnswered = false
    /// Serials whose R16 session did not end ok in a run of this flow: the next `run` is the owner's "Retry"
    /// and runs only R16.
    private var r16Retry: Set<String> = []
    /// Serials whose R16 fetch was refused in a run of this flow: the next `run` resumes at R13 and offers the
    /// bundling page whatever the probe says (v3:1142, design-app-2).
    private var fetchRefused: Set<String> = []
    /// True from the first connection this run opens to the hand-over before R16 (amendment 17 rule 6).
    private var holding = false
    /// True when a connection scope ended (with its `disconnect()`) after the last page: the exit then makes
    /// no `disconnect()` of its own (rule 6: exactly one after the last connect or page).
    private var closedSincePage = false
    /// T G-5 rule 10: runs its argument on the app's serial executor (the one of rules 3, 4 and 5) and returns
    /// once it ran. `pairingSerial` is set only through it. The app passes none, so the set runs in place
    /// (audit gap-g4-5), which is safe: rules 4 and 5 act only through `LinkedTransport.cancelArmed()`, which
    /// leaves a link the wizard's `connect()` took, so a stale read ends only a link nobody took, as a step
    /// just before the hop could.
    private let onAppExecutor: AppExecutorHop

    /// Runs a closure on the app's serial executor of G-5 rules 3, 4 and 5 and returns once it ran (T rule 10).
    public typealias AppExecutorHop = @Sendable (@escaping @Sendable () -> Void) async -> Void

    public init(transport: RingTransport, cipher: BlockCipher, digest: RingDigest, clock: RingClock, zone: TimeZoneProvider,
                server: ServerAPI, keys: KeyStore, owner: OwnerPrompt, state: StateStore, drain: DrainEngine,
                notifier: Notifier, log: Log, gate: SessionGate, keyedProbeReply: KeyedProbeReply = KEYED_PROBE_REPLY,
                onAppExecutor: @escaping AppExecutorHop = { $0() }) {
        self.transport = transport
        self.cipher = cipher
        self.digest = digest
        self.clock = clock
        self.zone = zone
        self.server = server
        self.keys = keys
        self.owner = owner
        self.state = state
        self.drain = drain
        self.notifier = notifier
        self.log = log
        self.gate = gate
        self.keyedProbeReply = keyedProbeReply
        self.onAppExecutor = onAppExecutor
        sender = CommandSender(transport: transport, clock: clock, digest: digest, log: log)
    }

    // MARK: Public API

    /// Runs the wizard for `serial` from its persisted state until it finishes, stops or latches. Awaits the
    /// session gate first (showing `finishingSyncText` with step `.syncWait` while `enterPairing()` waits).
    /// After `.withdrawn` (the owner left that page) it returns `.stopped(at: .syncWait, …)` with no
    /// `leavePairing()` and nothing sent; after `.entered` it calls `leavePairing()` exactly once, on every
    /// exit path (rule 8, amendment 23 §2). Once its task is cancelled after the grant it shows, persists and
    /// writes nothing more and returns `.stopped(at:, reason: interruptedText)` at the last step it showed, on
    /// every path but a finished one (A28 §7.10). What a ring reply that arrived first decided stays persisted
    /// (a latch, the no-result count); the next run reads it from there. A call while a wizard runs in this
    /// process, on this `PairingFlow` or another, returns at
    /// once and leaves the gate as it found it.
    ///
    /// `takeOver` (amendment 29 §5): with no wizard open, the run opens part "adopt" (RA1) instead of P1. An
    /// open wizard resumes in its own part either way.
    public func run(serial: String, takeOver: Bool = false) async -> PairingOutcome {
        guard Self.slot.take() else { return .stopped(at: .p1, reason: "The pairing wizard is already running.") }
        defer { Self.slot.release() }
        // One wizard at a time (state.json holds one). Checked before the gate, so that a refused call leaves
        // the gate as it found it.
        if let open = try? state.read().wizard, open.serial != serial {
            return .stopped(at: .p1, reason: "A pairing for another ring is open. Finish it first.")
        }
        guard await enterGate() == .entered else {
            return warnedAgainstForget(.stopped(at: .syncWait, reason: Self.leftText), serial, takeOver: takeOver)
        }
        lock.withLock {
            entered = true
            lastShown = nil
            holding = false
            closedSincePage = false
        }
        defer { leaveGate() }
        var outcome: PairingOutcome
        do {
            outcome = try await flow(serial, takeOver: takeOver)
        } catch let halt as Halt {
            await leaveConnection(linkClosed: halt.linkClosed)
            outcome = halt.outcome
        } catch {
            await leaveConnection(linkClosed: false)
            outcome = .stopped(at: .p1, reason: Self.saveFailedText)
        }
        // After a cancel every outcome but `.finished` is the cancel's stop (a lost reply, say, or a latch a reply
        // set just before it, which stays persisted).
        if Task.isCancelled, outcome != .finished { outcome = interrupted.outcome }
        if outcome != .finished { log.note("pairing", "ended: \(Self.describe(outcome))") }
        return warnedAgainstForget(outcome, serial, takeOver: takeOver)
    }

    /// Our key may be on the ring: an install of this wizard was sent, acknowledged, or authenticated (audit
    /// wizard-2), unless every install was refused outright (wizard-1's stop says the key is not there).
    /// Losing the phone's bond then may lock the owner out (v3:938, A28 §9). Always in a take-over: the ring
    /// holds our key (amendment 29 §5.5).
    public static func keyMayBeOnTheRing(_ w: WizardState) -> Bool {
        if w.part == partAdopt { return true }
        return (anInstallWasSent(w) || w.installState == .acked || w.authOk) && !everyInstallRefused(w)
    }

    /// The steps of a take-over (amendment 29 §5.3).
    public static func isTakeOver(_ step: PairingStep) -> Bool {
        [.ra1, .ra2, .ra3, .ra4, .ra5, .ra6, .ra7, .ra8, .ra9].contains(step)
    }

    /// RA1's stops that close the take-over (§5.5: Retry no, the wizard cleared), by their texts' starts.
    public static func closesTakeOver(_ step: PairingStep, _ reason: String) -> Bool {
        let closing = [takeOverUnknownRingText, takeOverEndedText, takeOverStatePrefix, takeOverResetPrefix]
        return step == .ra1 && closing.contains { reason.hasPrefix($0) }
    }

    /// wizard-2: every stop of `serial`'s wizard while `keyMayBeOnTheRing` ends with `noForgetText`, unless it
    /// names Forget This Device already (§3.2's text, R12's failure text). A state that cannot be read counts
    /// as yes, as in `withoutResetAdvice`. Read only, so also after a cancel (A28 §7.10). So does every stop of
    /// a take-over, also once its wizard was cleared (amendment 29 §5.5).
    private func warnedAgainstForget(_ outcome: PairingOutcome, _ serial: String, takeOver: Bool) -> PairingOutcome {
        guard case .stopped(let step, let reason) = outcome, !reason.contains("Forget This Device") else { return outcome }
        if takeOver || Self.isTakeOver(step) { return .stopped(at: step, reason: reason + " " + Self.noForgetText) }
        if let s = try? state.read() {
            guard let w = s.wizard, w.serial == serial, Self.keyMayBeOnTheRing(w) else { return outcome }
        }
        return .stopped(at: step, reason: reason + " " + Self.noForgetText)
    }

    /// "Start over" (a1 G1-2): back to R5, clearing the bond and probe flags and the install counters; back
    /// to R2 instead, clearing every flag from `owner_reset_confirmed` on, after a refusal (`install_state`
    /// "refused", which a failed R10 also sets) or a `.keyed` probe at R6 or R8, but only while
    /// `install_sent_before` is false (amendment 28 §3.1: with it true our key may be on the ring, and R6's
    /// inferred row checks once which key it holds). The next `run` resumes there (R2 by way of R1's read-only
    /// server checks). Refused (`GuardError.notAllowed`) while a wizard runs in this process; once the ring
    /// has acknowledged our key (`install_state` "acked"): from then on the Oura app can no longer reset the
    /// ring, so the wizard only goes forward; and while an install of this wizard is outstanding ("sent" or
    /// "unknown" with an attempt) and the probe said `.keyed` (amendment 22 item 1: "Retry" checks that the
    /// key is ours). Allowed while the sync latch is set, which it leaves set (amendment 28 §3.2).
    /// `install_sent_before` is kept (amendment 25). No change without an open wizard in part "reset".
    /// With `serial`: refused, in the same state update and so without a write, unless the open wizard is
    /// that ring's (the app's page may be about another ring than the one the state now holds).
    public func startOver(serial: String? = nil) throws {
        guard !Self.slot.isTaken else { throw GuardError.notAllowed }
        try state.update { s in
            if let serial, s.wizard?.serial != serial { throw GuardError.notAllowed }
            guard var w = s.wizard, w.part == Self.partReset else { return }
            guard w.installState != .acked, !w.authOk else { throw GuardError.notAllowed }
            let outstanding = (w.installState == .sent || w.installState == .unknown) && w.installAttempts >= 1
            guard !(outstanding && w.probeClass == ProbeClass.keyed.rawValue) else { throw GuardError.notAllowed }
            if !w.installSentBefore, w.installState == .refused || w.probeClass == ProbeClass.keyed.rawValue {
                w.ownerResetConfirmed = false
                w.peripheralId = nil
                w.hardwareId = nil
                w.firmware = nil
                w.bootloader = nil
                w.api = nil
                w.verifiedReported = false
                w.reconnectOk = false
                w.bundlingApproved = false
            }
            w.promptSeen = false
            w.probeClass = nil
            w.bondProven = false
            w.resetEvidence = nil
            w.installState = .none
            w.installAttempts = 0
            w.installAckInferred = false
            w.authOk = false
            s.wizard = w
        }
        lock.withLock {
            r16Retry.removeAll()
            fetchRefused.removeAll()
        }
        log.note("pairing", "start over")
    }

    /// "Abandon this pairing" (ios-core-state-2, ios-app-flow-1): closes the open wizard of `serial`, so the
    /// start page shows again, and a ring entry the wizard kept from syncing syncs again. Only while
    /// `abandonAllowed`: v3 G1's "Owner abandons" column for P1 to R8, where this app has changed nothing on
    /// the ring. Refused (`GuardError.notAllowed`) while a wizard runs in this process, and in the state update
    /// itself, so without a write, unless the open wizard is `serial`'s and allows it. The key stays in the
    /// Keychain and on the server (v3 G1: harmless, reused next time); the ring entries and the sync latch stay
    /// as they are. Sends nothing to the ring. Returns what the start page says next: `abandonedAfterResetText`
    /// once the owner confirmed R2's reset (v3:990-991, audit wizard-3), else nil.
    @discardableResult
    public func abandon(serial: String) throws -> String? {
        guard !Self.slot.isTaken else { throw GuardError.notAllowed }
        var reset = false
        try state.update { s in
            guard let w = s.wizard, w.serial == serial, Self.abandonAllowed(w) else { throw GuardError.notAllowed }
            reset = w.ownerResetConfirmed
            s.wizard = nil
        }
        lock.withLock {
            r16Retry.remove(serial)
            fetchRefused.remove(serial)
        }
        log.note("pairing", "abandoned")
        return reset ? Self.abandonedAfterResetText : nil
    }

    /// No install of this wizard may have reached the ring: none outstanding, none acknowledged, and the flag
    /// (`install_sent_before`, A25 §2 as A28 §4 changes it: only a result 01 or 03, a ring keyed by another
    /// host, clears it) false. A wizard that ever sent an install keeps it until that result, and a Start over
    /// to R2 then sets the counters to 0 (a1:395). Or every install of it was refused outright
    /// (`everyInstallRefused`). In a take-over also only while `auth_no_result` is 0, so that only A28 §6.2's
    /// latch resets the count (amendment 29 §5.7).
    public static func abandonAllowed(_ w: WizardState) -> Bool {
        ((!w.installSentBefore && w.installState == .none && w.installAttempts == 0 && !w.authOk && !w.reconnectOk)
            || everyInstallRefused(w))
            && (w.part != partAdopt || w.authNoResult == 0)
    }

    /// Audit wizard-1 (the PA's ruling): after the owner's reset, every install of this wizard was refused
    /// outright at R9, so none reached the ring (v3 R9: a refusal changes nothing) and Abandon is allowed too.
    public static func everyInstallRefused(_ w: WizardState) -> Bool {
        w.ownerResetConfirmed && w.installState == .refused && w.installRefusedOnly && w.installSentBefore
    }

    /// R9's refusal stop for `w`.
    static func refusedStopText(_ w: WizardState) -> String { everyInstallRefused(w) ? everyInstallRefusedText : refusedText }

    /// The retries of R11 (`PUT key/verified`) and R15 (`PUT rings/{serial}`) for `serial`, at launch and after
    /// every sync session (a1 G1-2, C3-G5, a14 G-1). No ring traffic. Neither runs while a pairing of `serial`
    /// is open and has not passed R12 (review m2). Gives up after 10 s: the server call in flight is
    /// cancelled, so the app's `ServerAPI` must end promptly when its task is cancelled (URLSession's async
    /// calls do).
    public func retryPending(serial: String) async {
        let finished = await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
            group.addTask {
                await self.retryPendingNow(serial)
                return true
            }
            group.addTask {
                await self.clock.sleep(ms: Self.retryPendingBoundMs)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        if !finished { log.note("pairing", "pending retries gave up after 10 s") }
    }

    // MARK: The flow

    /// An early end of the flow, carrying its outcome.
    struct Halt: Error {
        let outcome: PairingOutcome
        /// The wizard's link was closed as part of this exit: it ended in a connection scope, or right after
        /// one (a failed connect).
        let linkClosed: Bool
        init(_ outcome: PairingOutcome, linkClosed: Bool = false) {
            self.outcome = outcome
            self.linkClosed = linkClosed
        }
    }

    /// Where the reset part of the wizard continues.
    enum Phase: Equatable, Sendable {
        case r1, r3, r5, unknownInstall, r10, r11, r12, r13, r16, r17
    }

    /// One reply to a command, or why none came.
    enum Reply: Sendable {
        case frame(Frame)
        case timeout
        case lost
    }

    /// The end of one bond-proof attempt (R7) or of one connection scope.
    enum LinkEnd: Sendable {
        case next(Phase)
        case retry
    }

    /// What R9's reply led to.
    enum InstallReply {
        case acked
        /// No reply in 5 s and the link is still up.
        case silent
        /// The link was lost.
        case lost
        /// `25 01 01` to an install sent while `install_sent_before` was already true (amendment 22 item 2 as
        /// amendment 28 §3.3 keys it): one probe decides.
        case refusedAfterAnEarlierInstall
    }

    private func flow(_ serial: String, takeOver: Bool) async throws -> PairingOutcome {
        var wizard = try openWizard(serial, at: .p1)
        if let open = wizard, open.part == Self.partAdopt { return try await adopt(serial, open) }
        if takeOver {
            guard wizard == nil else { throw stop(.ra1, "A pairing of this ring is open. Finish it or abandon it first.") }
            return try await adopt(serial, nil)
        }
        if wizard == nil { wizard = try await p1(serial) }
        guard var w = wizard else { throw stop(.p1, Self.saveFailedText) }
        if w.part == Self.partPrepare {
            if w.keySha256 == nil { w = try await p2(serial) }
            if !w.escrowConfirmed { w = try await p3(serial) }
            if !w.offlineCopyConfirmed { w = try await p4(serial) }
            w = try await p5(serial)
        }
        guard w.part == Self.partReset else { throw stop(.p1, "The saved pairing state cannot be read. " + Self.notResetBeforeInstallText) }
        var phase = try resumePhase(serial, w)
        // Before R2's reset (and so before any ring command): a battery reply cannot tell a keyed ring from a reset
        // one unless J3 has set KEYED_PROBE_REPLY to .refused (K5 for .battery). A wizard past R2 resumes as before.
        if phase == .r1 && keyedProbeReply != .refused {
            log.note("pairing", "reset part refused: KEYED_PROBE_REPLY is not .refused")
            throw stop(.r1, Self.keyedProbeNotRefusedText)
        }
        log.note("pairing", "reset part from \(phase)")
        while true {
            switch phase {
            case .r1: phase = try await r1to4(serial)
            case .r3: phase = try await r3to4(serial)
            case .r5: phase = try await r5to10(serial)
            case .unknownInstall: phase = try await unknownInstall(serial)
            case .r10: phase = try await r10Again(serial)
            case .r11: phase = try await r11(serial)
            case .r12: phase = try await r12to15(serial)
            case .r13: phase = try await r13to15Again(serial)
            case .r16: phase = try await r16(serial)
            case .r17: return try await r17(serial)
            }
        }
    }

    /// G1's interruption table, read from the persisted wizard (part "reset").
    private func resumePhase(_ serial: String, _ w: WizardState) throws -> Phase {
        guard w.ownerResetConfirmed else { return .r1 }
        switch w.installState {
        case .refused:
            throw stop(.r9, Self.refusedStopText(w))
        case .sent, .unknown:
            return .unknownInstall
        case .acked:
            if !w.authOk { return .r10 }
            if !w.verifiedReported { return .r11 }
            if !w.reconnectOk { return .r12 }
            return lock.withLock({ r16Retry.contains(serial) }) ? .r16 : .r13
        case .none:
            // With an install of this wizard sent before, R6's probe takes the inferred-ack row (amendment 25).
            if w.probeClass == ProbeClass.keyed.rawValue && !Self.anInstallWasSent(w) { throw stop(.r6, Self.keyedText) }
            // R3 and R4's pages advise setting the ring up again, so never while the flag is true (A28 §3.2).
            // Deviation from v3's "R2-R4 resume at R5": the first unconfirmed of R3 and R4 (ios-app-flow-2).
            if !Self.anInstallWasSent(w) && !w.forgottenConfirmed { return .r3 }
            return .r5
        }
    }

    // MARK: Part 1 (P1-P5): the phone and the server only

    private func p1(_ serial: String) async throws -> WizardState {
        try await show(.p1, "Checking your server.")
        if try current(at: .p1).rings[serial] != nil {
            // A key of another length is no key: the drain latches on it too (WP-P reviewer).
            if try storedKey(serial, at: .p1)?.count != 16 { throw try await restoreKey(serial) }
            throw try await alreadyPaired(serial)
        }
        try await serverChecks(serial, at: .p1, backup: true, fingerprint: nil)
        let fresh = WizardState(serial: serial, part: Self.partPrepare, keySha256: nil, escrowConfirmed: false,
                                offlineCopyConfirmed: false, ownerResetConfirmed: false, peripheralId: nil,
                                hardwareId: nil, firmware: nil, bootloader: nil, api: nil, promptSeen: false,
                                probeClass: nil, bondProven: false, resetEvidence: nil, installState: .none,
                                installAttempts: 0, installAckInferred: false, authOk: false, verifiedReported: false,
                                reconnectOk: false, bundlingApproved: false)
        let s = try commit(at: .p1) { s in
            if let open = s.wizard {
                guard open.serial == serial else { throw self.stop(.p1, "A pairing for another ring is open. Finish it first.") }
                return
            }
            guard s.rings[serial] == nil else { throw self.stop(.p1, Self.alreadyPairedText) }
            s.wizard = fresh
        }
        guard let w = s.wizard else { throw stop(.p1, Self.saveFailedText) }
        return w
    }

    /// P1 for a ring this phone already holds an entry of (ios-core-state-2): a new wizard would stop its syncs
    /// (`Schedule.paired`) and keep its pending R11 and R15 from being retried, so none is opened. Those
    /// retries run now instead (no ring traffic); the stop says whether registration is still pending.
    private func alreadyPaired(_ serial: String) async throws -> Halt {
        try checkNotCancelled()
        await retryPending(serial: serial)
        let pending = try current(at: .p1).rings[serial]?.registrationPending == true
        log.note("pairing", "P1: this ring already has an entry; no wizard opened")
        return stop(.p1, pending ? Self.alreadyPairedPendingText : Self.alreadyPairedText)
    }

    /// P1 for a ring this phone holds an entry of but not its key (WP-A1's absent-key latch; a phone restored
    /// from a backup): P2's escrowed-key rule alone. Only the key the server holds is taken (the owner's copy,
    /// checked against its fingerprint; the ring's entry records no key hash); none is made, nothing is sent to
    /// the ring, and no wizard is opened, so the entry, the latch, the pending retries and the escrow stay as
    /// they are. The owner then clears the stop on the Ring page.
    private func restoreKey(_ serial: String) async throws -> Halt {
        try await show(.p2, "Putting the ring's key back on this phone.")
        // R11's report failed (any failure): the key was never confirmed for this ring, and retryPending would
        // post a restored key's hash as verified.
        if try current(at: .p2).rings[serial]?.verificationPending == true { return stop(.p2, Self.restoreUnverifiedText) }
        let (info, escrowed) = try await ringInfo(serial)
        guard escrowed else { return stop(.p2, Self.noEscrowToRestoreText) }
        let key = try await escrowedKey(info, stored: nil)
        try checkNotCancelled()
        do {
            try keys.store(key: key, serial: serial)
        } catch {
            throw stop(.p2, "The key could not be stored on this phone.")
        }
        log.note("pairing", "P2: the ring's key restored from the owner's copy; no wizard opened")
        return stop(.p2, Self.keyRestoredText)
    }

    /// The server's record of the ring, and whether it holds the ring's key (P2).
    private func ringInfo(_ serial: String) async throws -> (info: RingInfo, escrowed: Bool) {
        let info: RingInfo?
        do {
            info = try await server.ring(serial: serial)
        } catch {
            throw stop(.p2, Self.serverText(error))
        }
        guard let info else { throw stop(.p2, Self.unknownRingText) }
        noteCutovers([info])
        guard let escrowed = info.keyEscrowed else { throw stop(.p2, Self.keyFileUnreadableText) }
        return (info, escrowed)
    }

    /// The Keychain's key of the ring, nil when none; a stop when the store cannot be read.
    private func storedKey(_ serial: String, at step: PairingStep) throws -> [UInt8]? {
        do {
            return try keys.key(serial: serial)
        } catch let error as KeyStoreError where error.wrongKeyLength {
            return nil   // a stored item of another length is no key (ruling E)
        } catch {
            throw stop(step, "The key store on this phone cannot be read now. Unlock the phone and try again.")
        }
    }

    /// The key the server holds: the Keychain's if its fingerprint is the server's, else the owner's copy,
    /// checked against that fingerprint. The app never mints one here.
    private func escrowedKey(_ info: RingInfo, stored: [UInt8]?, at step: PairingStep = .p2) async throws -> [UInt8] {
        guard let fingerprint = info.keyFingerprint else { throw stop(step, "Your server holds a key for this ring but reports no fingerprint.") }
        if let stored, KeyHash.fingerprint(key: stored, digest: digest) == fingerprint { return stored }
        let answer = await owner.ask(.enterExistingKey(fingerprint: fingerprint))
        guard case .text(let text) = answer else { throw stop(step, "No key was entered.") }
        guard let entered = Self.parseKey(text) else { throw stop(step, "That is not a key: it must be 32 hex characters.") }
        guard KeyHash.fingerprint(key: entered, digest: digest) == fingerprint else {
            throw stop(step, "That key is not the one your server holds (its fingerprint differs).")
        }
        return entered
    }

    /// P2: the key by the rule of v3 C "Which key the app uses", stored in the Keychain.
    private func p2(_ serial: String) async throws -> WizardState {
        try await show(.p2, "Choosing the ring's key.")
        let (info, escrowed) = try await ringInfo(serial)
        let stored = try storedKey(serial, at: .p2)
        if let stored, stored.count != 16 { throw stop(.p2, "The key stored on this phone for this ring is not 16 bytes.") }
        let key: [UInt8]
        if escrowed {
            key = try await escrowedKey(info, stored: stored)   // the app never mints
        } else if let stored {
            key = stored   // escrowed at P3
        } else {
            do {
                key = try keys.randomKey()
            } catch {
                throw stop(.p2, "The phone could not make a key.")
            }
            guard key.count == 16 else { throw stop(.p2, "The phone made a key of the wrong length.") }
        }
        do {
            try keys.store(key: key, serial: serial)
        } catch {
            throw stop(.p2, "The key could not be stored on this phone.")
        }
        let hash = KeyHash.sha256Hex(key: key, digest: digest)
        return try updateWizard(serial, at: .p2) { $0.keySha256 = hash }
    }

    /// P3: escrow. `PUT key` must answer 204; 409 `key_exists` stops.
    private func p3(_ serial: String) async throws -> WizardState {
        try await show(.p3, "Saving the key on your server.")
        let key = try ringKey(serial, at: .p3)
        do {
            try await server.escrowKey(serial: serial, keyHex: lowercaseHex(key))
        } catch let error as ServerError where error.status == 409 && error.code == "key_exists" {
            throw stop(.p3, "Your server holds a different key for this ring. Nothing was sent to the ring.")
        } catch {
            throw stop(.p3, Self.serverText(error))
        }
        return try updateWizard(serial, at: .p3) { $0.escrowConfirmed = true }
    }

    /// P4: the offline copy. The key is shown as eight groups of four hex characters; the owner then types
    /// all 32 back and they must match. A mismatch stops; the next run shows the key again.
    private func p4(_ serial: String) async throws -> WizardState {
        try await show(.p4, "Write the key down, or keep it in your password manager. You will type it back on the next page.")
        let key = try ringKey(serial, at: .p4)
        let hex = Array(lowercaseHex(key))
        let groups = stride(from: 0, to: hex.count, by: 4).map { String(hex[$0 ..< $0 + 4]) }
        guard case .yes = await owner.ask(.showKey(groups: groups)) else { throw stop(.p4, "The key was not written down.") }
        guard case .text(let text) = await owner.ask(.enterKey) else { throw stop(.p4, "The key was not typed back.") }
        guard Self.parseKey(text) == key else {
            throw stop(.p4, "The key you typed does not match. Write it down again from the start of this step.")
        }
        return try updateWizard(serial, at: .p4) { $0.offlineCopyConfirmed = true }
    }

    /// P5: the "Ready" page; part 2 is next.
    private func p5(_ serial: String) async throws -> WizardState {
        try await show(.p5, "Ready for reset day. You need: to be at home, the ring's charger, about an hour, the Oura app on this phone, and no other Oura ring near the phone. After the key is installed the phone must reconnect to the ring. If it cannot, no way to reset a Ring 5 without a working connection is known. From the reset until the ring is set up, keep this app open and the phone unlocked.")
        return try updateWizard(serial, at: .p5) { $0.part = Self.partReset }
    }

    // MARK: R1-R4: the server and the owner

    private func r1to4(_ serial: String) async throws -> Phase {
        try await show(.r1, "Checking your server again before the ring is touched.")
        let key = try ringKey(serial, at: .r1)
        try await serverChecks(serial, at: .r1, backup: true, fingerprint: KeyHash.fingerprint(key: key, digest: digest))

        // PKG-7 (rule CLEAN): this page asks for the reset, so the ring's buffer is emptied after this moment. Written once.
        if let mono = clock.monotonic() {
            let page = PhoneReading(wallMs: clock.nowMs(), mono: mono)
            try updateWizard(serial, at: .r2) { if $0.resetPage == nil { $0.resetPage = page } }
        }
        try await show(.r2, "Sync the ring one last time in the Oura app, then reset the ring in the Oura app. From then on the ring accepts any phone in range: finish now, or set the ring up again with the Oura app.")
        guard case .yes = await owner.ask(.confirmReset) else { throw stop(.r2, "The ring was not reset. Nothing has been changed.") }
        try updateWizard(serial, at: .r2) { w in
            w.ownerResetConfirmed = true
            w.ouraAppCutOffConfirmed = false   // R3 and R4 count only after this R2
            w.forgottenConfirmed = false
        }
        return try await r3to4(serial)
    }

    /// R3 and R4, from the first the owner has not confirmed since R2: a "Not done" is asked again on the next
    /// run (ios-app-flow-2).
    private func r3to4(_ serial: String) async throws -> Phase {
        if !(try wizard(serial, at: .r3).ouraAppCutOffConfirmed) {
            try await show(.r3, "In iOS Settings, turn off Bluetooth for the Oura app, or delete the Oura app, so that it cannot set the ring up again with its own key. Finish now, or set the ring up again with the Oura app.")
            guard case .yes = await owner.ask(.confirmOuraAppCutOff) else { throw stop(.r3, "The Oura app still has Bluetooth access. Finish now, or set the ring up again with the Oura app.") }
            try updateWizard(serial, at: .r3) { $0.ouraAppCutOffConfirmed = true }
        }

        try await show(.r4, "In iOS Settings, Bluetooth: tap the ring and choose Forget This Device. Finish now, or set the ring up again with the Oura app.")
        guard case .yes = await owner.ask(.confirmForgotten) else { throw stop(.r4, "The ring was not forgotten in iOS. Finish now, or set the ring up again with the Oura app.") }
        try updateWizard(serial, at: .r4) { $0.forgottenConfirmed = true }
        return .r5
    }

    // MARK: R5-R10

    /// R5 and R6 on the first connection; R7's reconnect (twice at most); R8, R9 and R10 on that link.
    private func r5to10(_ serial: String) async throws -> Phase {
        // These flags belong to a connection sequence (G1, "R5-R8: resume at R5").
        try updateWizard(serial, at: .r5) { w in
            w.bondProven = false
            w.probeClass = nil
            w.resetEvidence = nil
        }
        try await show(.r5, "Connecting to the ring. If iOS asks to pair, tap Pair.")
        guard let first = try await onLink(.r5, serial, { link in try await self.r5r6(serial) }) else {
            throw stopAfterLink(.r5, "The phone could not connect to the ring. Put it next to the phone and try again. " + Self.resetNotPairedText)
        }
        if case .next(let phase) = first { return phase }   // R6 took the inferred-ack row and R10 passed

        // R7: the deliberate disconnect was the end of that connection.
        try await show(.r7, "Checking that the phone and the ring stay paired.")
        for attempt in 1 ... Self.bondProofAttempts {
            await clock.sleep(ms: Self.reconnectPauseMs)
            let end = try await onLink(.r7, serial, { link in try await self.r7(serial, link) })
            switch end {
            case .next(let phase)?:
                return phase
            case .retry?, nil:
                log.note("pairing", "R7 reconnect attempt \(attempt) failed")
            }
        }
        throw stopAfterLink(.r7, "The phone could not reconnect to the ring twice in a row, so the pairing stops before the key is installed. " + Self.resetNotPairedText)
    }

    /// R5's reads, bond question 1, and R6's keyless probe. `.retry` means "go on to R7".
    private func r5r6(_ serial: String) async throws -> LinkEnd {
        guard case .frame(let fwFrame) = try await exchange(.firmware, serial, at: .r5, accept: { $0.tag == 0x09 }),
              let firmware = Replies.firmware(fwFrame)
        else { throw stop(.r5, "The ring did not answer the firmware read. " + Self.resetNotPairedText) }
        guard case .frame(let serialFrame) = try await exchange(.serial, serial, at: .r5, accept: { $0.tag == 0x19 }),
              let ringSerial = Replies.productText(serialFrame)
        else { throw stop(.r5, "The ring did not answer the serial read. " + Self.resetNotPairedText) }
        guard ringSerial == serial else {
            // R5 runs only after R2's reset, so the owner's own ring is reset and unpaired. While the flag is true
            // §3.2 keeps the first three sentences and replaces the last ("set the ring up again").
            throw stop(.r5, "This is not the ring this pairing is for (its serial differs). Nothing more was sent to it. If another Oura ring is near the phone, take it to another room, then tap Retry. Your own ring is reset and not paired, so it stays open to any phone in range: finish the pairing now, or set the ring up again with the Oura app.")
        }
        guard case .frame(let hwFrame) = try await exchange(.hardwareId, serial, at: .r5, accept: { $0.tag == 0x19 }),
              let hardwareId = Replies.productText(hwFrame)
        else { throw stop(.r5, "The ring did not answer the hardware read. " + Self.resetNotPairedText) }
        log.note("pairing", "R5 reads done; insufficient security seen: \(transport.lastAttErrorWasInsufficientSecurity)")

        // Amendment 28 §5: while the flag is true, a "no" goes on to R6 with `prompt_seen` false: after a Start
        // over to R5 the phone keeps its bond, so iOS shows no prompt. R7 still comes before every install.
        let answer = await owner.ask(.pairingPromptSeen)
        let promptSeen: Bool
        if case .yes = answer {
            promptSeen = true
        } else if case .no = answer, try wizard(serial, at: .r5).installSentBefore {
            promptSeen = false
            log.note("pairing", "R5 no pairing request; an install was sent before, so the wizard goes on")
        } else {
            // The owner forgets the ring again, so its Bluetooth identifier may change: the next run scans for
            // it rather than connecting by the old one (ios-protocol-safety-4). R5 records it again.
            try updateWizard(serial, at: .r5) { $0.peripheralId = nil }
            throw stop(.r5, "Without the pairing request the phone cannot show that it is paired with the ring, so the pairing stops before the key is installed. First forget the ring again in iOS Settings, Bluetooth. " + Self.resetNotPairedText)
        }
        try updateWizard(serial, at: .r5) { w in
            w.promptSeen = promptSeen
            w.hardwareId = hardwareId
            w.firmware = firmware.firmware
            w.bootloader = firmware.bootloader
            w.api = firmware.api
        }

        try await show(.r6, "Checking that the ring is reset.")
        let reply = try await exchange(.battery, serial, at: .r6, accept: Self.probeReply)
        guard case .frame(let frame) = reply else {
            throw stop(.r6, "The ring did not answer the reset check. " + Self.resetNotPairedText)
        }
        let probe = ProbeClass.classify(frame)
        log.note("pairing", "R6 probe: \(probe.rawValue)")
        if probe == .keyed, Self.anInstallWasSent(try wizard(serial, at: .r6)) {
            // Amendment 25: our key, until one authentication says otherwise. R7 and R8 are not repeated.
            try inferAcknowledgement(serial, at: .r6)
            try await r10(serial)
            return .next(.r11)
        }
        try updateWizard(serial, at: .r6) { $0.probeClass = probe.rawValue }
        switch probe {
        case .keyed:
            throw stop(.r6, Self.keyedText)
        case .other:
            throw stop(.r6, "The ring answered the reset check with something this app does not know (\(Self.hex(frame.encoded()))). Nothing more was sent to the ring.")
        case .battery where keyedProbeReply != .refused:
            throw stop(.r6, Self.ambiguousBatteryText)
        case .r02, .battery:
            return .retry
        }
    }

    /// One attempt of R7's step 2: the firmware reply within 5 s, then bond question 2. Then R7's read-only
    /// probes and R8 to R10 on the same link.
    private func r7(_ serial: String, _ link: RingLink) async throws -> LinkEnd {
        guard case .frame(let frame) = try await exchange(.firmware, serial, at: .r7, accept: { $0.tag == 0x09 }),
              Replies.firmware(frame) != nil
        else { return .retry }
        switch await owner.ask(.pairingPromptSeenAgain) {
        case .no:
            break
        case .yes:
            throw stop(.r7, "iOS asked to pair again, so the phone and the ring did not keep their pairing. The pairing stops before the key is installed. " + Self.resetNotPairedText)
        default:
            throw stop(.r7, "The question was not answered. " + Self.resetNotPairedText)
        }
        try updateWizard(serial, at: .r7) { $0.bondProven = true }
        for command in [Command.featureStatus(feature: 0x05), .featureStatus(feature: 0x02), .capabilities(page: 0x00), .capabilities(page: 0x01)] {
            switch try await exchange(command, serial, at: .r7, timeoutMs: Self.readOnlyProbeTimeoutMs, accept: { $0.tag == 0x2f }) {
            case .frame(let reply):
                log.note("pairing", "R7 read-only probe: reply of \(reply.payload.count) bytes")
                if command == .featureStatus(feature: 0x05) { log.note("pairing", "R7 bundling probe reply: \(Self.bundlingReplyText(reply))") }
            case .timeout: log.note("pairing", "R7 read-only probe: no reply")
            case .lost: throw stop(.r7, "The link to the ring was lost. " + Self.resetNotPairedText)
            }
        }
        return .next(try await installChain(serial, link))
    }

    /// R8, R9 and what R9's outcome leads to, on one link (a1 G1-2; amendment 22 items 1 and 2, amendment 25).
    private func installChain(_ serial: String, _ link: RingLink) async throws -> Phase {
        while true {
            if try await r8(serial) {
                try await r10(serial)   // R8's probe took the inferred-ack row
                return .r11
            }
            switch try await r9(serial, link) {
            case .acked:
                try await r10(serial)
                return .r11
            case .lost:
                return .unknownInstall   // reconnect, then the probe decides
            case .silent:
                if try await unknownProbe(serial) {
                    try await r10(serial)
                    return .r11
                }
                // The ring is still reset: R8 again, while install_attempts is below 2.
            case .refusedAfterAnEarlierInstall:
                try await probeAfterARefusal(serial)
                try await r10(serial)
                return .r11
            }
        }
    }

    /// R8: the last checks, immediately before the install. True when the probe said `KEYED` after an install
    /// of this wizard was sent (amendment 25; amendment 22 item 1): the acknowledgement is inferred and R10
    /// is next, without R8's server checks.
    private func r8(_ serial: String) async throws -> Bool {
        try await show(.r8, "Last checks before the key is installed. If the phone cannot reconnect to the ring after the install, no way to reset a Ring 5 without a working connection is known.")
        let w = try wizard(serial, at: .r8)
        // Not in the design's list: R12 copies `peripheral_id` into the ring's entry and RingCore cannot read
        // it from the transport, so the app must have recorded it before the ring is changed.
        guard w.peripheralId != nil else {
            throw stop(.r8, "This app did not record which Bluetooth device the ring is. Nothing more was sent to the ring.")
        }
        guard w.installAttempts < Self.maxInstalls else { throw stop(.r8, Self.twoInstallsText) }
        let reply = try await exchange(.battery, serial, at: .r8, accept: Self.probeReply)
        guard case .frame(let frame) = reply else {
            throw stop(.r8, "The ring did not answer the reset check. " + Self.resetNotPairedText)
        }
        let probe = ProbeClass.classify(frame)
        log.note("pairing", "R8 probe: \(probe.rawValue)")
        if probe == .keyed, Self.anInstallWasSent(w) {
            try inferAcknowledgement(serial, at: .r8)
            return true
        }
        if probe == .keyed {
            try updateWizard(serial, at: .r8) { $0.probeClass = probe.rawValue }
            throw stop(.r8, Self.keyedText)
        }
        guard let evidence = evidence(probe), probe.rawValue == w.probeClass else {
            throw stop(.r8, "The ring answered the reset check differently from a moment ago (\(Self.hex(frame.encoded()))). Nothing more was sent to the ring.")
        }
        let key = try ringKey(serial, at: .r8)
        try await serverChecks(serial, at: .r8, backup: false, fingerprint: KeyHash.fingerprint(key: key, digest: digest))
        try updateWizard(serial, at: .r8) { $0.resetEvidence = evidence }
        return false
    }

    /// R9: persist "sent" and the attempt, then send `24 10 <key>` and wait 5 s. `25 01 00` is the
    /// acknowledgement; a 0x25 frame with another status, or `2f 02 2f xx`, a refusal. A 0x25 frame whose
    /// status is 00 but whose length is not 1, or that has no status byte, is neither (review m4): the outcome
    /// is "unknown", as with no reply, and the probe decides. Exactly `25 01 01` is not a refusal yet when the
    /// flag was already true before this install's "sent" persist (amendment 22 item 2, keyed on the flag by
    /// amendment 28 §3.3): "unknown", and one probe decides. `install_sent_before` is set in the commit of
    /// "sent", before the frame is written (amendment 25).
    private func r9(_ serial: String, _ link: RingLink) async throws -> InstallReply {
        try await show(.r9, "Installing the key.")
        let key = try ringKey(serial, at: .r9)
        let before = try wizard(serial, at: .r9)   // read before this install's persist
        let sentBefore = Self.anInstallWasSent(before)
        try updateWizard(serial, at: .r9) { w in
            w.installState = .sent
            w.installAttempts += 1
            w.installSentBefore = true
            w.installRefusedOnly = false   // until this install is refused outright (wizard-1)
        }
        // Strict: a truncated `25 05 00` is no acknowledgement (ios-protocol-safety-5); unread, the probe decides.
        let reply = try await exchange(.installKey(key), serial, at: .r9, timeoutMs: Self.installTimeoutMs, lenient: false, accept: { frame in
            frame.tag == 0x25 || (frame.tag == 0x2f && frame.payload.first == 0x2f)
        })
        let unread: String?
        switch reply {
        case .frame(let frame) where frame.tag == 0x25 && frame.payload == [0x00]:
            log.note("pairing", "R9 install acknowledged")
            try updateWizard(serial, at: .r9) { $0.installState = .acked }
            return .acked
        case .frame(let frame) where frame.tag == 0x25 && frame.payload.first ?? 0x00 == 0x00:
            unread = "a 25 reply of \(frame.payload.count) bytes, no other status"
        case .frame(let frame) where frame.tag == 0x25 && frame.payload == [0x01] && sentBefore:
            log.note("pairing", "R9 install refused with code 01 after an earlier install: one probe decides")
            try updateWizard(serial, at: .r9) { $0.installState = .unknown }
            return .refusedAfterAnEarlierInstall
        case .frame(let frame):
            log.note("pairing", "R9 install refused")
            // The install's refusals (v3:902, :964; A22 U:26): `25 01 xx` and `2f 02 2f xx`, xx not 00 (00 left out
            // by analogy with A26 §1). Another frame here (`2f 02 2f 00`, `2f 01 2f`) ends "refused" but may not
            // mean the key stayed off the ring.
            let explicit = (frame.tag == 0x25 && frame.payload.count == 1 && frame.payload[0] != 0x00)
                || (frame.tag == 0x2f && frame.payload.count == 2 && frame.payload[0] == 0x2f && frame.payload[1] != 0x00)
            let w = try updateWizard(serial, at: .r9) { w in
                w.installState = .refused
                w.installRefusedOnly = explicit && (!sentBefore || before.installRefusedOnly)
            }
            throw stop(.r9, Self.refusedStopText(w))
        case .timeout, .lost:
            unread = nil
        }
        try updateWizard(serial, at: .r9) { $0.installState = .unknown }
        let lost: Bool
        if case .lost = reply { lost = true } else { lost = link.isLost }
        log.note("pairing", "R9 install unknown (\(lost ? "link lost" : unread ?? "no reply"))")
        return lost ? .lost : .silent
    }

    /// The "unknown" outcome of R9 on a fresh connection: on launch "sent" is "unknown" (G1), and a lost link
    /// is reconnected. Then the keyless probe decides.
    private func unknownInstall(_ serial: String) async throws -> Phase {
        try await show(.r9, "Checking whether the key arrived.")
        try updateWizard(serial, at: .r9) { w in
            if w.installState == .sent { w.installState = .unknown }
        }
        guard case .next(let phase)? = try await onLink(.r9, serial, { link -> LinkEnd in
            if try await self.unknownProbe(serial) {
                try await self.r10(serial)
                return .next(.r11)
            }
            return .next(try await self.installChain(serial, link))
        }) else {
            throw stopAfterLink(.r9, try keyedAfterOurInstall(serial) ? Self.keyedAfterOurInstallText
                : "The phone could not connect to the ring to check whether the key arrived. Put the ring next to the phone and try again.")
        }
        return phase
    }

    /// The keyless probe after a lost install (a1 G1-2). True when the ring now holds a key: `install_state`
    /// is set to "acked" with `install_ack_inferred`. False when it is still reset and another install may be
    /// sent. Anything else stops.
    private func unknownProbe(_ serial: String) async throws -> Bool {
        let reply = try await exchange(.battery, serial, at: .r9, accept: Self.probeReply)
        guard case .frame(let frame) = reply else {
            throw stop(.r9, try keyedAfterOurInstall(serial) ? Self.keyedAfterOurInstallText
                : "The ring did not answer the check whether the key arrived. Put the ring next to the phone and try again.")
        }
        let probe = ProbeClass.classify(frame)
        log.note("pairing", "R9 probe after a lost install: \(probe.rawValue)")
        if probe == .keyed {
            try updateWizard(serial, at: .r9) { w in
                w.installState = .acked
                w.installAckInferred = true
            }
            return true
        }
        guard evidence(probe) != nil else {
            throw stop(.r9, "The ring answered the check whether the key arrived with something this app cannot read (\(Self.hex(frame.encoded()))). Nothing more was sent to the ring.")
        }
        guard try wizard(serial, at: .r9).installAttempts < Self.maxInstalls else { throw stop(.r9, Self.twoInstallsText) }
        return false
    }

    /// Amendment 22 item 2: `25 01 01` to a second install, on the same link. One keyless probe: `KEYED` takes
    /// the inferred-ack row (R10 is next); another answer sets "refused" and stops. No answer, or the link
    /// lost, leaves "unknown" (R9's rule for no reply), so the next run probes again.
    private func probeAfterARefusal(_ serial: String) async throws {
        let reply = try await exchange(.battery, serial, at: .r9, accept: Self.probeReply)
        guard case .frame(let frame) = reply else {
            throw stop(.r9, "The ring did not answer the check whether the key arrived. Put the ring next to the phone and try again.")
        }
        let probe = ProbeClass.classify(frame)
        log.note("pairing", "R9 probe after install code 01: \(probe.rawValue)")
        guard probe == .keyed else {
            try updateWizard(serial, at: .r9) { $0.installState = .refused }
            throw stop(.r9, Self.refusedText)
        }
        try updateWizard(serial, at: .r9) { w in
            w.installState = .acked
            w.installAckInferred = true
        }
    }

    /// An install of this wizard was sent (amendment 25's `install_sent_before`), or, in a record of an
    /// earlier build, is outstanding ("sent" or "unknown" with an attempt; amendment 22 item 1). A `KEYED`
    /// probe at R6 or R8 then takes the inferred-ack row.
    static func anInstallWasSent(_ w: WizardState) -> Bool {
        w.installSentBefore || ((w.installState == .sent || w.installState == .unknown) && w.installAttempts >= 1)
    }

    /// The inferred-ack row of a1 G1-2 at R6 or R8 (amendment 25): `probe_class` `KEYED`, "acked" and
    /// `install_ack_inferred`, in one commit, before the one authentication of R10.
    private func inferAcknowledgement(_ serial: String, at step: PairingStep) throws {
        log.note("pairing", "\(step.rawValue) keyed after an install of this wizard: acknowledgement inferred")
        try updateWizard(serial, at: step) { w in
            w.probeClass = ProbeClass.keyed.rawValue
            w.installState = .acked
            w.installAckInferred = true
            w.installRefusedOnly = false   // an acknowledgement, if only inferred (wizard-1)
        }
    }

    /// Amendment 22 item 1's state: an install outstanding and the probe class `KEYED` (only a record of an
    /// earlier build, or a kill, can hold it). Its pages never advise a reset.
    private func keyedAfterOurInstall(_ serial: String) throws -> Bool {
        let w = try wizard(serial, at: .r9)
        return (w.installState == .sent || w.installState == .unknown) && w.installAttempts >= 1
            && w.probeClass == ProbeClass.keyed.rawValue
    }

    /// R10 on the install's link: the nonce, the block; result 00 sets `auth_ok`.
    private func r10(_ serial: String) async throws {
        try await show(.r10, "Checking the key.")
        try await authenticate(serial, at: .r10, failureText: "The link to the ring was lost while the key was checked. Put the ring next to the phone and tap Retry.")
        try updateWizard(serial, at: .r10) { $0.authOk = true }
    }

    /// R10 resumed: its own connection.
    private func r10Again(_ serial: String) async throws -> Phase {
        guard try await onLink(.r10, serial, { _ -> LinkEnd in
            try await self.r10(serial)
            return .next(.r11)
        }) != nil else {
            throw stopAfterLink(.r10, "The phone could not connect to the ring. Put the ring next to the phone and tap Retry.")
        }
        return .r11
    }

    // MARK: R11

    /// R11: `PUT key/verified`. Not required for R12; the next run retries it until 204, and after R12
    /// `retryPending` does (from the ring entry's `verification_pending`).
    private func r11(_ serial: String) async throws -> Phase {
        try await show(.r11, "Telling your server that the ring accepted the key.")
        let w = try wizard(serial, at: .r11)
        if !w.verifiedReported, let hash = w.keySha256 {
            do {
                try await server.markKeyVerified(serial: serial, keySha256: hash, offlineCopyConfirmed: w.offlineCopyConfirmed, checkOnly: false)
                try commit(at: .r11) { s in Self.markVerified(&s, serial: serial) }
            } catch let halt as Halt {
                throw halt
            } catch {
                log.note("pairing", "R11 not confirmed (\(Self.describeServer(error))); verification pending")
            }
        }
        return w.reconnectOk ? .r13 : .r12
    }

    // MARK: R12-R15

    /// R12, the reconnect test, then R13 to R15 on the same link.
    private func r12to15(_ serial: String) async throws -> Phase {
        try await show(.r12, "Reconnecting to the ring. This takes about a minute. " + Self.keepOpenText)
        guard try wizard(serial, at: .r12).peripheralId != nil else {
            throw stop(.r12, "This app did not record which Bluetooth device the ring is.")
        }
        // "Disconnect, wait 5 s, connect": the install's connection ended before R11.
        await clock.sleep(ms: Self.reconnectPauseMs)
        guard case .next(let phase)? = try await onLink(.r12, serial, { link -> LinkEnd in
            try await self.r12(serial, link)
            return .next(try await self.r13to15(serial, link))
        }) else {
            throw stopAfterLink(.r12, Self.reconnectFailureText)
        }
        return phase
    }

    /// R12 on its link: authenticate (00), `0c 00` gives a battery reply, hold the link 30 s. On success the
    /// ring's entry is created and `reconnect_ok` set, in one commit (a1 G1-2, C3-G3, C3-G6).
    private func r12(_ serial: String, _ link: RingLink) async throws {
        try await authenticate(serial, at: .r12, failureText: Self.reconnectFailureText)
        switch try await exchange(.battery, serial, at: .r12, accept: Self.batteryReply) {
        case .frame(let frame):
            try latchOnRefusal(frame, serial, at: .r12)
            guard Replies.battery(frame, atMs: clock.nowMs()) != nil else { throw stop(.r12, Self.reconnectFailureText) }
        case .timeout, .lost:
            throw stop(.r12, Self.reconnectFailureText)
        }
        guard try await quiet(serial, link, ms: Self.holdMs, at: .r12) else { throw stop(.r12, Self.reconnectFailureText) }
        let now = clock.nowMs()
        try commit(at: .r12) { s in
            guard var w = s.wizard, w.serial == serial, let peripheralId = w.peripheralId else {
                throw self.stop(.r12, Self.saveFailedText)
            }
            s.rings[serial] = RingState(
                peripheralId: peripheralId, hardwareId: w.hardwareId, firmware: w.firmware, bootloader: w.bootloader,
                api: w.api, cursorMs: 0, marker: nil, fetchBackMs: 0, ffAtTop: false, clockRecordKnown: false,
                ownClockMissed: false, replaying: false, unreachableSuspected: false, lastEvidenceMs: now,
                lastNewDataMs: 0, lastDrainMs: 0, nextAttemptMs: 0, retryStep: 0, damagedStreak: 0,
                authFailStreak: 0, registrationPending: true, verificationPending: !w.verifiedReported,
                cleanBeforeMs: w.resetPage?.wallMs, cleanFrame: w.resetPage)
            w.reconnectOk = true
            s.wizard = w
        }
        log.note("pairing", "R12 reconnect test passed; ring entry created")
    }

    /// R13 resumed: its own connection, authenticated, then R13 to R15.
    private func r13to15Again(_ serial: String) async throws -> Phase {
        guard case .next(let phase)? = try await onLink(.r13, serial, { link -> LinkEnd in
            try await self.authenticate(serial, at: .r13, failureText: "The link to the ring was lost. Put the ring next to the phone and tap Retry.")
            return .next(try await self.r13to15(serial, link))
        }) else {
            throw stopAfterLink(.r13, "The phone could not connect to the ring. Put the ring next to the phone and tap Retry.")
        }
        return phase
    }

    /// R13 (daytime heart rate automatic; the bundling probe, and `2f 02 03 01` only under G3's rule), R14
    /// (`12 09`, `0c 00`) and R15 (registration) on an authenticated link.
    private func r13to15(_ serial: String, _ link: RingLink) async throws -> Phase {
        let lostText = "The link to the ring was lost. Put the ring next to the phone and tap Retry."
        try await show(.r13, "Setting up the ring.")
        switch try await exchange(.daytimeHeartRateAuto, serial, at: .r13, accept: Self.replyTagged(0x23)) {
        case .frame(let frame):
            try latchOnRefusal(frame, serial, at: .r13)
            log.note("pairing", "R13 daytime heart rate: status \(frame.payload.count > 2 ? Self.hexByte(frame.payload[2]) : "none")")
        case .timeout: log.note("pairing", "R13 daytime heart rate: no reply")
        case .lost: throw stop(.r13, lostText)
        }
        // v3:1142: offered when the probe shows bundling off, or R16's extended fetch was refused.
        let refused = lock.withLock { fetchRefused.remove(serial) != nil }
        switch try await exchange(.featureStatus(feature: 0x05), serial, at: .r13, accept: Self.replyTagged(0x21)) {
        case .frame(let frame):
            log.note("pairing", "R13 bundling probe reply: \(Self.bundlingReplyText(frame))")
            try latchOnRefusal(frame, serial, at: .r13)
            if Self.bundlingShowsOff(frame) || refused { try await offerBundling(serial, lostText: lostText, fetchRefused: refused) }
        case .timeout:
            log.note("pairing", "R13 bundling probe: no reply")
            if refused { try await offerBundling(serial, lostText: lostText, fetchRefused: true) }
        case .lost: throw stop(.r13, lostText)
        }

        try await show(.r14, "Setting the ring's clock.")
        link.dropNotifications()
        try checkNotCancelled()
        do {
            try await sender.send(.setClock(unixSeconds: clock.nowMs() / 1000, tzByte: 0), context: try context(serial, at: .r14))
        } catch is GuardError {
            throw latch(serial, at: .r14, reason: "guard refused a frame")
        } catch let halt as Halt {
            throw halt
        } catch {
            throw stop(.r14, lostText)
        }
        guard try await quiet(serial, link, ms: Self.clockSettleMs, at: .r14) else { throw stop(.r14, lostText) }
        switch try await exchange(.battery, serial, at: .r14, accept: Self.batteryReply) {
        case .frame(let frame): try latchOnRefusal(frame, serial, at: .r14)
        case .timeout: log.note("pairing", "R14 battery: no reply")
        case .lost: throw stop(.r14, lostText)
        }

        try await show(.r15, "Registering the ring with your server.")
        if try await register(serial, at: .r15) {
            log.note("pairing", "R15 registered")
        } else {
            log.note("pairing", "R15 not registered; registration pending")
        }
        return .r16   // the link ends here: disconnect and the end of its reader, before R16 (a14 G-6)
    }

    /// The owner approves `2f 02 03 01` on a page that names it (G3); the answer is persisted, and only a
    /// persisted yes skips the page, never after R16's refused fetch in this process (`fetchRefused`, which
    /// also words the page). R16's refusal persists no, so a relaunch asks too; if that save failed the yes
    /// stays, and only a relaunch then skips the page: a residual, as the yes was given in this wizard.
    private func offerBundling(_ serial: String, lostText: String, fetchRefused: Bool) async throws {
        if try fetchRefused || !wizard(serial, at: .r13).bundlingApproved {
            guard case .yes = await owner.ask(.approveBundling(fetchRefused: fetchRefused)) else {
                log.note("pairing", "R13 bundling left off by the owner")
                try updateWizard(serial, at: .r13) { $0.bundlingApproved = false }   // a yes left by a failed save goes
                return
            }
            try updateWizard(serial, at: .r13) { $0.bundlingApproved = true }
        }
        switch try await exchange(.setBundlingOn, serial, at: .r13, accept: Self.replyTagged(0x04)) {
        case .frame(let frame):
            try latchOnRefusal(frame, serial, at: .r13)
            log.note("pairing", "R13 bundling set")
        case .timeout: log.note("pairing", "R13 bundling: no reply")
        case .lost: throw stop(.r13, lostText)
        }
    }

    /// R15, RA7 (and their retry): `PUT rings/{serial}` with the ring's attributes and the sanitised zone, and
    /// the entry's cutover as the start hint when it holds one (amendment 29 §6.2). A 200 clears
    /// `registration_pending`, and an upload pause set by `ring_not_registered` (no other), and stores the
    /// response's cutover; any failure leaves them set (a1 G1-2). False when not registered. PKG-7 (rule CLEAN): after a
    /// pairing (R15) it reports R2's snapshot while the phone's clock has not stepped since; a take-over's wizard has none.
    /// An entry with no clean time adopts the response's.
    private func register(_ serial: String, at step: PairingStep) async throws -> Bool {
        let s = try current(at: step)
        guard let ring = s.rings[serial] else { return false }
        let zone = zone.current()
        let now = clock.nowMs(), mono = clock.monotonic()
        let page = s.wizard?.serial == serial ? s.wizard?.resetPage : nil
        let info: RingInfo
        do {
            info = try await server.register(serial: serial, hardwareId: ring.hardwareId, firmware: ring.firmware,
                                             bootloader: ring.bootloader, api: ring.api,
                                             tz: ZoneName.sanitised(zone.name), utcOffsetSeconds: zone.utcOffsetSeconds,
                                             startHintMs: ring.cutoverUtcMs,
                                             cleanBeforeMs: page.flatMap {
                                                 DrainEngine.reportableCleanBefore(snapshotMs: $0.wallMs, snapshotMono: $0.mono,
                                                                                   nowMs: now, nowMono: mono)
                                             }, phoneNowMs: now)
        } catch {
            log.note("pairing", "registration failed (\(Self.describeServer(error)))")
            return false
        }
        let arrivedMs = clock.nowMs(), arrivedMono = clock.monotonic()
        try commit(at: step) { s in
            guard var r = s.rings[serial] else { return }
            r.registrationPending = false
            if info.state == "registered", let cutover = info.cutoverUtcMs { r.cutoverUtcMs = cutover }
            DrainEngine.adoptCleanBefore(&r, serverValueMs: info.cleanBeforeMs, serverNowMs: info.serverNowMs,
                                         phoneNowMs: arrivedMs, mono: arrivedMono)
            s.rings[serial] = r
            if s.uploadPause?.reason == "ring_not_registered" { s.uploadPause = nil }
        }
        return true
    }

    // MARK: R16, R17

    /// R16: the first drain, run by the engine from START with no connection or reader of the wizard's
    /// (a14 G-6). The gate is released at once after it (amendment 15 G-5).
    private func r16(_ serial: String) async throws -> Phase {
        await handOver()   // the R12-R15 link has ended: from here on the wizard holds no connection
        if let latch = try current(at: .r16).syncLatch { throw Halt(.latched(reason: latch.reason)) }
        try await show(.r16, "Reading the ring for the first time. " + Self.keepOpenText)
        try checkNotCancelled()   // a cancel while the page was up starts no session (A28 §7.10)
        let outcome = await drain.runSession(serial: serial, fromPairing: true)
        leaveGate()
        log.note("pairing", "R16 session: \(DrainEngine.describe(outcome))")
        switch outcome {
        case .ok:
            lock.withLock { _ = r16Retry.remove(serial) }
            return .r17
        case .latched(let reason):
            lock.withLock { _ = r16Retry.insert(serial) }
            throw Halt(.latched(reason: reason))
        case .error(DrainEngine.fetchRefusedReason):
            // The Retry resumes at R13, which offers the bundling page (v3:1142; design-app-2).
            lock.withLock {
                _ = r16Retry.remove(serial)
                _ = fetchRefused.insert(serial)
            }
            // Persisted: the next R13 asks before 2f 02 03 01, after a relaunch too (the set above only words it).
            try updateWizard(serial, at: .r16) { $0.bundlingApproved = false }
            throw stop(.r16, Self.fetchRefusedText)
        case .skipped, .error:
            lock.withLock { _ = r16Retry.insert(serial) }
            throw stop(.r16, "The first reading of the ring did not finish. The key is installed; put the ring next to the phone and tap Retry. The phone will also read the ring by itself.")
        }
    }

    /// R17: the closing page, then the wizard is cleared.
    private func r17(_ serial: String) async throws -> PairingOutcome {
        leaveGate()
        try await show(.r17, Self.r17Text)
        try commit(at: .r17) { s in
            if s.wizard?.serial == serial { s.wizard = nil }
        }
        log.note("pairing", "finished")
        return .finished
    }

    // MARK: Take over (amendment 29 §5): RA1-RA9

    /// Part "adopt" from its persisted state (§5.7): before RA6's commit (`auth_ok`), from RA1; after it, RA7
    /// (which does nothing unless registration or verification is pending), RA8 and RA9. The take-over never
    /// installs a key (rule RA-0).
    private func adopt(_ serial: String, _ open: WizardState?) async throws -> PairingOutcome {
        if open?.authOk != true {
            log.note("pairing", "take-over from ra1")
            // Rule LINK item 4: the factory made this run's flow on the entry's identifier.
            let hasEntry = try current(at: .ra1).rings[serial] != nil
            let byEntry = open?.peripheralId == nil && open?.scan != true && hasEntry
            do {
                let info = try await ra1(serial, open)
                try await ra2(serial, info)
                try await ra3(serial, info)
                try await ra4to6(serial, info, byEntry: byEntry)
            } catch let halt as Halt {
                if case .stopped = halt.outcome { forgetLink(serial) }
                throw halt
            }
        }
        try await ra7(serial)
        try await ra8(serial)
        return try await ra9(serial)
    }

    /// §5.5: every stop before RA6's commit clears what belonged to its link, in its own commit, so that a
    /// Retry never connects by an identifier that answered as a reset ring (protocol:P4-1). `scan` stays.
    /// Nothing after a cancel (A28 §7.10); a failed save leaves it to RA1's resume.
    private func forgetLink(_ serial: String) {
        guard !Task.isCancelled else { return }
        _ = try? state.update { s in
            guard var w = s.wizard, w.serial == serial, w.part == Self.partAdopt, !w.authOk,
                  w.peripheralId != nil || w.probeClass != nil else { return }
            Self.clearLink(&w)
            s.wizard = w
        }
    }

    /// The fields of one link (v3:991's reason): the identifier, the probe and the attributes.
    private static func clearLink(_ w: inout WizardState) {
        w.peripheralId = nil
        w.probeClass = nil
        w.hardwareId = nil
        w.firmware = nil
        w.bootloader = nil
        w.api = nil
    }

    /// RA1: the server only, no ring traffic. Opens the wizard; on a resume clears the last link's fields and
    /// `escrow_confirmed` (RA2 confirms the key again), keeping `scan` and `auth_no_result` (§5.7).
    private func ra1(_ serial: String, _ open: WizardState?) async throws -> RingInfo {
        try await show(.ra1, "Checking your server.")
        // RA4 could not connect while the latch is set: say so before the owner is asked for a key (review f).
        let now = try current(at: .ra1)
        if let latch = now.syncLatch { throw Halt(.latched(reason: latch.reason)) }
        // RA8's session skips under any drain pause but the one RA6 clears (audit 1 B-F2): stop before the wizard.
        if let pause = now.drainPause, pause.reason != Self.resetSentPause { throw stop(.ra1, Self.takeOverPausedText) }
        let status: ServerStatus
        let found: RingInfo?
        do {
            status = try await server.status()
            found = try await server.ring(serial: serial)
        } catch {
            throw stop(.ra1, Self.serverText(error))
        }
        guard status.role == "live" else { throw stop(.ra1, "This server is not your live server (its role is \(status.role)).") }
        guard let ring = found else { throw try closeTakeOver(serial, Self.takeOverUnknownRingText) }
        switch ring.state {
        case "registered": break
        case "ended": throw try closeTakeOver(serial, Self.takeOverEndedText)
        case "authorised": throw try closeTakeOver(serial, Self.takeOverAuthorisedText)
        default: throw try closeTakeOver(serial, Self.takeOverStatePrefix + "\(ring.state); it cannot be taken over.")
        }
        if let resetAt = ring.resetAtMs {
            throw try closeTakeOver(serial, Self.takeOverResetPrefix + "\(Self.utcText(resetAt)), by \(ring.resetDevice ?? "an unknown device")). This version cannot set a reset ring up again: do not reset it again, and stop and ask.")
        }
        guard let escrowed = ring.keyEscrowed else { throw stop(.ra1, Self.keyFileUnreadableText) }
        guard escrowed else { throw stop(.ra1, Self.takeOverNoEscrowText) }
        do {
            try state.noteCutovers([ring], phoneNowMs: clock.nowMs(), mono: clock.monotonic())
        } catch {
            throw stop(.ra1, Self.saveFailedText)
        }
        let unverified = ring.keyVerified != true
        try commit(at: .ra1) { s in
            guard var w = s.wizard else {
                s.wizard = WizardState(serial: serial, part: Self.partAdopt, keySha256: nil, escrowConfirmed: false,
                                       offlineCopyConfirmed: false, ownerResetConfirmed: false, peripheralId: nil,
                                       hardwareId: nil, firmware: nil, bootloader: nil, api: nil, promptSeen: false,
                                       probeClass: nil, bondProven: false, resetEvidence: nil, installState: .none,
                                       installAttempts: 0, installAckInferred: false, authOk: false, verifiedReported: false,
                                       reconnectOk: false, bundlingApproved: false, keyUnverified: unverified)
                return
            }
            guard w.serial == serial, w.part == Self.partAdopt, !w.authOk else {
                throw self.stop(.ra1, "A pairing of this ring is open. Finish it or abandon it first.")
            }
            Self.clearLink(&w)
            w.escrowConfirmed = false
            w.keyUnverified = unverified
            s.wizard = w
        }
        try await show(.ra1, Self.lastUploadText(ring.lastUpload))
        return ring
    }

    /// An RA1 or RA2 stop that closes an open take-over of `serial` (§5.5's "cleared"), so that Start or Take
    /// over can open a new wizard.
    private func closeTakeOver(_ serial: String, _ text: String, at step: PairingStep = .ra1) throws -> Halt {
        try commit(at: step) { s in
            if let w = s.wizard, w.serial == serial, w.part == Self.partAdopt, !w.authOk { s.wizard = nil }
        }
        return stop(step, text)
    }

    static func lastUploadText(_ upload: RingInfo.LastUpload?) -> String {
        guard let upload else { return "Your server holds no upload from this ring." }
        let device = upload.device.map { " from \($0)" } ?? ""
        let records = upload.records.flatMap { $0 > 0 ? ", \($0) records" : nil } ?? ""   // the usual empty final batch: none (audit 1 N2)
        return "Your server's last upload from this ring: \(utcText(upload.atMs))\(device)\(records)."
    }

    /// A server time as ISO 8601 in UTC.
    static func utcText(_ ms: UInt64) -> String {
        ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000))
    }

    /// RA2 (rule RA-K, §5.6): the Keychain's key when its fingerprint is the server's, else a typed key checked
    /// against it; then the server checks the full hash (`check_only`, which changes nothing). Only the hash
    /// leaves the phone. A typed key waits in the pending item until RA6's 00.
    private func ra2(_ serial: String, _ info: RingInfo) async throws {
        try await show(.ra2, "Checking the ring's key.")
        let stored = try storedKey(serial, at: .ra2)
        if let stored, let fingerprint = info.keyFingerprint, KeyHash.fingerprint(key: stored, digest: digest) != fingerprint {
            try await show(.ra2, "This phone holds a key with fingerprint \(KeyHash.fingerprint(key: stored, digest: digest)); your server holds \(fingerprint). If you restored your server, stop: docs/disaster-restore.md. Otherwise type the ring's key from your written copy.")
        }
        let key = try await escrowedKey(info, stored: stored, at: .ra2)
        let hash = KeyHash.sha256Hex(key: key, digest: digest)
        try checkNotCancelled()
        do {
            try await server.markKeyVerified(serial: serial, keySha256: hash, offlineCopyConfirmed: false, checkOnly: true)
        } catch let error as ServerError where error.status == 409 && error.code == "key_mismatch" {
            throw stop(.ra2, Self.takeOverKeyMismatchText)
        } catch let error as ServerError where error.status == 400 && error.code == "bad_body" {
            throw try closeTakeOver(serial, Self.takeOverOldServerText, at: .ra2)
        } catch {
            throw stop(.ra2, Self.serverText(error))
        }
        if key != stored {
            try checkNotCancelled()
            do {
                try keys.store(key: key, serial: Self.pendingKeyAccount(serial))
            } catch {
                throw stop(.ra2, "The key could not be stored on this phone.")
            }
        }
        try updateWizard(serial, at: .ra2) { w in
            w.keySha256 = hash
            w.escrowConfirmed = true
        }
    }

    /// RA3: the owner's page (the app asks for Bluetooth permission as it shows) and the Oura app cut off. It
    /// waits for Done, so it repeats RA1's last upload and the second-phone stop (audit 1 B-F1, A15: no RA1 tap).
    private func ra3(_ serial: String, _ info: RingInfo) async throws {
        try await show(.ra3, Self.lastUploadText(info.lastUpload) + " " + Self.takeOverIntroText + " " + Self.takeOverPrepareText)
        guard case .yes = await owner.ask(.confirmOuraAppCutOff) else {
            let abandonable = try current(at: .ra3).wizard.map(Self.abandonAllowed) ?? true
            throw stop(.ra3, abandonable ? Self.takeOverCutOffText : Self.takeOverCutOffNoAbandonText)
        }
    }

    /// RA4 to RA6 on one link (Rule LINK, §5.10). A failed connect by the entry's identifier sets `scan`, so
    /// that the next run's flow searches for the ring (item 4).
    private func ra4to6(_ serial: String, _ info: RingInfo, byEntry: Bool) async throws {
        try await show(.ra4, "Connecting to the ring. If iOS asks to pair, tap Pair.")
        guard try await onLink(.ra4, serial, { link in try await self.ra4to6(serial, info, link) }) != nil else {
            guard byEntry else { throw stopAfterLink(.ra4, Self.takeOverScanText) }
            try updateWizard(serial, at: .ra4) { $0.scan = true }
            throw stopAfterLink(.ra4, Self.takeOverIdentifierText)
        }
    }

    /// RA4's reads and checks, RA5's keyless probe, RA6's one authentication with its battery reply and hold,
    /// then RA6's one commit (§5.3, §5.4). Nothing derived from the key is sent before the serial matched, RA2's
    /// 204 and a `.keyed` probe on this link (rule RA-0).
    private func ra4to6(_ serial: String, _ info: RingInfo, _ link: RingLink) async throws -> Bool {
        let silent = "The ring did not answer. Put it on its charger next to this phone and tap Retry."
        guard case .frame(let fwFrame) = try await exchange(.firmware, serial, at: .ra4, accept: { $0.tag == 0x09 }),
              let firmware = Replies.firmware(fwFrame)
        else { throw stop(.ra4, silent) }
        guard case .frame(let serialFrame) = try await exchange(.serial, serial, at: .ra4, accept: { $0.tag == 0x19 }),
              let ringSerial = Replies.productText(serialFrame)
        else { throw stop(.ra4, silent) }
        guard ringSerial == serial else { throw stop(.ra4, Self.takeOverNotYourRingText) }
        guard case .frame(let hwFrame) = try await exchange(.hardwareId, serial, at: .ra4, accept: { $0.tag == 0x19 }),
              let hardwareId = Replies.productText(hwFrame)
        else { throw stop(.ra4, silent) }
        // An accident check only: a hardware id proves nothing about the device (§5.3).
        if let expected = info.hardwareId, expected != hardwareId { throw stop(.ra4, Self.takeOverNotYourRingText) }
        log.note("pairing", "RA4 reads done; insufficient security seen: \(transport.lastAttErrorWasInsufficientSecurity)")
        try updateWizard(serial, at: .ra4) { w in
            w.hardwareId = hardwareId
            w.firmware = firmware.firmware
            w.bootloader = firmware.bootloader
            w.api = firmware.api
        }

        try await show(.ra5, "Checking that the ring holds this app's key.")   // the app records peripheral_id here
        guard case .frame(let frame) = try await exchange(.battery, serial, at: .ra5, accept: Self.probeReply) else {
            throw stop(.ra5, silent)
        }
        let probe = ProbeClass.classify(frame)
        log.note("pairing", "RA5 probe: \(probe.rawValue)")
        switch probe {
        case .keyed: break
        case .r02, .battery: throw stop(.ra5, Self.takeOverResetAnswerText)
        case .other:
            throw stop(.ra5, "The ring answered the key check with something this app does not know (\(Self.hex(frame.encoded()))). Nothing more was sent to the ring.")
        }
        guard try updateWizard(serial, at: .ra5, { $0.probeClass = probe.rawValue }).peripheralId != nil else {
            throw stop(.ra5, "This app did not record which Bluetooth device the ring is. Nothing more was sent to the ring.")
        }

        try await show(.ra6, "Checking the key.")
        let chosen = try chosenKey(serial, at: .ra6)
        try await authenticate(serial, at: .ra6, failureText: Self.takeOverLostText)
        switch try await exchange(.battery, serial, at: .ra6, accept: Self.batteryReply) {
        case .frame(let frame):
            try latchOnRefusal(frame, serial, at: .ra6)
            guard Replies.battery(frame, atMs: clock.nowMs()) != nil else { throw stop(.ra6, Self.takeOverLostText) }
        case .timeout, .lost:
            throw stop(.ra6, Self.takeOverLostText)
        }
        guard try await quiet(serial, link, ms: Self.holdMs, at: .ra6) else { throw stop(.ra6, Self.takeOverLostText) }
        if chosen.pending {
            // §5.6 point 3: the serial's item, then the commit. A kill between the two resumes at RA1 with the
            // same key in both items.
            try checkNotCancelled()
            do {
                try keys.store(key: chosen.key, serial: serial)
            } catch {
                throw stop(.ra6, "The key could not be stored on this phone.")
            }
        }
        let now = clock.nowMs()
        try commit(at: .ra6) { s in
            guard var w = s.wizard, w.serial == serial, let peripheralId = w.peripheralId else {
                throw self.stop(.ra6, Self.saveFailedText)
            }
            if var r = s.rings[serial] {
                // §5.4, an entry exists: cursor 0 reads the ring's buffer again; `peripheralId` changes at RA9.
                r.cursorMs = 0
                r.marker = nil
                r.fetchBackMs = 0
                r.authFailStreak = 0
                r.registrationPending = true
                s.rings[serial] = r
            } else {
                s.rings[serial] = RingState(
                    peripheralId: peripheralId, hardwareId: w.hardwareId, firmware: w.firmware, bootloader: w.bootloader,
                    api: w.api, cursorMs: 0, marker: nil, fetchBackMs: 0, ffAtTop: false, clockRecordKnown: false,
                    ownClockMissed: false, replaying: false, unreachableSuspected: false, lastEvidenceMs: now,
                    lastNewDataMs: 0, lastDrainMs: 0, nextAttemptMs: 0, retryStep: 0, damagedStreak: 0,
                    authFailStreak: 0, registrationPending: true, verificationPending: false,
                    cutoverUtcMs: info.cutoverUtcMs)
            }
            // A take-over never checks the written copy: its verification, and every retry of it, says so.
            s.rings[serial]?.offlineCopyConfirmed = false
            w.authOk = true
            w.reconnectOk = true
            // RA7 reports an unverified key; a verified one has nothing to report.
            w.verifiedReported = !w.keyUnverified
            s.wizard = w
            if s.drainPause?.reason == Self.resetSentPause { s.drainPause = nil }
        }
        log.note("pairing", "RA6 passed; ring entry set to read from cursor 0")
        return true
    }

    /// RA7: registration (attributes and the start hint), then, for a key that was unverified, `PUT
    /// key/verified` with `offline_copy_confirmed` false. Failures leave them pending, retried as R15's and
    /// R11's are. Nothing when neither is pending (a resume, §5.7).
    private func ra7(_ serial: String) async throws {
        let s = try current(at: .ra7)
        guard let w = s.wizard, w.serial == serial else { throw stop(.ra7, "The pairing was closed.") }
        let unreported = w.keyUnverified && !w.verifiedReported
        guard s.rings[serial]?.registrationPending == true || s.rings[serial]?.verificationPending == true || unreported else { return }
        try await show(.ra7, "Registering the ring with your server.")
        if s.rings[serial]?.registrationPending == true {
            let registered = try await register(serial, at: .ra7)
            log.note("pairing", registered ? "RA7 registered" : "RA7 not registered; registration pending")
        }
        guard unreported || s.rings[serial]?.verificationPending == true, let hash = w.keySha256 else { return }
        try checkNotCancelled()
        do {
            try await server.markKeyVerified(serial: serial, keySha256: hash, offlineCopyConfirmed: false, checkOnly: false)
            try commit(at: .ra7) { s in Self.markVerified(&s, serial: serial) }
            log.note("pairing", "RA7 key verified")
        } catch let halt as Halt {
            throw halt
        } catch {
            log.note("pairing", "RA7 not verified (\(Self.describeServer(error))); verification pending")
            try commit(at: .ra7) { s in s.rings[serial]?.verificationPending = true }
        }
    }

    /// RA8: the first drain, as R16's (no connection of the wizard's; the gate released at once after it), on
    /// the flow's drain (Rule LINK item 2).
    private func ra8(_ serial: String) async throws {
        await handOver()
        if let latch = try current(at: .ra8).syncLatch { throw Halt(.latched(reason: latch.reason)) }
        try await show(.ra8, "Reading the ring. " + Self.keepOpenText)
        try checkNotCancelled()
        let outcome = await drain.runSession(serial: serial, fromPairing: true)
        log.note("pairing", "RA8 session: \(DrainEngine.describe(outcome))")
        switch outcome {
        case .ok: return   // the gate is left after RA9's commit, once the entry has the wizard's identifier
        case .latched(let reason):
            leaveGate()
            throw Halt(.latched(reason: reason))
        case .skipped, .error:
            leaveGate()
            if case .skipped = outcome, (try? state.read())?.drainPause != nil { throw stop(.ra8, Self.takeOverDrainPausedText) }
            throw stop(.ra8, Self.takeOverDrainText)
        }
    }

    /// RA9: one commit (the entry's identifier becomes the wizard's; the wizard closes), then the closing page.
    /// The gate is left after the commit (review observation 7): no background connect is armed by the
    /// entry's old identifier in between. A failed commit leaves it on `run`'s exit.
    private func ra9(_ serial: String) async throws -> PairingOutcome {
        try commit(at: .ra9) { s in
            guard let w = s.wizard, w.serial == serial, w.part == Self.partAdopt else { return }
            if let peripheralId = w.peripheralId { s.rings[serial]?.peripheralId = peripheralId }
            s.wizard = nil
        }
        leaveGate()
        log.note("pairing", "take-over finished")
        try? await show(.ra9, Self.takeOverDoneText + " " + Self.neverListText)   // committed: a cancel now changes nothing
        return .finished
    }

    /// Amendment 29 §6.2: every ring object read notes its cutover (registered rings only, never null). A
    /// failed write only logs, as the status screen's does: nothing here depends on it.
    private func noteCutovers(_ rings: [RingInfo]) {
        do {
            try state.noteCutovers(rings, phoneNowMs: clock.nowMs(), mono: clock.monotonic())
        } catch {
            log.note("pairing", "the rings' cutovers could not be saved")
        }
    }

    // MARK: Retries without the ring

    /// Registers before it verifies (amendment 29 §6.2): a server restored from an older archive answers
    /// `ring_not_registered` until the ring is registered again.
    private func retryPendingNow(_ serial: String) async {
        guard let s = try? state.read() else { return }
        let open = s.wizard?.serial == serial ? s.wizard : nil
        // A pairing of this serial before R12 (review m2): any entry in `rings` is an earlier pairing's, and
        // the new key has not passed the reconnect test. Neither retry runs; the wizard's own R11 and R15 run
        // when it resumes ("retried at every launch", v3 R11).
        if let open, !open.reconnectOk {
            log.note("pairing", "pending retries skipped: the pairing of this ring has not passed R12")
            return
        }
        if s.rings[serial]?.registrationPending == true {
            // A failed registration ends the retry: verifying now would set verified_at and void the hint (audit 1 D-1).
            guard (try? await register(serial, at: .r15)) == true else { return }
        }
        // Given up (the 10 s bound cancelled this task): no new server call.
        if Task.isCancelled { return }
        if open.map({ $0.authOk && !$0.verifiedReported }) == true || s.rings[serial]?.verificationPending == true {
            let hash: String? = open?.keySha256 ?? (try? keys.key(serial: serial)).flatMap { key in
                key.map { KeyHash.sha256Hex(key: $0, digest: digest) }
            }
            if let hash {
                do {
                    // The offline copy is confirmed before any install (P4), so a ring entry implies it, unless a
                    // take-over made or reset the entry (amendment 29, PA ruling on deviation 4).
                    try await server.markKeyVerified(serial: serial, keySha256: hash,
                                                     offlineCopyConfirmed: open?.offlineCopyConfirmed ?? s.rings[serial]?.offlineCopyConfirmed ?? true,
                                                     checkOnly: false)
                    _ = try? state.update { s in Self.markVerified(&s, serial: serial) }
                    log.note("pairing", "verification confirmed")
                } catch {
                    log.note("pairing", "verification still pending (\(Self.describeServer(error)))")
                }
            }
        }
    }

    /// After a 204 of `PUT key/verified`: the ring no longer waits for it, nor does an open wizard.
    private static func markVerified(_ s: inout AppState, serial: String) {
        if var r = s.rings[serial] {
            r.verificationPending = false
            s.rings[serial] = r
        }
        if var w = s.wizard, w.serial == serial, w.authOk {
            w.verifiedReported = true
            s.wizard = w
        }
    }

    // MARK: Authentication

    /// The nonce and the block (v3 G "Replies used below"). 00 returns. Another result latches; at R10 it also
    /// sets `install_state` "refused", so that nothing authenticates again (a1 G1-2). A result 01 or 03 also
    /// clears `install_sent_before`; 02 and other bytes keep it (amendment 28 §4). The nonce request refused
    /// (`2f 02 2f xx`, xx not 00) counts like that result byte, with no block computed or sent and
    /// `auth_no_result` unchanged (amendment 22 item 3, amendment 28 §4.4).
    ///
    /// The no-result count (amendment 28 §6.2, amendment 26 §1): 1 is added to `auth_no_result` and persisted
    /// immediately before the block is written. A result 00 sets it to 0; another result takes that 1 off in
    /// its latch's persist; silence, a lost link, or a kill inside the result wait leaves it. A `2f 02 2f 00`
    /// or a nonce of another length adds 1 when it arrives, and no block is sent. Whenever the count is 2 or
    /// more the wizard latches and sets it to 0 in the same persist: after silence or a lost link, after an
    /// unusable nonce reply, and at the start of every authentication, before `2f 01 2b`. Below 2 those stop
    /// with `failureText`. A nonce request with no reply at all stops and is not counted.
    private func authenticate(_ serial: String, at step: PairingStep, failureText: String) async throws {
        let key = try ringKey(serial, at: step)
        let takeOver = step == .ra6   // its latches clear the wizard and show a page (amendment 29 §5.5)
        if try wizard(serial, at: step).authNoResult >= Self.authFailuresToLatch {
            log.note("pairing", "\(step.rawValue) authentication: two without a result before it, nothing written")
            let halt = latch(serial, at: step, reason: Self.noResultLatchReason, noResult: 0, clearWizard: takeOver)
            throw takeOver ? try await latchPage(halt, at: step) : halt
        }
        guard case .frame(let nonceFrame) = try await exchange(.nonce, serial, at: step, accept: Self.replyTagged(0x2c)) else {
            throw stop(step, failureText)
        }
        let p = nonceFrame.payload
        if p.count == 2, p[0] == 0x2f, p[1] != 0x00 {
            log.note("pairing", "\(step.rawValue) nonce request refused, code \(Self.hexByte(p[1]))")
            throw try await latchPage(latch(serial, at: step, reason: "the ring refused the nonce request (2f 02 2f \(Self.hexByte(p[1])))",
                                            refuseInstall: step == .r10, clearInstallSentBefore: Self.clearsTheFlag(p[1]), clearWizard: takeOver),
                                      at: step, takeOverText: "The ring refused this phone before any key was used (2f 02 2f \(Self.hexByte(p[1]))). This app never installs a key here. " + Self.recoveryListA)
        }
        guard p.count == 16, p[0] == 0x2c else {
            log.note("pairing", "\(step.rawValue) nonce request: a reply of \(p.count) bytes, no nonce")
            // The reply arrived, so it counts even with a cancel pending (A26 §1, §6.2); run then stops for the cancel.
            let n = try wizard(serial, at: step).authNoResult + 1
            if n < Self.authFailuresToLatch { try updateWizard(serial, at: step, evenIfCancelled: true) { $0.authNoResult = n } }
            let halt = noResult(serial, at: step, count: n, failureText: failureText)
            throw takeOver ? try await latchPage(halt, at: step) : halt
        }
        let block: [UInt8]
        do {
            block = try Auth.block(nonce: Array(p.dropFirst()), key: key, cipher: cipher)
        } catch {
            throw stop(step, "The phone could not compute the authentication.")
        }
        let counted = try wizard(serial, at: step).authNoResult + 1
        try updateWizard(serial, at: step) { $0.authNoResult = counted }   // before the block (§6.2)
        let reply = try await exchange(.authenticate(block: block), serial, at: step, accept: { frame in
            frame.tag == 0x2f && frame.payload.count == 2 && frame.payload[0] == 0x2e
        })
        guard case .frame(let frame) = reply else {
            // A wait the cancel ended is no result of the ring's (A28 §7.10): nothing more is persisted or
            // notified; the +1 persisted before the block stays.
            if Task.isCancelled { throw interrupted }
            let halt = noResult(serial, at: step, count: counted, failureText: failureText)
            throw takeOver ? try await latchPage(halt, at: step) : halt
        }
        let result = frame.payload[1]
        guard result == 0x00 else {
            log.note("pairing", "\(step.rawValue) authentication refused (result \(Self.hexByte(result)))")
            throw try await latchPage(latch(serial, at: step, reason: "authentication refused (result \(Self.hexByte(result)))",
                                            refuseInstall: step == .r10, noResult: counted - 1,
                                            clearInstallSentBefore: Self.clearsTheFlag(result), clearWizard: takeOver),
                                      at: step, takeOverText: Self.takeOverRefusedText(result))
        }
        try updateWizard(serial, at: step) { $0.authNoResult = 0 }
    }

    static let noResultLatchReason = "authentication failed twice without a result"

    /// A result byte that clears `install_sent_before` (amendment 28 §4.1, §4.4): 01 or 03, a keyed ring's
    /// answer to a host that is not its own (v3:919). 02 says the ring is reset (v3:911), so a key of ours
    /// stored late can still land: it and every other byte keep the flag (§4.2).
    static func clearsTheFlag(_ result: UInt8) -> Bool { result == 0x01 || result == 0x03 }

    /// RA6's latch page for an authentication result other than 00 (amendment 29 §5.5).
    static func takeOverRefusedText(_ result: UInt8) -> String {
        switch result {
        case 0x03: return "The ring refused this phone (03: not the device that set it up). This app never installs a key here. " + recoveryListA
        case 0x01: return "The ring refused this key (01): it holds another key, usually the Oura app's. " + recoveryListB
        default: return "The ring answered (\(hexByte(result))) as a reset ring. Nothing more was sent."
        }
    }

    /// An authentication without a result, `count` being `auth_no_result` with it (persisted when below 2):
    /// at 2 or more it latches, and the count goes back to 0 in the latch's commit (amendment 28 §6.2).
    private func noResult(_ serial: String, at step: PairingStep, count: Int, failureText: String) -> Halt {
        log.note("pairing", "\(step.rawValue) authentication: no result (\(count) in a row)")
        if count >= Self.authFailuresToLatch {
            return latch(serial, at: step, reason: Self.noResultLatchReason, noResult: 0, clearWizard: step == .ra6)
        }
        return stop(step, failureText)
    }

    // MARK: Links and replies

    /// Opens one connection, runs `body` on it, then disconnects and ends the reader (`RingLink`). Nil when
    /// the connect failed or timed out. Refuses to connect while the sync latch is set.
    private func onLink<T: Sendable>(_ step: PairingStep, _ serial: String, _ body: (RingLink) async throws -> T) async throws -> T? {
        if let latch = try current(at: step).syncLatch { throw Halt(.latched(reason: latch.reason)) }
        try checkNotCancelled()
        await takeConnection(serial)
        let opened = await RingLink.withConnection(transport: transport, clock: clock, connectTimeoutMs: Self.connectTimeoutMs,
                                                   sender: sender) { link -> Result<T, Halt> in
            do {
                return .success(try await body(link))
            } catch let halt as Halt {
                return .failure(halt)
            } catch {
                return .failure(Halt(.stopped(at: step, reason: Self.saveFailedText)))
            }
        }
        lock.withLock { closedSincePage = true }
        switch opened {
        case .ran(.success(let value)): return value
        case .ran(.failure(let halt)): throw Halt(halt.outcome, linkClosed: true)
        case .connectFailed(let bluetoothOff):
            log.note("pairing", "\(step.rawValue) connect failed\(bluetoothOff ? ": Bluetooth unavailable" : "")")
            if bluetoothOff { throw stopAfterLink(step, Self.bluetoothOffText) }   // R12's warning: `warnedAgainstForget`
            return nil
        case .connectTimedOut:
            log.note("pairing", "\(step.rawValue) connect failed")
            return nil
        }
    }

    /// Sends `command` in the wizard's context and waits for a reply `accept` takes. A guard refusal latches
    /// (G3: the sender throws, the latch is set).
    private func exchange(_ command: Command, _ serial: String, at step: PairingStep, timeoutMs: UInt64 = PairingFlow.replyTimeoutMs,
                          lenient: Bool = true, accept: @escaping @Sendable (Frame) -> Bool) async throws -> Reply {
        let context = try context(serial, at: step)
        try checkNotCancelled()
        do {
            return .frame(try await sender.request(command, context: context, timeoutMs: timeoutMs, lenient: lenient, accept: accept))
        } catch is GuardError {
            throw latch(serial, at: step, reason: "guard refused a frame")
        } catch LinkError.timeout {
            return .timeout
        } catch {
            return .lost
        }
    }

    /// The wizard's send context: in pairing, with the wizard state as last committed.
    private func context(_ serial: String, at step: PairingStep) throws -> SendContext {
        SendContext(inPairing: true, wizard: try wizard(serial, at: step))
    }

    /// Waits `ms` on the link. False when the link is lost. A refusal (`2f 02 2f xx`, xx not 00) latches: it
    /// can only come after authentication here.
    private func quiet(_ serial: String, _ link: RingLink, ms: UInt64, at step: PairingStep) async throws -> Bool {
        let timer = link.arm(afterMs: ms)
        defer { link.disarm(timer) }
        while true {
            switch await link.next() {
            case .notification(let bytes):
                for frame in DrainEngine.replyFrames(bytes) { try latchOnRefusal(frame, serial, at: step) }
            case .timeout(let id) where id == timer:
                return true
            case .lost:
                return false
            default:
                continue
            }
        }
    }

    /// After authentication, a `2f 02 2f xx` reply with xx not 00 sets the latch (G3).
    private func latchOnRefusal(_ frame: Frame, _ serial: String, at step: PairingStep) throws {
        guard frame.tag == 0x2f, frame.payload.count == 2, frame.payload[0] == 0x2f, frame.payload[1] != 0x00 else { return }
        throw latch(serial, at: step, reason: "the ring refused a command (2f 02 2f \(Self.hexByte(frame.payload[1])))")
    }

    /// Sets the sync latch in one commit with the wizard's changes that go with it (`install_state` "refused"
    /// for a failed R10; `auth_no_result` set to `noResult`: 0 when two authentications without a result latch,
    /// or the 1 taken off for a result, amendment 28 §6.2; `install_sent_before` cleared by a result 01 or 03,
    /// §4), and notifies. `clearWizard`: RA6's latches close the take-over (amendment 29 §5.5).
    private func latch(_ serial: String, at step: PairingStep, reason: String, refuseInstall: Bool = false,
                       noResult: Int? = nil, clearInstallSentBefore: Bool = false, clearWizard: Bool = false) -> Halt {
        let now = clock.nowMs()
        do {
            try state.update { s in
                s.syncLatch = Pause(reason: reason, atMs: now)
                if var w = s.wizard, w.serial == serial {
                    if refuseInstall {
                        w.installState = .refused
                        w.installRefusedOnly = false   // R10 ran: an install was acknowledged (wizard-1)
                    }
                    if let noResult { w.authNoResult = noResult }
                    if clearInstallSentBefore { w.installSentBefore = false }
                    s.wizard = clearWizard ? nil : w
                }
            }
        } catch {
            return stop(step, Self.saveFailedText)
        }
        notifier.notify(kind: "sync_latch", text: "Ring sync stopped: \(reason). Open the app to see why.")
        log.note("pairing", "latched at \(step.rawValue)")
        return Halt(.latched(reason: reason))
    }

    /// A reply to the keyless probe (`ProbeClass.isReply`).
    static let probeReply: @Sendable (Frame) -> Bool = { ProbeClass.isReply($0) }

    /// A battery reply, or a refusal.
    static let batteryReply: @Sendable (Frame) -> Bool = { frame in
        frame.tag == 0x0d || (frame.tag == 0x2f && frame.payload.first == 0x2f)
    }

    /// A 0x2f reply whose payload starts with `first`, or a refusal.
    static func replyTagged(_ first: UInt8) -> @Sendable (Frame) -> Bool {
        { frame in frame.tag == 0x2f && (frame.payload.first == first || frame.payload.first == 0x2f) }
    }

    /// The bundling probe's reply shows bundling off. The layout is unmeasured [M 5] (v3: feature [1], mode
    /// [2], status [3], state [4]); until it is measured only a reply for feature 05 whose mode, status and
    /// state bytes are all 00 counts as off, so `2f 02 03 01` is offered as rarely as the reply allows.
    static func bundlingShowsOff(_ frame: Frame) -> Bool {
        let p = frame.payload
        return frame.tag == 0x2f && p.count >= 5 && p[0] == 0x21 && p[1] == 0x05 && p[2] == 0 && p[3] == 0 && p[4] == 0
    }

    /// [M 5] How R7 and R13 log the bundling probe's reply, so that the log of reset day records it: the fields this
    /// app knows and the length. Of any other frame only the length: R7 takes any `2f` frame as the reply, and what
    /// such a one holds is not known to be a feature status (audit m3; G2).
    static func bundlingReplyText(_ frame: Frame) -> String {
        let p = frame.payload, size = "\(p.count) bytes"
        if frame.tag == 0x2f, p.count == 2, p[0] == 0x2f { return "refused, code \(hexByte(p[1]))" }
        guard frame.tag == 0x2f, p.count >= 5, p[0] == 0x21, p[1] == 0x05 else { return "not recognised, " + size }
        return "mode \(hexByte(p[2])), status \(hexByte(p[3])), state \(hexByte(p[4])), " + size
    }

    /// Evidence A or B for a probe class (a1 G1-1); nil when the class is no evidence of a reset.
    private func evidence(_ probe: ProbeClass) -> String? {
        switch probe {
        case .r02: return "A"
        case .battery where keyedProbeReply == .refused: return "B"
        default: return nil
        }
    }

    // MARK: State

    /// One commit through `StateStore.update`. A `Halt` thrown by `body` passes; any other error stops.
    @discardableResult
    /// `evenIfCancelled`: a record of a ring reply that already arrived, kept with a cancel pending (A28 §7.10
    /// stops what the wizard does next, not what the ring already said).
    private func commit(at step: PairingStep, evenIfCancelled: Bool = false, _ body: (inout AppState) throws -> Void) throws -> AppState {
        if !evenIfCancelled { try checkNotCancelled() }
        do {
            return try state.update(body)
        } catch let halt as Halt {
            throw halt
        } catch {
            throw stop(step, Self.saveFailedText)
        }
    }

    /// One commit of the wizard's own fields; the wizard must be open for `serial`.
    @discardableResult
    private func updateWizard(_ serial: String, at step: PairingStep, evenIfCancelled: Bool = false,
                              _ change: (inout WizardState) -> Void) throws -> WizardState {
        let s = try commit(at: step, evenIfCancelled: evenIfCancelled) { s in
            guard var w = s.wizard, w.serial == serial else { throw self.stop(step, "The pairing was closed.") }
            change(&w)
            s.wizard = w
        }
        guard let w = s.wizard else { throw stop(step, "The pairing was closed.") }
        return w
    }

    private func current(at step: PairingStep) throws -> AppState {
        do {
            return try state.read()
        } catch {
            throw stop(step, "The app's state cannot be read now. Unlock the phone and try again.")
        }
    }

    /// The open wizard for `serial`, or nil when none is open.
    private func openWizard(_ serial: String, at step: PairingStep) throws -> WizardState? {
        guard let w = try current(at: step).wizard else { return nil }
        guard w.serial == serial else { throw stop(step, "A pairing for another ring is open. Finish it first.") }
        return w
    }

    private func wizard(_ serial: String, at step: PairingStep) throws -> WizardState {
        guard let w = try openWizard(serial, at: step) else { throw stop(step, "The pairing was closed.") }
        return w
    }

    /// The key in the Keychain for `serial`: 16 bytes whose SHA-256 is the wizard's `key_sha256`. In a take-over
    /// the pending item's when its key hashes so, else the serial's (amendment 29 §5.6 point 4).
    private func ringKey(_ serial: String, at step: PairingStep) throws -> [UInt8] {
        try chosenKey(serial, at: step).key
    }

    /// `ringKey`, and whether it came from the pending item.
    private func chosenKey(_ serial: String, at step: PairingStep) throws -> (key: [UInt8], pending: Bool) {
        let w = try wizard(serial, at: step)
        let matches: ([UInt8]?) -> Bool = { key in
            guard let key, key.count == 16 else { return false }
            return w.keySha256 == KeyHash.sha256Hex(key: key, digest: self.digest)
        }
        do {
            if w.part == Self.partAdopt, let pending = try? keys.key(serial: Self.pendingKeyAccount(serial)), matches(pending) {
                return (pending, true)
            }
            let key = try keys.key(serial: serial)
            guard matches(key), let key else { throw stop(step, "The key on this phone is not the one chosen for this ring.") }
            return (key, false)
        } catch let halt as Halt {
            throw halt
        } catch {
            throw stop(step, "The key store on this phone cannot be read now. Unlock the phone and try again.")
        }
    }

    // MARK: Server checks

    /// P1, R1 and R8: role "live"; no other ring "registered"; this ring "authorised"; with `backup`, a backup
    /// under 48 hours old by the server's clock; with `fingerprint`, the server holds a key with exactly it.
    private func serverChecks(_ serial: String, at step: PairingStep, backup: Bool, fingerprint: String?) async throws {
        let status: ServerStatus
        do {
            status = try await server.status()
        } catch {
            throw stop(step, Self.serverText(error))
        }
        guard status.role == "live" else {
            throw stop(step, "This server is not your live server (its role is \(status.role)).")
        }
        noteCutovers(status.rings)
        guard !status.rings.contains(where: { $0.serial != serial && $0.state == "registered" }) else {
            throw stop(step, "Another ring is registered on your server. End its ownership first.")
        }
        if backup {
            guard let ok = status.backupLastOkMs else { throw stop(step, "Your server has no successful backup. Run a backup first.") }
            guard status.serverTimeMs < saturatingAdd(ok, Self.backupMaxAgeMs) else {
                throw stop(step, "Your server's last backup is more than 48 hours old. Run a backup first.")
            }
        }
        let ring: RingInfo?
        do {
            ring = try await server.ring(serial: serial)
        } catch {
            throw stop(step, Self.serverText(error))
        }
        guard let ring else { throw stop(step, Self.unknownRingText) }
        // §6.2 has nothing to note here: P1 refuses a serial with an entry, which only R12 creates (after R8).
        if step == .p1 && ring.state == "registered" { throw stop(step, Self.registeredAtP1Text) }
        guard ring.state == "authorised" else {
            throw stop(step, "This ring is \(ring.state) on your server, not authorised for a new pairing.")
        }
        if let fingerprint {
            guard ring.keyEscrowed != nil else { throw stop(step, Self.keyFileUnreadableText) }
            guard ring.keyEscrowed == true, ring.keyFingerprint == fingerprint else {
                throw stop(step, "Your server does not hold this phone's key for the ring (the fingerprints differ).")
            }
        }
    }

    static let unknownRingText = "This ring is not authorised on your server. Run `cli ring authorise` with its serial first."
    /// The server's `UNKNOWN_KEY_BLOCK` (m-D6): it cannot say whether it holds a key.
    static let keyFileUnreadableText = "Your server cannot read its ring-key file (ring_keys.json in its data folder), so whether it holds a key for this ring is unknown. Nothing was sent to the ring; fix the file and try again."

    /// The page text for a failed server call (v3 A3's table, for the wizard's endpoints).
    static func serverText(_ error: Error) -> String {
        guard let e = error as? ServerError, let status = e.status else {
            if (error as? ServerError)?.code == ServerError.noServer {
                return "No server is set up on this phone. Import a pairing bundle on the Server screen, then try again."
            }
            return "Your server could not be reached. Nothing was sent to the ring; try again."
        }
        let label = e.code.map(ServerError.label)
        switch (status, e.code ?? "") {
        case (400, "bad_body"): return "The app and the server disagree (bad_body). Nothing was sent to the ring."
        case (401, _), (403, "scope"): return "Reconnect this phone to your server. Nothing was sent to the ring."
        case (403, _), (409, _): return "Your server refused the pairing (\(label ?? "")). Nothing was sent to the ring."
        case (404, "unknown_ring"): return unknownRingText
        default: return "Your server answered \(status)\(label.map { " (\($0))" } ?? ""). Nothing was sent to the ring; try again."
        }
    }

    static func describeServer(_ error: Error) -> String {
        guard let e = error as? ServerError else { return "no response" }
        return "\(e.status.map(String.init) ?? "no status") \(e.code.map(ServerError.label) ?? "")"
    }

    // MARK: Holding the connection (amendment 17 G-5 rule 6)

    /// The wizard takes the ring's connection (the first scope of this run).
    private func takeConnection(_ serial: String) async {
        let first: Bool = lock.withLock {
            defer { holding = true }
            return !holding
        }
        if first { await setPairingSerial(serial) }
    }

    /// The hand-over before R16: the wizard holds no connection from here on.
    private func handOver() async {
        lock.withLock { holding = false }
        await setPairingSerial(nil)
    }

    /// On every exit of `run`: one `disconnect()` while the wizard holds the connection, unless the exit
    /// already closed the link or a connection scope closed it after the last page; then `pairingSerial` is
    /// nil.
    private func leaveConnection(linkClosed: Bool) async {
        let (held, closed): (Bool, Bool) = lock.withLock {
            defer { holding = false }
            return (holding, closedSincePage)
        }
        if held && !linkClosed && !closed { await transport.disconnect() }
        await setPairingSerial(nil)
    }

    /// `gate.setPairingSerial(_:)` (T G-5 rule 6 as amendment 23 §4 point 4 names it), through `onAppExecutor`
    /// (T rule 10).
    private func setPairingSerial(_ serial: String?) async {
        let gate = self.gate
        await onAppExecutor { gate.setPairingSerial(serial) }
    }

    // MARK: The gate (G-5 rule 8, amendment 23 §2)

    /// Awaits `gate.enterPairing()`, showing `finishingSyncText` while it waits.
    private func enterGate() async -> SessionGate.Entry {
        lock.withLock { gateAnswered = false }
        async let watched: Void = showWhileWaiting()
        let entry = await gate.enterPairing()
        lock.withLock { gateAnswered = true }
        await watched
        return entry
    }

    /// The waiting page, decided from the gate's own state while `enterPairing()` runs beside this (review m6):
    /// `pairingWaits` is true while the call waits for running sessions or for a gate another call set, so
    /// the page shows for either wait and never once this call has its answer. `pairingActive` is not read:
    /// it may be another call's gate. Until one of the two is seen this looks again: first after a yield, then
    /// every `gateLookMs`. Stops looking when the task is cancelled (the owner left).
    private func showWhileWaiting() async {
        var looks = 0
        while !Task.isCancelled {
            if lock.withLock({ gateAnswered }) { return }
            if gate.pairingWaits {
                await owner.show(step: .syncWait, message: Self.finishingSyncText)
                return
            }
            looks += 1
            if looks == 1 {
                await Task.yield()
            } else {
                await clock.sleep(ms: Self.gateLookMs)
            }
        }
    }

    /// `leavePairing()`, once for this run's `.entered`: at R16's end or on the exit, whichever comes first.
    private func leaveGate() {
        let mine: Bool = lock.withLock {
            defer { entered = false }
            return entered
        }
        guard mine else { return }
        gate.leavePairing()
        log.note("pairing", "left the gate")
    }

    /// A page of the run, after the grant. Once the task is cancelled nothing more is shown (A28 §7.10). A
    /// take-over's page ends with `noForgetText` unless it names Forget This Device (amendment 29 §5.5).
    private func show(_ step: PairingStep, _ message: String) async throws {
        try checkNotCancelled()
        lock.withLock {
            lastShown = step
            closedSincePage = false
        }
        let warned = Self.isTakeOver(step) && !message.contains("Forget This Device")
        await owner.show(step: step, message: warned ? message.trimmingCharacters(in: .whitespaces) + " " + Self.noForgetText : message)
    }

    /// A28 §7.10: once `run`'s task is cancelled after the grant, the wizard shows, persists, connects and
    /// writes nothing more, and stops at the last step it showed.
    private func checkNotCancelled() throws {
        if Task.isCancelled { throw interrupted }
    }

    private var interrupted: Halt {
        Halt(.stopped(at: lock.withLock { lastShown } ?? .syncWait, reason: Self.interruptedText))
    }

    // MARK: Helpers

    private func stop(_ step: PairingStep, _ reason: String) -> Halt {
        Halt(.stopped(at: step, reason: withoutResetAdvice(reason)))
    }

    /// A stop right after a connection scope ended (its `disconnect()` is this exit's).
    private func stopAfterLink(_ step: PairingStep, _ reason: String) -> Halt {
        Halt(.stopped(at: step, reason: withoutResetAdvice(reason)), linkClosed: true)
    }

    /// Amendment 28 §3.2 (with the PA's ruling 1 on it: the cause stays): while `install_sent_before` is true,
    /// a stop text that advises a reset or Forget This Device, or says nothing has been changed, keeps its
    /// cause and reads `flagText` in place of the advice (`flagLatchedText` while the sync latch is set). R12's
    /// failure text, which says "Do not use Forget This Device", stays. A state that cannot be read counts as
    /// the flag true: no reset advice when in doubt. With the flag false and the latch set, a1:390's text
    /// reads `latchedStartOverToR2Text` (the PA's ruling 3).
    private func withoutResetAdvice(_ text: String) -> String {
        // `noForgetText` forbids Forget This Device: no advice.
        let advice = text.replacingOccurrences(of: Self.noForgetText, with: "")
        guard text != Self.reconnectFailureText, text != Self.everyInstallRefusedText,
              Self.resetAdvice.contains(where: advice.contains) else { return text }
        guard let s = try? state.read() else { return Self.keepingTheCause(text, advice: Self.flagText) }
        guard s.wizard?.installSentBefore == true else {
            guard s.syncLatch != nil, text.hasSuffix(Self.startOverToR2Text) else { return text }
            return String(text.dropLast(Self.startOverToR2Text.count)) + Self.latchedStartOverToR2Text
        }
        return Self.keepingTheCause(text, advice: s.syncLatch == nil ? Self.flagText : Self.flagLatchedText)
    }

    /// The sentences of `text` before its advice, then `advice`. The advice starts at a1:390's Start over text,
    /// or at the first sentence that holds a phrase of `resetAdvice`, and runs to the end.
    static func keepingTheCause(_ text: String, advice: String) -> String {
        let body = text.hasSuffix(startOverToR2Text) ? String(text.dropLast(startOverToR2Text.count)) : text
        let parts = body.trimmingCharacters(in: .whitespaces).components(separatedBy: ". ")
        var cause: [String] = []
        for (i, part) in parts.enumerated() where !part.isEmpty {
            let sentence = i < parts.count - 1 ? part + "." : part
            if resetAdvice.contains(where: sentence.contains) { break }
            cause.append(sentence)
        }
        return (cause + [advice]).joined(separator: " ")
    }

    /// The page of a latch that a result other than 00, or a refused nonce request, set at R10, R12 or R13
    /// (amendment 28 §3.2): the latch's reason, then at R10 with `"refused"` the Start over advice (§3.2's
    /// latched form while the flag is kept; a1:390's text in its latched form, `latchedStartOverToR2Text`,
    /// once a result 01 or 03 cleared it: the PA's ruling 3), and at R12 or
    /// R13 R12's failure text (v3:1000), which offers no Start over: `startOver()` is refused there.
    /// At RA6 the page is the take-over's (amendment 29 §5.5), with `takeOverText`; its wizard is gone.
    private func latchPage(_ halt: Halt, at step: PairingStep, takeOverText: String = "") async throws -> Halt {
        guard case .latched(let reason) = halt.outcome else { return halt }
        if step == .ra6 {
            try await show(step, "The ring's sync is stopped: \(reason). " + takeOverText)
            return halt
        }
        guard let w = try current(at: step).wizard else { return halt }
        let advice: String
        switch step {
        case .r10 where w.installState == .refused: advice = w.installSentBefore ? Self.flagLatchedText : Self.latchedStartOverToR2Text
        case .r12, .r13: advice = Self.reconnectFailureText
        default: return halt
        }
        try await show(step, "The ring's sync is stopped: \(reason). " + advice)
        return halt
    }

    /// 32 hex characters, upper or lower case, with any spaces or dashes between them.
    static func parseKey(_ text: String) -> [UInt8]? {
        let digits = text.unicodeScalars.filter { $0 != " " && $0 != "-" }
        guard digits.count == 32 else { return nil }
        var out: [UInt8] = []
        var high: UInt8?
        for scalar in digits {
            guard let nibble = hexValue(scalar) else { return nil }
            if let h = high {
                out.append(h << 4 | nibble)
                high = nil
            } else {
                high = nibble
            }
        }
        return out
    }

    private static func hexValue(_ scalar: Unicode.Scalar) -> UInt8? {
        switch scalar {
        case "0" ... "9": return UInt8(scalar.value - 48)
        case "a" ... "f": return UInt8(scalar.value - 87)
        case "A" ... "F": return UInt8(scalar.value - 55)
        default: return nil
        }
    }

    static func hexByte(_ b: UInt8) -> String { DrainEngine.hexByte(b) }

    /// Bytes as spaced hex pairs, for a page that shows a reply. A frame starting `24` or `2f 11 2d` (an
    /// install or an authentication block, echoed) is redacted, as G2 asks wherever a frame could be shown
    /// (ios-protocol-safety-6).
    static func hex(_ bytes: [UInt8]) -> String {
        redacted(bytes) ?? bytes.map(hexByte).joined(separator: " ")
    }

    /// The tag and length of a frame starting `24` or `2f 11 2d`; nil for any other frame.
    static func redacted(_ bytes: [UInt8]) -> String? {
        guard bytes.first == 0x24 || bytes.starts(with: [0x2f, 0x11, 0x2d]) else { return nil }
        return "\(hexByte(bytes[0])) … (\(bytes.count) bytes, not shown)"
    }

    static func describe(_ outcome: PairingOutcome) -> String {
        switch outcome {
        case .finished: return "finished"
        case .stopped(let step, _): return "stopped at \(step.rawValue)"
        case .latched: return "latched"
        }
    }
}
#endif
