// What only the text of the Sleep, Trends and metric views can show here (they compile on the Mac alone): plain text
// only, the body hidden unless the app is in front, every screen loading through the dashboard's lock, and the tabs
// wired to the navigation model.

import Foundation
import XCTest

final class DetailViewSourceTests: XCTestCase {
    private static let views = ["SleepView.swift", "TrendsView.swift", "MetricView.swift", "DetailViewParts.swift", "Theme.swift", "Components.swift"]

    private func source(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/UI/" + name)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { throw XCTSkip("\(name) is not readable here") }
        return text.split(whereSeparator: \.isNewline).filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The server's strings are never a format, markup or a link; titles given as a string are the app's own words.
    func testTheViewsDrawPlainTextOnly() throws {
        for name in Self.views {
            let view = try source(name)
            XCTAssertTrue(view.hasPrefix("#if canImport(SwiftUI) && canImport(UIKit) && canImport(Charts)"), name)
            for hit in view.matches(of: try Regex(#"\bText\((?!verbatim:)"#)) { XCTFail("\(name): a Text that is not verbatim: \(view[hit.range.lowerBound...].prefix(40))") }
            for banned in ["AttributedString", "LocalizedStringKey", "Link(", "markdown", "openURL", "TextField", "UserDefaults", "FileManager",
                           "write(to", "AppStorage", "SceneStorage"] {
                XCTAssertFalse(view.contains(banned), "\(name): \(banned)")
            }
            for hit in view.matches(of: try Regex(#"\b(?:Button|Label|Picker|navigationTitle|accessibilityHint)\((?!"|Text\(verbatim:)[^)]"#)) {
                XCTFail("\(name): a title that is not a literal: \(view[hit.range.lowerBound...].prefix(40))")
            }
        }
    }

    /// The body of every path is behind one section, which hides it unless the app is in front; each screen redacts.
    func testTheBodiesAreHiddenUnlessTheAppIsInFront() throws {
        let parts = try source("DetailViewParts.swift")
        XCTAssertTrue(parts.contains("if face.body != nil { VStack(alignment: .leading, spacing: 16) { content } .privacySensitive() .opacity(scenePhase == .active ? 1 : 0)"))
        for name in ["SleepView.swift", "TrendsView.swift", "MetricView.swift"] {
            let view = try source(name)
            XCTAssertTrue(view.contains(".redacted(reason: scenePhase == .active ? [] : .privacy)"), name)
            XCTAssertTrue(view.contains("@StateObject private var redraw: Redraw"), name)
            XCTAssertTrue(view.contains(".task(id: DetailVisit(paths: paths, visit: dashboard.visits)) { await dashboard.show(paths) }"), name)
            XCTAssertTrue(view.contains(".refreshable { await dashboard.show(paths) }"), name)
            XCTAssertTrue(view.contains("dashboard.perform($0, paths: paths, connect: connect)"), name)
            // Whatever the server sent is drawn inside a DetailSection only.
            let sections = view.components(separatedBy: "DetailSection(face:").count - 1
            XCTAssertEqual(sections, name == "TrendsView.swift" ? 2 : 1, name)
            XCTAssertFalse(view.contains(".privacySensitive()"), "\(name): hidden by DetailSection, not here")
        }
        XCTAssertTrue(try source("TrendsView.swift").contains("if !weekFace.isAccess { DetailSection(face: listFace"), "one lock card on Trends")
    }

    func testTheChartsUseIOS17APIsOnly() throws {
        let all = try Self.views.map(source).joined(separator: " ")
        XCTAssertEqual(all.components(separatedBy: ".chartXSelection(value: $selected)").count - 1, 4, "the night's lane, its lines, the schedule, the metric")
        for newer in ["chartScrollableAxes", "chartGesture", "LinePlot", "AreaPlot", "SectorMark", "chartXSelection(range:", "onScrollGeometryChange",
                      "containerRelativeFrame", "@Observable", "@Entry", "MeshGradient", ".mix(with", "Tab(", ".wiggle", ".breathe",
                      "symbolEffect(.rotate"] {
            XCTAssertFalse(all.contains(newer), newer)
        }
    }

    /// One stage palette, Theme's, for Today's bar and Sleep's lane; colours from hexes only in Theme.swift; no UIColor
    /// in the tokens (not Sendable in the iOS 17 SDK).
    func testTheThemeIsTheOnlyPalette() throws {
        XCTAssertTrue(try source("TodayView.swift").contains("Rectangle().fill(part.stage.color)"))
        XCTAssertTrue(try source("SleepView.swift").contains(".foregroundStyle(span.stage.color)"))
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/UI")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".swift") }
        XCTAssertTrue(names.contains("Theme.swift"))
        for name in names where name != "Theme.swift" {
            let text = try source(name)
            XCTAssertFalse(text.contains("Color(hex:"), name)
            XCTAssertFalse(text.contains("func color(_ stage"), name)
        }
        for name in ["Theme.swift", "Components.swift"] { XCTAssertFalse(try source(name).contains("UIColor"), name) }
        // v1 is dark only: the whole window, once.
        let app = try source("OuraRingApp.swift")
        XCTAssertEqual(app.components(separatedBy: ".preferredColorScheme(").count - 1, 1)
        XCTAssertTrue(app.contains("WindowGroup { Group { if let screens {"), "the window's content is one group")
        // On that group, after its closing braces, with any other modifiers (no nested parentheses) before it; never
        // past the App's struct.
        XCTAssertNotNil(app.firstMatch(of: try Regex(#"WindowGroup \{ Group \{ if let screens \{(?:(?!struct ).)*\} \}(?: \.\w+\([^()]*\))* \.preferredColorScheme\(\.dark\)"#)),
                     "set on that group")
    }

    /// Four tabs, the tab bar in the theme's colours, and the Ring tab's one menu.
    func testTheTabBarAndTheRingTab() throws {
        let app = try source("OuraRingApp.swift")
        for expected in [
            ".tabItem { Label(\"Sleep\", systemImage: \"moon\") }", ".tabItem { Label(\"Ring\", systemImage: \"circle.circle\") }",
            "} .tint(Theme.Palette.accent) .onOpenURL",
            "toolbarBackground(Theme.Palette.bg0, for: .tabBar).toolbarBackground(.visible, for: .tabBar)",
            "Menu { Button(\"Server\") { open(.server) } Button(\"Ring setup\") { open(.setup) } Button(\"Send sync log\")",
            ".navigationTitle(\"Ring\")", "case .server: ServerView(model: screens.server)",
            "if action == .openServer { return open(.server) }",
            // P4's key hidden unless the app is in front (ios-app-security-5); leaving the wizard cancels a waiting run.
            "Text(scenePhase == .active ? groups.joined(separator: \" \") : \"Hidden while the app is not in front.\") "
                + ".font(.title3.monospaced()) .textSelection(.disabled) .privacySensitive()",
            ".detailPage() .onDisappear { model.leave() }",
        ] { XCTAssertTrue(app.contains(expected), expected) }
        XCTAssertEqual(app.components(separatedBy: ".tabItem {").count - 1, 4)
        XCTAssertEqual(app.components(separatedBy: ".tabBarTheme() .tabItem {").count - 1, 4, "each tab sets the bar")
        XCTAssertFalse(app.contains("Pane.status"))
    }

    func testTheTabsAreWired() throws {
        let app = try source("OuraRingApp.swift"), today = try source("TodayView.swift")
        for expected in [
            "NavigationStack(path: $navigation.todayPath) { TodayView(screen: screens.today,",
            "go: { navigation.go($0) }, live: screens.live) .navigationDestination(for: MetricRoute.self) { metric($0) }",
            "NavigationStack(path: $navigation.sleepPath) { SleepView(dashboard: dashboard, choice: $navigation.night,",
            ".tag(AppNavigation.Pane.sleep)",
            "NavigationStack(path: $navigation.trendsPath) { TrendsView(dashboard: dashboard, weekEnd: $navigation.weekEnd,",
            ".tag(AppNavigation.Pane.trends)",
            "MetricView(route: route, dashboard: dashboard, live: screens.live, connect: { navigation.showServer() })",
            "private var dashboard: DashboardModel { screens.today.dashboard }",
        ] { XCTAssertTrue(app.contains(expected), expected) }
        XCTAssertEqual(app.components(separatedBy: ".navigationDestination(for: MetricRoute.self) { metric($0) }").count - 1, 3)
        for expected in ["Button { go(.night(page.day)) } label: { NightCard(night: night) }", "if let link = tile.link(day) { Button { go(link) } label: { TileView(tile: tile) }",
                         "if let link = alert.link(day) { Button { go(link) } label: { AlertRow(alert: alert) }",
                         "if let link = week.link { Button { go(link) } label: { WeekCard(week: week) }"] {
            XCTAssertTrue(today.contains(expected), expected)
        }
    }
}
