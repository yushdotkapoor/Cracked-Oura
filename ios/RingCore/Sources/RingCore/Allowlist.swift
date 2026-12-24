// The guard: an allowlist of exact frames (design v3 G3, with amendment 1 G3-1 for the authentication
// row). CommandSender is the only caller of RingTransport.write and checks every frame here immediately
// before the write. A frame that matches no row is a violation.
//
// The J test build (RING_J_TEST, design v3 J) has its own table: the nine frames of the J set, with no
// condition and no other row.

public enum GuardError: Error {
    case notAllowed
}

public enum Allowlist {
    /// Throws `GuardError.notAllowed` unless `bytes` is exactly a frame of the table and its condition holds.
    ///
    /// Contexts: a sync sends with `inPairing` false and `wizard` nil. `PairingFlow` sends with `inPairing`
    /// true and the wizard state. A context with only one of the two set is read as "in the wizard", so the
    /// stricter rule applies. A live session sends with `live` true as well (LIVE-1): a sync otherwise.
    public static func check(_ bytes: [UInt8], context: SendContext, digest: RingDigest) throws {
        guard allows(bytes, context: context, digest: digest) else { throw GuardError.notAllowed }
    }

    #if RING_J_TEST
    /// The J set: firmware, serial, hardware id, `0c 00`, the nonce request and the four read-only probes.
    static let jTest: [[UInt8]] = [
        [0x08, 0x03, 0x00, 0x00, 0x00],          // firmware
        [0x18, 0x03, 0x08, 0x00, 0x10],          // serial
        [0x18, 0x03, 0x18, 0x00, 0x10],          // hardware id
        [0x0c, 0x00],                            // battery, the keyless probe
        [0x2f, 0x01, 0x2b],                      // nonce
        [0x2f, 0x02, 0x20, 0x05], [0x2f, 0x02, 0x20, 0x02],   // read feature status: bundling, daytime HR
        [0x2f, 0x02, 0x01, 0x00], [0x2f, 0x02, 0x01, 0x01],   // read capabilities
    ]

    private static func allows(_ bytes: [UInt8], context: SendContext, digest: RingDigest) -> Bool {
        jTest.contains(bytes)
    }
    #else
    /// Frames allowed exactly as written, with no condition.
    static let unconditional: [[UInt8]] = [
        [0x08, 0x03, 0x00, 0x00, 0x00],          // firmware
        [0x18, 0x03, 0x08, 0x00, 0x10],          // serial
        [0x18, 0x03, 0x18, 0x00, 0x10],          // hardware id
        [0x0c, 0x00],                            // battery, the keyless probe
        [0x2f, 0x01, 0x2b],                      // nonce
        [0x2f, 0x03, 0x22, 0x02, 0x01],          // daytime heart rate mode automatic
        [0x28, 0x01, 0x00],                      // flush
        [0x2f, 0x02, 0x20, 0x05], [0x2f, 0x02, 0x20, 0x02],   // read feature status: bundling, daytime HR
        [0x2f, 0x02, 0x01, 0x00], [0x2f, 0x02, 0x01, 0x01],   // read capabilities
    ]

    /// LIVE-1: allowed only in a live session's context (`SendContext.live`, outside the wizard); a sync and the wizard
    /// are refused them. These five only: no other mask, duration, mode or subscription value.
    static let liveOnly: [[UInt8]] = [
        [0x06, 0x07, 0x20, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00],   // accelerometer stream, 1 minute
        [0x06, 0x04, 0x00, 0x00, 0x00, 0x00],                     // every real-time stream off
        [0x2f, 0x03, 0x22, 0x02, 0x03],                           // daytime heart rate mode CONNECTED_LIVE
        [0x2f, 0x03, 0x26, 0x02, 0x02],                           // LIVE-2: daytime heart rate subscription LATEST
        [0x2f, 0x03, 0x26, 0x02, 0x00],                           // LIVE-2: and back to 0; no other `2f 03 26`
    ]

    /// METRICS-1: the three sensors' frames: read the mode, on, off. Allowed only in a context that names them
    /// (`SendContext.sensors`), which only the drain's reads after FINAL and the owner's switch have. No other id or mode.
    static let sensorFrames: [RingSensor: (read: [UInt8], on: [UInt8], off: [UInt8])] = [
        .steps: ([0x2f, 0x02, 0x20, 0x0b], [0x2f, 0x03, 0x22, 0x0b, 0x01], [0x2f, 0x03, 0x22, 0x0b, 0x00]),
        .bloodOxygen: ([0x2f, 0x02, 0x20, 0x04], [0x2f, 0x03, 0x22, 0x04, 0x01], [0x2f, 0x03, 0x22, 0x04, 0x00]),
        .workoutHeartRate: ([0x2f, 0x02, 0x20, 0x03], [0x2f, 0x03, 0x22, 0x03, 0x01], [0x2f, 0x03, 0x22, 0x03, 0x00]),
    ]

    private static func allows(_ bytes: [UInt8], sensors: SensorAccess) -> Bool {
        switch sensors {
        case .read:
            return sensorFrames.values.contains { $0.read == bytes }
        case .set(let sensor, let on):
            guard let frames = sensorFrames[sensor] else { return false }
            return bytes == frames.read || bytes == (on ? frames.on : frames.off)
        }
    }

    private static func allows(_ bytes: [UInt8], context: SendContext, digest: RingDigest) -> Bool {
        if let sensors = context.sensors {
            return !context.inPairing && context.wizard == nil && !context.live && allows(bytes, sensors: sensors)
        }
        if unconditional.contains(bytes) { return true }
        let inWizard = context.inPairing || context.wizard != nil
        if liveOnly.contains(bytes) { return context.live && !inWizard }
        switch bytes.count {
        case 19 where bytes.starts(with: [0x2f, 0x11, 0x2d]):
            // Authenticate. In a sync always. In the wizard only when install_state is "acked" (a1 G3-1); in a
            // take-over (part "adopt", amendment 29 §9.1, security:SEC-8) only once the server confirmed the key's
            // full hash (`escrow_confirmed`) and this link's probe said "keyed", whatever install_state holds.
            guard inWizard else { return true }
            guard let w = context.wizard else { return false }
            if w.part == "adopt" { return w.escrowConfirmed && w.probeClass == "keyed" }
            return w.installState == .acked
        case 18 where bytes.starts(with: [0x24, 0x10]):
            // Install the key: only from PairingFlow, with every condition of the row. A second line of
            // defence (Project Agent ruling on the WP5a review): never after the ring refused an install
            // (`install_state` "refused"), because G1 allows no further install or authentication then; only
            // "Start over" clears that state.
            // Only in the reset part: a take-over never installs a key (amendment 29 §5.8, §9.1).
            guard context.inPairing, let w = context.wizard, w.part == "reset" else { return false }
            let key = Array(bytes[2...])
            return w.installState != .refused
                && w.escrowConfirmed
                && w.offlineCopyConfirmed
                && w.bondProven
                && (w.resetEvidence == "A" || w.resetEvidence == "B")
                && (0 ... 2).contains(w.installAttempts)
                && w.keySha256 == KeyHash.sha256Hex(key: key, digest: digest)
        case 11 where bytes.starts(with: [0x12, 0x09]):
            return true   // set the ring clock
        case 14 where bytes.starts(with: [0x2f, 0x0c, 0x41, 0x00]) && bytes[12] == 0x00 && bytes[13] == 0x10:
            return true   // the extended fetch: buffer 0, at most 4096 events
        case 4 where bytes == [0x2f, 0x02, 0x03, 0x01]:
            // Set bundling on: only from PairingFlow with bundling_approved, in the reset part (amendment 29 §9.1).
            return context.inPairing && context.wizard?.bundlingApproved == true && context.wizard?.part == "reset"
        default:
            return false
        }
    }
    #endif
}
