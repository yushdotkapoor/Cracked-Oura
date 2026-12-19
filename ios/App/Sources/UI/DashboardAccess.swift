// How the dashboard token reaches this phone (design v3 amendment 30; dash-token-delivery.md §2.7): the owner runs
// `cli ring grant-dashboard <device>` on the server and types the one-time code it prints on Today. The app sends
// the code with the ring token (ServerClient.dashboardToken), and the answer is the dashboard token.
//
// The texts are the app's own: nothing the server says is shown. No answer here changes the upload state
// (amendment 30 §5), and nothing is sent again by itself, because the first request may have used the code up.

import Foundation
import RingCore

/// The one-time code, as the server takes it: 8 characters of its alphabet, without the `-` it is shown with.
/// Never logged; as with a token, every way of printing it shows a placeholder.
public struct DashboardCode: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let value: String

    /// What the owner typed: spaces and `-` are dropped and small letters made capitals. Nil when that is not a
    /// code: another length, or a character codes never hold (`0 O 1 I`).
    public init?(typed text: String) {
        let characters = text.filter { !$0.isWhitespace && $0 != "-" }
        guard characters.utf8.count == 8, characters.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
        let code = characters.uppercased()
        guard code.allSatisfy("ABCDEFGHJKLMNPQRSTUVWXYZ23456789".contains) else { return nil }
        value = code
    }

    public var description: String { "DashboardCode(<redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// Why "Get access" gave no token.
public enum DashboardAccessFailure: Equatable, Sendable, CaseIterable {
    /// 409 `dashboard_not_granted`: no grant, expired, used, or a wrong code. The server does not say which.
    case notGranted
    /// No answer, or one that cannot be used: the code may be used up.
    case noUsableAnswer
    /// 401 or 403. The uploads learn it from their own requests.
    case connectionRefused
    /// 404: a server from before the request.
    case serverTooOld
    case busy
    case serverFault
    /// The token came and could not be kept.
    case notSaved

    static func of(_ error: ServerError) -> DashboardAccessFailure {
        switch (error.status, error.code) {
        case (409, "dashboard_not_granted"): return .notGranted
        case (401, _), (403, _): return .connectionRefused
        case (404, _): return .serverTooOld
        case (429, _), (503, _): return .busy
        case (500, _): return .serverFault
        default: return .noUsableAnswer
        }
    }

    public var canTryAgain: Bool { self != .connectionRefused && self != .serverTooOld }

    public var text: String {
        switch self {
        case .notGranted: return "The code is wrong, used or older than 10 minutes. Check it, or run the command again."
        case .noUsableAnswer: return "No usable answer from your server. The code may be used up: if it is refused now, run the command again."
        case .connectionRefused: return "Your server does not accept this phone's connection. See the Ring tab."
        case .serverTooOld: return "Your server needs an update before it can give dashboard access."
        case .busy: return "Your server is busy. Wait a few minutes."
        case .serverFault: return "Your server could not give access. Try the same code again."
        case .notSaved: return "Access could not be saved on this iPhone. Run the command again for a new code."
        }
    }
}

/// What one request for a token came to.
public enum DashboardGrant: Sendable {
    /// With the connection the request went over, which the token belongs to.
    case granted(DashboardToken, DashboardConnection)
    case noServer
    case failed(DashboardAccessFailure)
}

/// Where the dashboard token is kept, together with the connection it was issued over: it is given out for that one
/// only, and a token of any other is deleted. What adds or deletes runs one at a time. On the phone it is a Keychain
/// item only Face ID or the passcode opens (KeychainDashboardTokens); in the scripted fakes, memory.
public protocol DashboardTokenStore: Sendable {
    /// Whether this phone can keep a token: a passcode is set.
    func canStore() -> Bool
    /// Whether a token is kept for this connection. Never asks the owner, and changes nothing.
    func hasToken(for connection: DashboardConnection) throws -> Bool
    /// The token, once the owner has passed Face ID or typed the passcode; nil when none is kept for this connection.
    /// Throws when the owner was refused or cancelled.
    func read(for connection: DashboardConnection) async throws -> DashboardToken?
    /// Keeps `token` for `connection` in place of every other. Throws when the connection is no longer in force, which is
    /// asked in one order with `deleteOthers`: of a save and a new bundle, whichever comes second finds the other.
    func store(_ token: DashboardToken, for connection: DashboardConnection, while isInForce: () -> Bool) throws
    /// Deletes a token of any connection but this one, which is now in force. Never asks the owner.
    func deleteOthers(than connection: DashboardConnection) throws
}
