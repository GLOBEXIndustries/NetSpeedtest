//
//  ContentView.swift
//  Scorpio's Flamethrower
//
//  Created by Ian McHale on 2/20/26.
//

import SwiftUI
import Charts
#if canImport(UIKit)
import UIKit
#endif

struct ContentView: View {
    @AppStorage(ShortcutCommandStore.lastUsedSourceURLKey) private var lastUsedSourceURL: String = ""
    @AppStorage(ShortcutCommandStore.preferredSourceURLKey) private var configuredSourceURL: String = ""
    @AppStorage(ShortcutCommandStore.preferredDurationMinutesKey) private var selectedDuration: Int = ShortcutCommandStore.defaultDurationMinutes
    @ObservedObject private var manager = FlamethrowerManager.shared
    @StateObject private var throughputViewModel = ThroughputViewModel()
    @EnvironmentObject private var theme: MetsGameTheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var urlInput: String = ""
    @State private var urlHistory: [String] = ShortcutCommandStore.loadURLHistory()
    @State private var showInvalidURLAlert = false

    let durations = [1, 2, 5, 10, 15, 30, 45, 60, 120, 525600000]

    private var normalizedURL: URL? {
        manager.normalizedTestURL(from: urlInput)
    }

    private var showsInsecureWarning: Bool {
        urlInput.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("http://")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(header:
                            HStack {
                        Text(manager.isRunning ? "TEST RUNNING" : "CONFIGURATION")

                        Spacer()

                        if showsInsecureWarning {
                            Text("⚠ Insecure Protocol")
                                .font(.system(size: 10))
                                .bold()
                                .foregroundColor(.red)
                                .textCase(.none)
                        }
                    }
                    ) {
                        HStack {
                            Image(systemName: "globe")
                                .foregroundColor(showsInsecureWarning ? .red : theme.accent)

                            #if os(iOS)
                            TextField("Source Data URL", text: $urlInput)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .disableAutocorrection(true)
                            #else
                            TextField("Source Data URL", text: $urlInput)
                            #endif
                        }

                        Menu {
                            ForEach(durations, id: \.self) { mins in
                                Button {
                                    selectedDuration = mins
                                } label: {
                                    if selectedDuration == mins {
                                        Label(durationTitle(for: mins), systemImage: "checkmark")
                                    } else {
                                        Text(durationTitle(for: mins))
                                    }
                                }
                            }
                        } label: {
                            HStack {
                                Text("Test Time")
                                    .foregroundStyle(.primary)
                                Spacer()
                                Text(durationTitle(for: selectedDuration))
                                    .foregroundStyle(theme.accent)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(theme.accent)
                            }
                        }
                    }
                    .disabled(manager.isRunning)
                    .opacity(manager.isRunning ? 0.6 : 1.0)

                    Section("Test Setup") {
                        NavigationLink("Test Profiles") {
                            TestProfileLibraryView { profile in
                                selectedDuration = profile.durationMinutes
                                manager.apply(profile)
                            }
                        }

                        NavigationLink("Endpoint Inspector") {
                            EndpointInspectorView(url: normalizedURL)
                        }
                    }
                    .disabled(manager.isRunning)
                    .opacity(manager.isRunning ? 0.6 : 1.0)

                    if !urlHistory.isEmpty {
                        Section {
                            ForEach(urlHistory, id: \.self) { historyURL in
                                Button {
                                    selectHistoryURL(historyURL)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "clock.arrow.circlepath")
                                            .foregroundColor(theme.accent)

                                        Text(historyURL)
                                            .foregroundStyle(.primary)
                                            .multilineTextAlignment(.leading)
                                            .lineLimit(2)

                                        Spacer(minLength: 0)
                                    }
                                }
                            }
                            .onDelete(perform: deleteHistoryItems)
                        } header: {
                            HStack {
                                Text("Recent URLs")
                                Spacer()
                                Button("Clear") {
                                    clearURLHistory()
                                }
                                .font(.footnote)
                            }
                        } footer: {
                            Text("Tap a saved URL to reuse it. Swipe to delete individual entries.")
                        }
                        .disabled(manager.isRunning)
                        .opacity(manager.isRunning ? 0.6 : 1.0)
                    }

                    Section(header: Text("Metrics")) {
                        HStack {
                            Text("Download")
                            Spacer()
                            Text(throughputViewModel.downloadText)
                                .foregroundColor(theme.accent).bold().monospacedDigit()
                        }
                        HStack {
                            Text("Peak Throughput")
                            Spacer()
                            Text(throughputViewModel.peakDownloadText)
                                .foregroundColor(theme.accent).bold().monospacedDigit()
                        }
                        if throughputViewModel.isWarmingUp {
                            HStack {
                                Text("Status")
                                Spacer()
                                Text("Measuring...")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                        HStack {
                            Text("Total Data Transferred")
                            Spacer()
                            Text(throughputViewModel.totalTransferredText)
                                .foregroundColor(theme.metric).bold().monospacedDigit()
                        }
                        HStack {
                            Text("Time Remaining")
                            Spacer()
                            Text(throughputViewModel.timeRemainingText)
                                .monospacedDigit().bold()
                        }
                    }

                    if manager.isRunning {
                        Section("Network Quality") {
                            HStack {
                                Text("Endpoint RTT")
                                Spacer()
                                Text(qualityMillisecondsText(throughputViewModel.quality.latestRTTMilliseconds))
                                    .monospacedDigit()
                            }
                            HStack {
                                Text("Jitter")
                                Spacer()
                                Text(qualityMillisecondsText(throughputViewModel.quality.jitterMilliseconds))
                                    .monospacedDigit()
                            }
                            HStack {
                                Text("Estimated Probe Loss")
                                Spacer()
                                Text(qualityPercentText(throughputViewModel.quality.probeFailureRate))
                                    .monospacedDigit()
                            }
                        }
                    }

                    Section {
                        Button(action: {
                            if manager.isRunning {
                                manager.extinguish()
                            } else if let url = normalizedURL {
                                #if canImport(UIKit)
                                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                                #endif
                                configuredSourceURL = url.absoluteString
                                manager.ignite(url: url, durationMinutes: selectedDuration)
                                reloadURLHistory()
                            } else {
                                showInvalidURLAlert = true
                            }
                        }) {
                            Text(manager.isRunning ? "STOP" : "START")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .frame(height: 50)
                                .background(manager.isRunning ? theme.stopAction : theme.action)
                                .foregroundColor(theme.buttonText)
                                .cornerRadius(12)
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.clear)
                    }

                    Section(header: Text("30 Second Throughput")) {
                        VStack(alignment: .leading, spacing: 10) {
                            Chart {
                                ForEach(throughputViewModel.graphPoints) { point in
                                    AreaMark(
                                        x: .value("Time", point.timestamp),
                                        y: .value("Throughput", point.bitsPerSecond)
                                    )
                                    .interpolationMethod(.catmullRom)
                                    .foregroundStyle(
                                        LinearGradient(
                                            colors: [
                                                theme.accent.opacity(0.35),
                                                theme.accent.opacity(0.05),
                                            ],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        )
                                    )

                                    LineMark(
                                        x: .value("Time", point.timestamp),
                                        y: .value("Throughput", point.bitsPerSecond)
                                    )
                                    .interpolationMethod(.catmullRom)
                                    .foregroundStyle(theme.accent)
                                    .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                                }
                            }
                            .chartXAxis {
                                AxisMarks(values: .automatic(desiredCount: 4)) { value in
                                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                                        .foregroundStyle(.secondary.opacity(0.2))
                                    AxisTick(stroke: StrokeStyle(lineWidth: 0.5))
                                        .foregroundStyle(.secondary.opacity(0.35))
                                    AxisValueLabel {
                                        if let date = value.as(Date.self) {
                                            Text(relativeChartLabel(for: date))
                                        }
                                    }
                                }
                            }
                            .chartYAxis {
                                AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                                        .foregroundStyle(.secondary.opacity(0.2))
                                    AxisValueLabel {
                                        if let bps = value.as(Double.self) {
                                            Text(ThroughputFormatting.compactBitsPerSecondText(bps))
                                        }
                                    }
                                }
                            }
                            .frame(height: 160)

                            HStack {
                                Text("Window")
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("Last 30 seconds")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            .font(.footnote)
                        }
                    }

                    Section {
                        HStack {
                            Spacer()
                            Image("globex")
                                .resizable()
                                .scaledToFit()
                                .frame(height: 100)
                                .opacity(0.8)
                            Spacer()
                        }
                    }
                    .listRowBackground(Color.clear)

                    if !manager.isRunning && !urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && normalizedURL == nil {
                        Section {
                            Text("Enter a valid `http://` or `https://` URL, or just a hostname and path.")
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                    }
                }
                .navigationTitle("Extended Network Speedtest")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        VStack(spacing: 0) {
                            Text("Extended Network Speedtest")
                                .font(.system(size: 16, weight: .bold, design: .monospaced))
                            Text("Net Speedtest")
                                .font(.system(size: 8))
                                .foregroundColor(theme.accent)
                        }
                    }

                    ToolbarItem(placement: .navigationBarTrailing) {
                        HStack(spacing: 16) {
                            NavigationLink(destination: MeasurementHistoryView()) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .foregroundColor(theme.accent)
                            }
                            NavigationLink(destination: SettingsView2()) {
                                Image(systemName: "gearshape.fill")
                                    .foregroundColor(theme.accent)
                            }
                        }
                    }
                }
                #else
                .toolbar {
                    ToolbarItem(placement: .automatic) {
                        NavigationLink(destination: MeasurementHistoryView()) {
                            Label("History", systemImage: "clock.arrow.circlepath")
                                .foregroundColor(theme.accent)
                        }
                    }
                    ToolbarItem(placement: .automatic) {
                        NavigationLink(destination: SettingsView2()) {
                            Label("Settings", systemImage: "gearshape.fill")
                                .foregroundColor(theme.accent)
                        }
                    }
                }
                #endif
                .alert("Invalid URL", isPresented: $showInvalidURLAlert) {
                    Button("OK", role: .cancel) { }
                } message: {
                    Text("Enter a valid `http://` or `https://` URL, or a hostname that can be expanded into one.")
                }
                .onAppear {
                    manager.setupHardwareMonitoring()
                    reloadURLHistory()
                    if urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        urlInput = configuredSourceURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? lastUsedSourceURL
                            : configuredSourceURL
                    }
                    throughputViewModel.setForegroundActive(scenePhase == .active)
                }
                .onChange(of: urlInput) { _, newValue in
                    configuredSourceURL = newValue
                }
                .onChange(of: manager.isRunning) { _, isRunning in
                    if isRunning {
                        reloadURLHistory()
                    }
                }
                .onChange(of: scenePhase) { _, newPhase in
                    throughputViewModel.setForegroundActive(newPhase == .active)
                    if newPhase == .active {
                        reloadURLHistory()
                    }
                }
                .gamedayStripeBackground()
        }
    }

    private func relativeChartLabel(for date: Date) -> String {
        let secondsAgo = max(0, Int(Date().timeIntervalSince(date).rounded()))

        if secondsAgo <= 2 {
            return "Now"
        }

        return "-\(secondsAgo)s"
    }

    private func durationTitle(for minutes: Int) -> String {
        if minutes < 60 {
            return "\(minutes) Minutes"
        }
        if minutes == 60 {
            return "1 Hour"
        }
        if minutes == 525600000 {
            return "1000 Years"
        }
        return "\(minutes / 60) Hours"
    }

    private func qualityMillisecondsText(_ value: Double?) -> String {
        guard let value else { return "Measuring..." }
        return String(format: "%.1f ms", value)
    }

    private func qualityPercentText(_ value: Double) -> String {
        String(format: "%.1f%%", value * 100)
    }

    private func selectHistoryURL(_ urlString: String) {
        urlInput = urlString
        configuredSourceURL = urlString
    }

    private func clearURLHistory() {
        ShortcutCommandStore.clearURLHistory()
        reloadURLHistory()
    }

    private func deleteHistoryItems(at offsets: IndexSet) {
        for index in offsets {
            guard urlHistory.indices.contains(index) else { continue }
            ShortcutCommandStore.removeURLFromHistory(urlHistory[index])
        }

        reloadURLHistory()
    }

    private func reloadURLHistory() {
        urlHistory = ShortcutCommandStore.loadURLHistory()
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
            .environmentObject(MetsGameTheme())
    }
}
