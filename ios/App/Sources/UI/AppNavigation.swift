// Where the app is: the tab shown, what each tab has pushed, the night the Sleep tab shows and the week Trends
// shows. Platform independent; RootView binds its tabs and stacks to it.

import Foundation

/// A metric screen: one metric, up to a day.
public struct MetricRoute: Hashable, Sendable {
    public let id: MetricID
    public let end: DashboardDay

    /// Nil for an id the facade would not take.
    public init?(_ id: String, end: DashboardDay) {
        guard let id = MetricID(id) else { return nil }
        (self.id, self.end) = (id, end)
    }
}

/// The Sleep tab's night: a day and one of its sessions (nil: the main one).
public struct NightChoice: Hashable, Sendable {
    public var day = DashboardDay.latest
    public var session: Int?

    public init(day: DashboardDay = .latest, session: Int? = nil) { (self.day, self.session) = (day, session) }

    public var path: DashboardPath { .night(day, session: session) }
}

/// A tap on the dashboard that leads elsewhere.
public enum DashboardLink: Hashable, Sendable {
    case metric(MetricRoute)
    /// The Sleep tab on this day's night.
    case night(DashboardDay)
    /// The Trends tab on the week to this day.
    case week(DashboardDay)
}

public struct AppNavigation: Equatable, Sendable {
    public enum Pane: Hashable, Sendable { case today, sleep, trends, ring }
    /// What the Ring tab pushes over its status page: the Server screen, the pairing wizard, the live screens (LIVE-1)
    /// and, over Motion, "Record gestures" (GEST-1).
    public enum RingPage: Hashable, Sendable { case server, setup, liveHeartRate, motion, recordGestures }

    public var pane = Pane.today
    public var ringPath: [RingPage] = []
    /// The metric screens each dashboard tab has pushed.
    public var todayPath: [MetricRoute] = []
    public var sleepPath: [MetricRoute] = []
    public var trendsPath: [MetricRoute] = []
    public var night = NightChoice()
    /// The last day of the week Trends shows.
    public var weekEnd = DashboardDay.latest

    public init() {}

    /// The Server screen: a bundle was opened, or Today says that this phone has no server.
    public mutating func showServer() {
        pane = .ring
        ringPath = [.server]
    }

    /// The sync strip was tapped: the Ring tab's status page has the reason; with no ring, its wizard pairs one.
    public mutating func follow(_ strip: SyncStrip.Kind) {
        pane = .ring
        ringPath = strip == .pair ? [.setup] : []
    }

    /// A metric opens over the dashboard tab it was tapped on; a night or a week opens its own tab at its root.
    public mutating func go(_ link: DashboardLink) {
        switch link {
        case .metric(let route):
            switch pane {
            case .today: todayPath.append(route)
            case .sleep: sleepPath.append(route)
            case .trends: trendsPath.append(route)
            case .ring: break
            }
        case .night(let day):
            (pane, night, sleepPath) = (.sleep, NightChoice(day: day), [])
        case .week(let day):
            (pane, weekEnd, trendsPath) = (.trends, day, [])
        }
    }
}
