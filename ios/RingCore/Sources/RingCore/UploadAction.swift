// What the app does with the answer to one batch upload: the table of design v3 A3, implemented once
// here so that it is tested on Linux (with amendment 1 A3-1 and amendment 3 C3-A3).

public enum UploadAction: Equatable, Sendable {
    /// 200: delete the batch file and its entry; drop the uploaded tz_log entries; reset the rejection counter.
    case done
    /// The server refused this body: move the file to `Outbox/rejected/` and count one rejection.
    case reject(code: String)
    /// Keep the file and set the upload pause with the code.
    case pauseUploads(code: String)
    /// Credentials refused: stop uploading, keep the outbox, show "reconnect to server".
    case stopAuth(code: String)
    /// Wait this many seconds, then retry the same request. The server's value, unchanged; `StateStore`
    /// clamps it to 1 to 3,600 seconds (amendment 18 K).
    case retryAfter(seconds: Int)
    /// Keep the file; back off 1, 5, 15, 60 minutes, then every 6 hours.
    case backoff
    /// An answer the upload endpoint never gives: keep the file and show it as a bug.
    case showBug(code: String)
}

/// The action for one upload response. `status` is nil when no response arrived (network error, timeout,
/// TLS failure, or a connection closed without a response, as nginx's 444). `code` is the `code` of the
/// JSON error body when there is one; a response without one (from a proxy) uses the status as text
/// (C3-A3). The action is shown and logged, and its code can become the pause's reason: it carries the app's label
/// of the code (`ServerError.label`), never text the app does not know. `retryAfter` is the `Retry-After` header in seconds. It is passed through unchanged, zero or
/// less included; `StateStore` clamps it, once, where it becomes a wait (amendment 18 K).
///
/// Answers outside the table are handled conservatively, so that no file is ever moved or deleted on an
/// answer the table does not name: any other 401 stops like the 401 row, any other 5xx backs off, and
/// everything else is shown as a bug with the file kept in the outbox.
public func uploadAction(status: Int?, code: String?, retryAfter: Int?) -> UploadAction {
    guard let status else { return .backoff }
    let named = code.map(ServerError.label) ?? String(status)
    /// "wait that long" when the header is there; without it the back-off applies.
    func waitOrBackoff() -> UploadAction {
        if let retryAfter { return .retryAfter(seconds: retryAfter) }
        return .backoff
    }
    switch (status, code) {
    case (200, _):
        return .done
    case (400, "bad_container"?), (400, "bad_header"?), (400, "bad_record"?), (409, "batch_conflict"?):
        return .reject(code: named)
    case (411, _), (413, _), (415, _):
        return .reject(code: named)   // length_required, too_large, bad_media_type: same as 400
    case (401, _), (403, "scope"?):
        return .stopAuth(code: named)
    case (403, "ring_not_authorised"?), (403, "ring_not_registered"?), (403, "synthetic_serial"?),
         (403, "role_mismatch"?):
        return .pauseUploads(code: named)
    case (429, _), (503, _):
        return waitOrBackoff()   // rate, byte_budget; busy (Retry-After: 30), role_not_set
    case (500 ... 599, _):
        return .backoff          // 500, 502, 504 and 507 disk_low; any other 5xx likewise
    default:
        // bad_body, unknown_ring, key_exists, key_mismatch, another_ring_active belong to endpoints 2-5;
        // not_found is a bug by the table. Unknown codes and statuses are shown the same way.
        return .showBug(code: named)
    }
}
