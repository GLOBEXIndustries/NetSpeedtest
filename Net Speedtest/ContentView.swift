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
    @ObservedObject private var resultStore = MeasurementSessionStore.shared
    @StateObject private var throughputViewModel = ThroughputViewModel()
    @EnvironmentObject private var theme: AppTheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var urlInput: String = ""
    @State private var urlHistory: [String] = ShortcutCommandStore.loadURLHistory()
    @State private var showInvalidURLAlert = false
    @State private var navigationPath = NavigationPath()

    let durations = [1, 2, 5, 10, 15, 30, 45, 60, 120, 525600000]

    private var normalizedURL: URL? {
        manager.normalizedTestURL(from: urlInput)
    }

    private var showsInsecureWarning: Bool {
        urlInput.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("http://")
    }

    var body: some View {
        NavigationStack(path: $navigationPath) {
            Form {
                HistorySaveErrorView()
                Section(header:
                            HStack {
                        Text(manager.isRunning ? "TEST RUNNING" : "TEST SETUP")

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
                        if FlamethrowerManager.uploadTestsEnabled {
                            if dynamicTypeSize.isAccessibilitySize {
                                testDirectionPicker
                                    .pickerStyle(.menu)
                            } else {
                                testDirectionPicker
                                    .pickerStyle(.segmented)
                            }
                        }
                        HStack {
                            Image(systemName: "globe")
                                .foregroundColor(showsInsecureWarning ? .red : theme.accent)

                            #if os(iOS)
                            TextField(manager.testDirection == .upload ? "HTTP PUT Endpoint URL" : "Source Data URL", text: $urlInput)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .disableAutocorrection(true)
                            #else
                            TextField(manager.testDirection == .upload ? "HTTP PUT Endpoint URL" : "Source Data URL", text: $urlInput)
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
                            AdaptiveMetricRow("Test Time") {
                                HStack(spacing: 6) {
                                    Text(durationTitle(for: selectedDuration))
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.footnote.weight(.semibold))
                                }
                                .foregroundStyle(theme.accent)
                            }
                            .foregroundStyle(.primary)
                        }
                    }
                    .disabled(manager.isRunning || manager.isStarting)
                    .opacity(manager.isRunning ? 0.6 : 1.0)

                    Section(header: Text("Metrics")) {
                        AdaptiveMetricRow(manager.testDirection == .upload ? "Confirmed Upload" : "Download") {
                            Text(throughputViewModel.downloadText)
                                .foregroundColor(theme.accent).bold().monospacedDigit()
                        }
                        AdaptiveMetricRow("Peak Throughput") {
                            Text(throughputViewModel.peakDownloadText)
                                .foregroundColor(theme.accent).bold().monospacedDigit()
                        }
                        if throughputViewModel.isWarmingUp {
                            AdaptiveMetricRow("Status") {
                                Text("Measuring...")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                        AdaptiveMetricRow(manager.testDirection == .upload ? "Confirmed Data Uploaded" : "Total Data Transferred") {
                            Text(throughputViewModel.totalTransferredText)
                                .foregroundColor(theme.metric).bold().monospacedDigit()
                        }
                        AdaptiveMetricRow("Time Remaining") {
                            Text(throughputViewModel.timeRemainingText)
                                .monospacedDigit().bold()
                        }
                    }

                    if let error = manager.uploadErrorMessage {
                        Section {
                            Text(error).foregroundStyle(.red)
                        }
                    }

                    if manager.isRunning {
                        Section("Network Quality") {
                            AdaptiveMetricRow("Endpoint RTT") {
                                Text(qualityMillisecondsText(throughputViewModel.quality.latestRTTMilliseconds))
                                    .monospacedDigit()
                            }
                            AdaptiveMetricRow("Jitter") {
                                Text(qualityMillisecondsText(throughputViewModel.quality.jitterMilliseconds))
                                    .monospacedDigit()
                            }
                            AdaptiveMetricRow("Estimated Probe Loss") {
                                Text(qualityPercentText(throughputViewModel.quality.probeFailureRate))
                                    .monospacedDigit()
                            }
                        }
                    }

                    if manager.testDirection == .upload {
                        Section {
                            Text("Upload speed reflects recently confirmed requests and may lag network changes. Overdue requests lower the rate; unfinished requests do not count toward uploaded data.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Section(header: Text("30 Second Throughput")) {
                        VStack(alignment: .leading, spacing: 10) {
                            Chart {
                                ForEach(throughputViewModel.graphPoints) { point in
                                    AreaMark(
                                        x: .value("Time", point.timestamp),
                                        y: .value("Throughput", point.bitsPerSecond),
                                        series: .value("Segment", point.segment),
                                        stacking: .unstacked
                                    )
                                    .interpolationMethod(.linear)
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
                                        y: .value("Throughput", point.bitsPerSecond),
                                        series: .value("Segment", point.segment)
                                    )
                                    .interpolationMethod(.linear)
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

                            AdaptiveMetricRow("Window") {
                                Text("Last 30 seconds")
                                    .monospacedDigit()
                            }
                            .font(.footnote)
                            .foregroundStyle(.secondary)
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

                    if let latestResult = resultStore.sessions.first {
                        Section("Latest Test") {
                            NavigationLink {
                                StoredMeasurementSessionDetailView(session: latestResult)
                            } label: {
                                Label("View and Share Result", systemImage: "square.and.arrow.up")
                            }
                        }
                    }

                    Section("Test Setup") {
                        NavigationLink("Test Profiles") {
                            TestProfileLibraryView { profile in
                                selectedDuration = profile.durationMinutes
                                manager.apply(profile)
                            }
                        }
                        .disabled(manager.isRunning || manager.isStarting)

                        NavigationLink("Endpoint Inspector") {
                            EndpointInspectorView(url: manager.activeTestURL ?? normalizedURL)
                        }
                    }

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
                        .disabled(manager.isRunning || manager.isStarting)
                        .opacity(manager.isRunning ? 0.6 : 1.0)
                    }
                }
                .navigationTitle("Extended Network Speedtest")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        ViewThatFits(in: .horizontal) {
                            navigationBrand(title: "Extended Network Speedtest")
                            navigationBrand(title: "Net Speedtest")
                        }
                    }

                    ToolbarItem(placement: .navigationBarTrailing) {
                        HStack(spacing: 16) {
                            NavigationLink(destination: MeasurementHistoryView()) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .foregroundColor(theme.accent)
                            }
                            .accessibilityLabel("Test History")
                            NavigationLink(destination: SettingsView2()) {
                                Image(systemName: "gearshape.fill")
                                    .foregroundColor(theme.accent)
                            }
                            .accessibilityLabel("Settings")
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
                    resultStore.reload()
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
                .readableFormLayout()
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    primaryTestButton
                        .frame(maxWidth: 760)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .background(.bar)
                }
        }
        .onOpenURL { url in
            guard url.scheme == "netspeedtest", url.host == "test" else { return }
            navigationPath = NavigationPath()
        }
    }

    private var testDirectionPicker: some View {
        Picker("Test Direction", selection: $manager.testDirection) {
            ForEach(FlamethrowerManager.TestDirection.allCases) { direction in
                Text(direction.rawValue).tag(direction)
            }
        }
    }

    @ViewBuilder
    private var primaryTestButton: some View {
        if manager.isRunning {
            HoldToStopButton {
                manager.extinguish()
            }
        } else {
            Button(action: toggleTest) {
                Text(manager.isFinishing ? "SAVING RESULT" : (manager.isStarting ? "CANCEL START" : "START"))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(theme.action)
                    .foregroundColor(theme.buttonText)
                    .cornerRadius(12)
            }
            .buttonStyle(.plain)
            .disabled(manager.isFinishing)
        }
    }

    private func toggleTest() {
        // A running test can only be stopped by completing HoldToStopButton.
        guard !manager.isRunning else { return }
        if manager.isStarting {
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
    }

    private func navigationBrand(title: String) -> some View {
        VStack(spacing: 0) {
            Text(title)
                .font(.system(size: 16, weight: .bold, design: .monospaced))
            Text(title == "Net Speedtest" ? "Extended Network Speedtest" : "Net Speedtest")
                .font(.system(size: 8))
                .foregroundColor(theme.accent)
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Extended Network Speedtest")
    }

    private func relativeChartLabel(for date: Date) -> String {
        let now = manager.throughputDisplaySnapshot().timestamp
        let secondsAgo = max(0, Int(now.timeIntervalSince(date).rounded()))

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
            .environmentObject(AppTheme())
    }
}
