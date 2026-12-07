import AppIntents
import Foundation

private enum StartNetSpeedtestIntentError: LocalizedError {
    case missingConfiguredURL

    var errorDescription: String? {
        switch self {
        case .missingConfiguredURL:
            return "Set a source URL in Net Speedtest first, or provide one in this shortcut action."
        }
    }
}

enum ShortcutMultipathOption: String, AppEnum {
    case none
    case handover
    case interactive

    init?(rawValue: String) {
        guard let option = FlamethrowerManager.MultipathOption(rawValue: rawValue) else { return nil }
        switch option {
        case .none: self = .none
        case .handover: self = .handover
        case .interactive: self = .interactive
        }
    }

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Multipath Service")
    static let caseDisplayRepresentations: [ShortcutMultipathOption: DisplayRepresentation] = [
        .none: "None",
        .handover: "Handover",
        .interactive: "Interactive",
    ]
}

struct StartNetSpeedtestIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Net Speedtest"
    static let description = IntentDescription("Starts a network stress test using Net Speedtest's saved settings. URL and duration only override those saved values when you provide them here.")
    static let openAppWhenRun = true

    @Parameter(title: "Source Data URL")
    var url: String?

    @Parameter(title: "Duration (Minutes)")
    var durationMinutes: Int?

    static var parameterSummary: some ParameterSummary {
        Summary("Start Net Speedtest")
    }

    func perform() async throws -> some IntentResult {
        let preferredStartConfiguration = ShortcutCommandStore.loadPreferredStartConfiguration()
        let overrideURL = url?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedURLString: String?

        if let overrideURL, !overrideURL.isEmpty {
            guard let normalizedURL = ShortcutCommandStore.normalizedURL(from: overrideURL) else {
                throw $url.needsValueError("Enter a valid http or https URL.")
            }

            normalizedURLString = normalizedURL.absoluteString
        } else {
            normalizedURLString = preferredStartConfiguration.urlString
        }

        guard normalizedURLString != nil else {
            throw StartNetSpeedtestIntentError.missingConfiguredURL
        }

        let command = ShortcutPendingCommand(
            kind: .startTest,
            urlString: normalizedURLString,
            durationMinutes: durationMinutes.map { min(ShortcutCommandStore.maximumDurationMinutes, max(1, $0)) }
        )

        try ShortcutCommandStore.enqueue(command)
        await MainActor.run { FlamethrowerManager.shared.processPendingShortcutCommandsIfNeeded() }

        return .result()
    }
}

struct StopNetSpeedtestIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Net Speedtest"
    static let description = IntentDescription("Stops the currently running network test.")
    static let openAppWhenRun = false

    static var parameterSummary: some ParameterSummary {
        Summary("Stop the current test")
    }

    func perform() async throws -> some IntentResult {
        try ShortcutCommandStore.enqueue(ShortcutPendingCommand(kind: .stopTest))
        await MainActor.run { FlamethrowerManager.shared.processPendingShortcutCommandsIfNeeded() }

        return .result()
    }
}

struct ConfigureNetSpeedtestIntent: AppIntent {
    static let title: LocalizedStringResource = "Configure Net Speedtest"
    static let description = IntentDescription("Updates Net Speedtest settings without starting a test.")
    static let openAppWhenRun = false

    @Parameter(title: "Battery Protection")
    var batteryProtectionEnabled: Bool?

    @Parameter(title: "Parallel Downloads")
    var parallelDownloads: Int?

    @Parameter(title: "Multipath Service")
    var multipathService: ShortcutMultipathOption?

    @Parameter(title: "Allow Constrained Networks")
    var allowsConstrained: Bool?

    @Parameter(title: "Allow Expensive Networks")
    var allowsExpensive: Bool?

    @Parameter(title: "Use Background Downloader")
    var useBackgroundDownloader: Bool?

    static var parameterSummary: some ParameterSummary {
        Summary("Configure Net Speedtest settings")
    }

    func perform() async throws -> some IntentResult {
        let patch = ShortcutSettingsPatch(
            batteryProtectionEnabled: batteryProtectionEnabled,
            parallelDownloads: parallelDownloads.map { max(1, min(24, $0)) },
            multipathServiceRawValue: multipathService?.rawValue,
            allowsConstrained: allowsConstrained,
            allowsExpensive: allowsExpensive,
            useBackgroundDownloader: useBackgroundDownloader
        )

        guard patch.hasValues else {
            return .result()
        }

        let command = ShortcutPendingCommand(
            kind: .configure,
            settings: patch
        )

        try ShortcutCommandStore.enqueue(command)
        await MainActor.run { FlamethrowerManager.shared.processPendingShortcutCommandsIfNeeded() }

        return .result()
    }
}

struct GetNetSpeedtestStatusIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Net Speedtest Status"
    static let description = IntentDescription("Returns the latest known test status and configuration summary.")

    static var parameterSummary: some ParameterSummary {
        Summary("Get the current test status")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let summary: String
        if let snapshot = ShortcutCommandStore.loadStatusSnapshot() {
            summary = snapshot.summaryText
        } else {
            summary = "Net Speedtest has not published status yet. Open the app once, or run a shortcut that starts or configures it."
        }

        return .result(value: summary)
    }
}

struct NetSpeedtestShortcutsProvider: AppShortcutsProvider {
    static let shortcutTileColor: ShortcutTileColor = .teal

    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartNetSpeedtestIntent(),
            phrases: [
                "Start Net Speedtest in \(.applicationName)",
                "Run a network stress test in \(.applicationName)",
            ],
            shortTitle: "Start Test",
            systemImageName: "bolt.fill"
        )
        AppShortcut(
            intent: StopNetSpeedtestIntent(),
            phrases: [
                "Stop Net Speedtest in \(.applicationName)",
                "Stop the network test in \(.applicationName)",
            ],
            shortTitle: "Stop Test",
            systemImageName: "stop.fill"
        )
        AppShortcut(
            intent: ConfigureNetSpeedtestIntent(),
            phrases: [
                "Configure Net Speedtest in \(.applicationName)",
                "Change Net Speedtest settings in \(.applicationName)",
            ],
            shortTitle: "Configure",
            systemImageName: "gearshape.fill"
        )
        AppShortcut(
            intent: GetNetSpeedtestStatusIntent(),
            phrases: [
                "Get Net Speedtest status in \(.applicationName)",
                "Check Net Speedtest status in \(.applicationName)",
            ],
            shortTitle: "Get Status",
            systemImageName: "chart.xyaxis.line"
        )
    }
}
