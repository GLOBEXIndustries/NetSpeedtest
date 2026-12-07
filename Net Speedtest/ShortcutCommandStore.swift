import Foundation

struct ShortcutSettingsPatch: Codable {
    var batteryProtectionEnabled: Bool?
    var parallelDownloads: Int?
    var multipathServiceRawValue: String?
    var allowsConstrained: Bool?
    var allowsExpensive: Bool?
    var useBackgroundDownloader: Bool?

    var hasValues: Bool {
        batteryProtectionEnabled != nil ||
        parallelDownloads != nil ||
        multipathServiceRawValue != nil ||
        allowsConstrained != nil ||
        allowsExpensive != nil ||
        useBackgroundDownloader != nil
    }


}

struct ShortcutPendingCommand: Codable, Identifiable {
    enum Kind: String, Codable {
        case configure
        case startTest
        case stopTest
    }

    var id: UUID = UUID()
    var kind: Kind
    var createdAt: Date = Date()
    var urlString: String?
    var durationMinutes: Int?
    var settings: ShortcutSettingsPatch = .init()
}

struct ShortcutStatusSnapshot: Codable {
    var isRunning: Bool
    var currentURLString: String?
    var currentDownloadBps: Double
    var peakDownloadBps: Double
    var totalTransferredBytes: Int64
    var timeRemainingText: String
    var batteryProtectionEnabled: Bool
    var parallelDownloads: Int
    var networkSlicingServiceRawValue: String
    var multipathServiceRawValue: String
    var allowsConstrained: Bool
    var allowsExpensive: Bool
    var useBackgroundDownloader: Bool
    var recordedAt: Date?
    var isStale = false

    private enum CodingKeys: String, CodingKey {
        case isRunning
        case currentURLString
        case currentDownloadBps
        case peakDownloadBps
        case totalTransferredBytes
        case timeRemainingText
        case batteryProtectionEnabled
        case parallelDownloads
        case networkSlicingServiceRawValue
        case multipathServiceRawValue
        case allowsConstrained
        case allowsExpensive
        case useBackgroundDownloader
        case recordedAt
    }

    init(
        isRunning: Bool,
        currentURLString: String?,
        currentDownloadBps: Double,
        peakDownloadBps: Double,
        totalTransferredBytes: Int64,
        timeRemainingText: String,
        batteryProtectionEnabled: Bool,
        parallelDownloads: Int,
        networkSlicingServiceRawValue: String,
        multipathServiceRawValue: String,
        allowsConstrained: Bool,
        allowsExpensive: Bool,
        useBackgroundDownloader: Bool
    ) {
        self.isRunning = isRunning
        self.currentURLString = currentURLString
        self.currentDownloadBps = currentDownloadBps
        self.peakDownloadBps = peakDownloadBps
        self.totalTransferredBytes = totalTransferredBytes
        self.timeRemainingText = timeRemainingText
        self.batteryProtectionEnabled = batteryProtectionEnabled
        self.parallelDownloads = parallelDownloads
        self.networkSlicingServiceRawValue = networkSlicingServiceRawValue
        self.multipathServiceRawValue = multipathServiceRawValue
        self.allowsConstrained = allowsConstrained
        self.allowsExpensive = allowsExpensive
        self.useBackgroundDownloader = useBackgroundDownloader
        recordedAt = Date()
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        isRunning = try values.decode(Bool.self, forKey: .isRunning)
        currentURLString = try values.decodeIfPresent(String.self, forKey: .currentURLString)
        currentDownloadBps = try values.decode(Double.self, forKey: .currentDownloadBps)
        peakDownloadBps = try values.decodeIfPresent(Double.self, forKey: .peakDownloadBps) ?? 0
        totalTransferredBytes = try values.decode(Int64.self, forKey: .totalTransferredBytes)
        timeRemainingText = try values.decode(String.self, forKey: .timeRemainingText)
        batteryProtectionEnabled = try values.decode(Bool.self, forKey: .batteryProtectionEnabled)
        parallelDownloads = try values.decode(Int.self, forKey: .parallelDownloads)
        networkSlicingServiceRawValue = try values.decode(String.self, forKey: .networkSlicingServiceRawValue)
        multipathServiceRawValue = try values.decode(String.self, forKey: .multipathServiceRawValue)
        allowsConstrained = try values.decode(Bool.self, forKey: .allowsConstrained)
        allowsExpensive = try values.decode(Bool.self, forKey: .allowsExpensive)
        useBackgroundDownloader = try values.decode(Bool.self, forKey: .useBackgroundDownloader)
        recordedAt = try values.decodeIfPresent(Date.self, forKey: .recordedAt)
    }

    var summaryText: String {
        if isStale { return "The last test status is out of date. Open Net Speedtest for its current status." }
        let mode = useBackgroundDownloader ? "background" : "foreground"
        let runState = isRunning ? "Running" : "Stopped"
        let urlText = currentURLString ?? "No URL configured"
        return "\(runState). Download: \(ThroughputFormatting.bitsPerSecondText(currentDownloadBps)). Peak: \(ThroughputFormatting.bitsPerSecondText(peakDownloadBps)). Total transferred: \(ThroughputFormatting.gigabytesText(bytes: totalTransferredBytes)). Remaining time: \(timeRemainingText). URL: \(urlText). Mode: \(mode). Network slice: \(networkSlicingServiceRawValue). Parallel downloads: \(parallelDownloads)."
    }
}

enum ShortcutCommandStore {
    static let preferredSourceURLKey = "configuredSourceURL"
    static let lastUsedSourceURLKey = "lastUsedSourceURL"
    static let preferredDurationMinutesKey = "selectedTestDurationMinutes"
    static let urlHistoryKey = "downloadURLHistory"
    static let defaultDurationMinutes = 525_600_000
    static let maximumDurationMinutes = 525_600_000
    static let maximumURLHistoryCount = 12

    struct PreferredStartConfiguration {
        var urlString: String?
        var durationMinutes: Int
    }

    private static let commandLock = NSLock()
    private static let statusLock = NSLock()
    private static let statusClock = ContinuousClock()
    private static let statusLifetime: TimeInterval = 30
    private static var liveStatus: (snapshot: ShortcutStatusSnapshot, observedAt: ContinuousClock.Instant)?
    private static var lastStoredStatusAt: ContinuousClock.Instant?
    private static let pendingCommandsKey = "shortcutPendingCommands"
    private static let statusSnapshotKey = "shortcutStatusSnapshot"
    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    static func enqueue(_ command: ShortcutPendingCommand) throws {
        commandLock.lock()
        defer { commandLock.unlock() }
        var commands = loadPendingCommands()
        commands.append(command)
        let data = try encoder.encode(commands)
        UserDefaults.standard.set(data, forKey: pendingCommandsKey)
    }

    static func takePendingCommands() -> [ShortcutPendingCommand] {
        commandLock.lock()
        defer { commandLock.unlock() }
        let commands = loadPendingCommands()
        guard !commands.isEmpty else { return [] }
        UserDefaults.standard.removeObject(forKey: pendingCommandsKey)
        return commands
    }

    static func saveStatusSnapshot(_ snapshot: ShortcutStatusSnapshot, force: Bool = true) {
        statusLock.lock()
        defer { statusLock.unlock() }
        let instant = statusClock.now
        liveStatus = (snapshot, instant)
        if !force, let lastStoredStatusAt, lastStoredStatusAt.duration(to: instant) < .seconds(5) { return }
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: statusSnapshotKey)
        lastStoredStatusAt = instant
    }

    static func loadStatusSnapshot() -> ShortcutStatusSnapshot? {
        statusLock.lock()
        defer { statusLock.unlock() }
        if let liveStatus {
            var snapshot = liveStatus.snapshot
            snapshot.isStale = snapshot.isRunning && liveStatus.observedAt.duration(to: statusClock.now) >= .seconds(statusLifetime)
            return snapshot
        }
        guard let data = UserDefaults.standard.data(forKey: statusSnapshotKey) else { return nil }
        guard var snapshot = try? JSONDecoder().decode(ShortcutStatusSnapshot.self, from: data) else { return nil }
        let age = snapshot.recordedAt.map { Date().timeIntervalSince($0) }
        snapshot.isStale = snapshot.isRunning && !(age.map { (0..<statusLifetime).contains($0) } ?? false)
        return snapshot
    }

    static func loadPreferredStartConfiguration() -> PreferredStartConfiguration {
        let defaults = UserDefaults.standard
        let configuredURL = normalizedStoredURL(defaults.string(forKey: preferredSourceURLKey))
        let lastUsedURL = normalizedStoredURL(defaults.string(forKey: lastUsedSourceURLKey))
        let durationMinutes: Int

        if defaults.object(forKey: preferredDurationMinutesKey) != nil {
            durationMinutes = min(maximumDurationMinutes, max(1, defaults.integer(forKey: preferredDurationMinutesKey)))
        } else {
            durationMinutes = defaultDurationMinutes
        }

        return PreferredStartConfiguration(
            urlString: configuredURL ?? lastUsedURL,
            durationMinutes: durationMinutes
        )
    }

    static func loadURLHistory() -> [String] {
        let defaults = UserDefaults.standard
        guard let storedHistory = defaults.array(forKey: urlHistoryKey) as? [String] else {
            return []
        }

        var normalizedHistory: [String] = []
        var seenURLs = Set<String>()

        for candidate in storedHistory {
            guard let normalized = normalizedStoredURL(candidate) else { continue }
            guard seenURLs.insert(normalized).inserted else { continue }
            normalizedHistory.append(normalized)
        }

        if normalizedHistory != storedHistory {
            if normalizedHistory.isEmpty {
                defaults.removeObject(forKey: urlHistoryKey)
            } else {
                defaults.set(normalizedHistory, forKey: urlHistoryKey)
            }
        }

        return normalizedHistory
    }

    static func recordStartedURL(_ urlString: String) {
        guard let normalized = normalizedStoredURL(urlString) else { return }

        UserDefaults.standard.set(normalized, forKey: lastUsedSourceURLKey)
        saveURLToHistory(normalized)
    }

    static func saveURLToHistory(_ urlString: String) {
        guard let normalized = normalizedStoredURL(urlString) else { return }

        var history = loadURLHistory().filter { $0 != normalized }
        history.insert(normalized, at: 0)

        if history.count > maximumURLHistoryCount {
            history.removeLast(history.count - maximumURLHistoryCount)
        }

        UserDefaults.standard.set(history, forKey: urlHistoryKey)
    }

    static func removeURLFromHistory(_ urlString: String) {
        guard let normalized = normalizedStoredURL(urlString) else { return }

        let filteredHistory = loadURLHistory().filter { $0 != normalized }
        if filteredHistory.isEmpty {
            UserDefaults.standard.removeObject(forKey: urlHistoryKey)
        } else {
            UserDefaults.standard.set(filteredHistory, forKey: urlHistoryKey)
        }
    }

    static func clearURLHistory() {
        UserDefaults.standard.removeObject(forKey: urlHistoryKey)
    }

    static func normalizedURL(from rawValue: String) -> URL? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              url.host?.isEmpty == false else {
            return nil
        }

        return url
    }

    private static func loadPendingCommands() -> [ShortcutPendingCommand] {
        guard let data = UserDefaults.standard.data(forKey: pendingCommandsKey),
              let commands = try? decoder.decode([ShortcutPendingCommand].self, from: data) else {
            return []
        }

        return commands.sorted { $0.createdAt < $1.createdAt }
    }

    private static func sanitizedStoredText(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func normalizedStoredURL(_ value: String?) -> String? {
        guard let candidate = sanitizedStoredText(value),
              let normalizedURL = normalizedURL(from: candidate) else {
            return nil
        }

        return normalizedURL.absoluteString
    }
}
