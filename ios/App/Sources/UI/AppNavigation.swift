// Where the app is: the tab shown, and what is pushed on Status. Platform independent; RootView binds its tabs and
// the Status stack to it.

import Foundation

public struct AppNavigation: Equatable, Sendable {
    public enum Pane: Hashable, Sendable { case today, status, ring }
    /// What the Status tab pushes.
    public enum StatusPage: Hashable, Sendable { case server }

    public var pane = Pane.today
    public var statusPath: [StatusPage] = []

    public init() {}

    /// The Server screen: a bundle was opened, or Today says that this phone has no server.
    public mutating func showServer() {
        pane = .status
        statusPath = [.server]
    }

    /// The sync strip was tapped: the Status screen has the reason, the Ring screen pairs.
    public mutating func follow(_ strip: SyncStrip.Kind) {
        if strip == .pair { return pane = .ring }
        pane = .status
        statusPath = []
    }
}
