import Combine
import Foundation
import SwiftUI

@main
struct ScorpioApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    #endif
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var metsGameTheme = MetsGameTheme()

    private let shortcutCommandPoller = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(metsGameTheme)
                .tint(metsGameTheme.accent)
                .onAppear {
                    metsGameTheme.resumeForegroundUpdates()
                    FlamethrowerManager.shared.processPendingShortcutCommandsIfNeeded()
                }
                .onReceive(shortcutCommandPoller) { _ in
                    guard scenePhase == .active else { return }
                    FlamethrowerManager.shared.processPendingShortcutCommandsIfNeeded()
                }
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active {
                        metsGameTheme.resumeForegroundUpdates()
                        FlamethrowerManager.shared.processPendingShortcutCommandsIfNeeded()
                    } else {
                        metsGameTheme.pauseForegroundUpdates()
                    }
                }
        }
    }
}

@MainActor
final class MetsGameTheme: ObservableObject {
    @Published private(set) var isMetsGameToday = false

    var accent: Color {
        isMetsGameToday ? Self.metsInk : Color("AccentColor")
    }

    var action: Color {
        isMetsGameToday ? Self.metsOrange : Color("AccentColor")
    }

    var stopAction: Color {
        isMetsGameToday ? Self.metsOrange : .red
    }

    var metric: Color {
        isMetsGameToday ? Self.metsInk : .red
    }

    var buttonText: Color {
        isMetsGameToday ? Self.metsInk : .white
    }

    var gamedayBlue: Color {
        isMetsGameToday ? Self.metsBlue : Color("AccentColor")
    }

    var gamedayOrange: Color {
        isMetsGameToday ? Self.metsOrange : Color("AccentColor")
    }

    private static let metsInk = Color(red: 0, green: 27.0 / 255.0, blue: 68.0 / 255.0)
    private static let metsBlue = Color(red: 0, green: 45.0 / 255.0, blue: 114.0 / 255.0)
    private static let metsOrange = Color(red: 1, green: 89.0 / 255.0, blue: 16.0 / 255.0)

    private var currentDateKey = ""
    private var refreshTask: Task<Void, Never>?
    private var monitoringTask: Task<Void, Never>?

    func resumeForegroundUpdates() {
        refreshSchedule()

        guard monitoringTask == nil else { return }
        monitoringTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(900))
                guard !Task.isCancelled else { return }
                self?.refreshSchedule()
            }
        }
    }

    func pauseForegroundUpdates() {
        monitoringTask?.cancel()
        monitoringTask = nil
        refreshTask?.cancel()
        refreshTask = nil
    }

    private func refreshSchedule() {
        let dateKey = Self.metsScheduleDateKey()
        if currentDateKey != dateKey {
            currentDateKey = dateKey
            isMetsGameToday = false
        }

        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            guard let isScheduled = await MetsScheduleClient.isMetsGameScheduled(on: dateKey) else {
                return
            }
            guard !Task.isCancelled else { return }
            self?.isMetsGameToday = isScheduled
        }
    }

    private static func metsScheduleDateKey() -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York") ?? .current
        let components = calendar.dateComponents([.year, .month, .day], from: Date())
        return String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }
}

private enum MetsScheduleClient {
    private static let metsTeamID = 121

    static func isMetsGameScheduled(on date: String) async -> Bool? {
        var components = URLComponents(string: "https://statsapi.mlb.com/api/v1/schedule")
        components?.queryItems = [
            URLQueryItem(name: "sportId", value: "1"),
            URLQueryItem(name: "teamId", value: String(metsTeamID)),
            URLQueryItem(name: "date", value: date)
        ]

        guard let url = components?.url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 10

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
                return nil
            }

            let schedule = try JSONDecoder().decode(MLBSchedule.self, from: data)
            return schedule.dates
                .flatMap(\.games)
                .contains { game in
                    game.teams.home.team.id == metsTeamID || game.teams.away.team.id == metsTeamID
                }
        } catch {
            return nil
        }
    }

    private struct MLBSchedule: Decodable {
        let dates: [ScheduleDate]
    }

    private struct ScheduleDate: Decodable {
        let games: [Game]
    }

    private struct Game: Decodable {
        let teams: Teams
    }

    private struct Teams: Decodable {
        let away: TeamEntry
        let home: TeamEntry
    }

    private struct TeamEntry: Decodable {
        let team: Team
    }

    private struct Team: Decodable {
        let id: Int
    }
}
