//
//  SettingsView2.swift
//  Scorpio's Flamethrower
//
//  Created by Ian McHale on 2/22/26.
//

import SwiftUI

struct SettingsView2: View {
    @ObservedObject private var manager = FlamethrowerManager.shared
    @EnvironmentObject private var theme: AppTheme
    @AppStorage(DriveTestRecorder.recordingEnabledDefaultsKey) private var routeRecordingEnabled = false
    #if os(iOS)
    @AppStorage(SpeedTestLiveActivityController.enabledDefaultsKey) private var liveActivitiesEnabled = true
    #endif

    var body: some View {
        Form {
            VStack(alignment: .leading, spacing: 6) {
                Text("Advanced Networking")
                    .font(.title3.weight(.semibold))

                Text("Allows the configuration of advanced settings. Many of the settings in this menu, when enabled, will significantly improve app performance.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 8)
            .listRowBackground(Color.clear)
            #if os(iOS)
            .listRowSeparator(.hidden)
            #endif
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))

            Section("Privacy") {
                Link("Privacy Policy", destination: URL(string: "https://www.globexindustries.org/privacy")!)
            }

            Section(header: Text("Safety Measures"),
                    footer: Text("Automatically stops the test if battery drops below 20%. Changes apply to the next test.")) {
                Toggle("Battery Protection", isOn: $manager.batteryProtectionEnabled)
                    .tint(theme.accent)
            }

            #if os(iOS)
            Section(header: Text("Live Activities"),
                    footer: Text("Show throughput on the Lock Screen and Dynamic Island during a test. Background updates depend on the test continuing to run. You can also manage Live Activities in iOS Settings.")) {
                Toggle("Show Live Activities", isOn: $liveActivitiesEnabled)
                    .tint(theme.accent)
                    .onChange(of: liveActivitiesEnabled) { _, _ in
                        manager.liveActivityPreferenceChanged()
                    }
            }
            #endif

            Section(header: Text("Network"),
                    footer: Text(manager.testDirection == .upload ? "Number of concurrent HTTP PUT streams used during the upload test." : "Number of fixed parallel downloads used during a test. Manual sweeps can compare 1, 2, 4, 8, 12, and 24 streams without adaptive changes.")) {
                Stepper(value: $manager.parallelDownloads, in: 1...24) {
                    HStack {
                        Text(manager.testDirection == .upload ? "Parallel Uploads" : "Parallel Downloads")
                        Spacer()
                        Text("\(manager.parallelDownloads)")
                            .monospacedDigit()
                    }
                }

                Picker("Sweep Preset", selection: $manager.parallelDownloads) {
                    Text("1 stream").tag(1)
                    Text("2 streams").tag(2)
                    Text("4 streams").tag(4)
                    Text("8 streams").tag(8)
                    Text("12 streams").tag(12)
                    Text("24 streams").tag(24)
                }
            }

            .disabled(manager.isRunning || manager.isStarting)

            Section {
                Toggle("Disable QUIC", isOn: $manager.disableQUIC)
                    .tint(theme.accent)
                if !manager.disableQUIC {
                    Toggle("Try HTTP/3 First", isOn: $manager.preferHTTP3)
                        .tint(theme.accent)
                }
            } header: {
                Text("HTTP Protocol")
            } footer: {
                Text("Disable QUIC uses TCP and TLS 1.2 for HTTPS tests and inspections. Servers that require TLS 1.3 are unavailable in this mode.")
            }
            .disabled(manager.isRunning || manager.isStarting)

            if manager.testDirection == .download || !FlamethrowerManager.uploadTestsEnabled {
            Section(header: Text("Downloader Mode"),
                    footer: Text("Turn this on if you want your test to run without having to stare at this app the entire time. This option allows your test to continue to run while you use your phone for other things. I shouldn't have to tell you at this point but this is REALLY BAD for your phone's battery life")) {
                Toggle("Use Background Downloader", isOn: $manager.useBackgroundDownloader)
                    .disabled(manager.isRunning || manager.isStarting)
                    .tint(theme.accent)
            }
            }

            Section(
                header: Text("Drive Test Recording"),
                footer: Text("When enabled, each test targets one throughput sample per second and uses continuous, precise location updates for the route. iOS controls GPS timing, so a fresh fix every second is not guaranteed. One-second samples are retained for up to 24 hours. Background route logging requires Always and Precise Location permission.")
            ) {
                Toggle(
                    "Record Route",
                    isOn: Binding(
                        get: { routeRecordingEnabled },
                        set: {
                            routeRecordingEnabled = $0
                            DriveTestRecorder.setRouteRecordingEnabled($0)
                        }
                    )
                )
                    .tint(theme.accent)
                    .disabled(manager.isRunning || manager.isStarting)

                if routeRecordingEnabled {
                    Button("Enable Location Access") {
                        DriveTestRecorder.shared.requestLocationAccess()
                    }
                    .disabled(manager.isRunning || manager.isStarting)
                }
            }

            Section(header: Text("5G Network Slicing"),
                    footer: Text("Responsive Data is used by default for every test. Default Slice is a manual fallback, and Background Traffic is available only when you select it here. Changes apply to the next test.")) {
                Picker(
                    "Traffic Class",
                    selection: Binding(
                        get: { manager.networkSlicingService },
                        set: { manager.selectNetworkSlicingService($0) }
                    )
                ) {
                    ForEach(FlamethrowerManager.NetworkSlicingService.allCases) { service in
                        Text(service.displayName).tag(service)
                    }
                }
                .disabled(manager.isRunning || manager.isStarting)
            }

            Section {
                Picker("Multipath Service Type", selection: $manager.multipathService) {
                    ForEach(FlamethrowerManager.MultipathOption.allCases, id: \.self) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                .pickerStyle(.menu)
                .disabled(manager.isRunning || manager.isStarting)

            } header: {
                Text("Multipath")

            } footer: {
                Group {
                    switch manager.multipathService {
                    case .none:
                        Text("No multipathing. Super Mega Slow. You shouldn't use this option.")
                    case .handover:
                        Text("Handover mode: Allows system to automagically handover between Wi-Fi and Cellular during tests. Be wary of running this option if you have a limited data plan even on Wi-Fi.")
                    case .interactive:
                        Text("Interactive: Downloads on the lowest latency network interface")
                    }
                }
            }

            Section {
                Toggle("Allow Constrained Networks (Low Data Mode)", isOn: $manager.allowsConstrained)
                    .disabled(manager.isRunning || manager.isStarting)
                    .tint(theme.accent)
            } header: {
                Text("Constrained Networks")
            } footer: {
                Text("Allows downloads on constrained networks (e.g. Low Data Mode). Invokes a more aggressive download run but will hinder performance in other applications as well as increasing system battery consumption and heat output")
            }

            Section {
                Toggle("Allow Expensive Networks (Cellular/5G)", isOn: $manager.allowsExpensive)
                    .disabled(manager.isRunning || manager.isStarting)
                    .tint(theme.accent)
            } header: {
                Text("Expensive Networks")
            } footer: {
                Text("Allows downloads over cellular/5G or other “expensive” connections. May increase data usage or carrier costs. That being said, if you do not have an unlimited cellular data plan YOU SHOULD NOT BE USING THIS APP")
            }

            if manager.testDirection == .download || !FlamethrowerManager.uploadTestsEnabled {
            Section(
                header: Text("Endpoint Range Requests"),
                footer: Text("Uses randomly distributed 512 MB byte ranges only after a preflight confirms byte-range support for the exact URL. Objects smaller than 512 MB instead use the selected number of simultaneous full-file downloads, which can better use a nearby CDN cache. Leave this off for endpoints with stateful or nonstandard range handling.")
            ) {
                Toggle("Use Range-Aware Downloads", isOn: $manager.useRangeRequests)
                    .tint(theme.accent)
                    .disabled(manager.isRunning || manager.isStarting)
            }
            }
        }
        .readableFormLayout()
        .navigationTitle("Advanced Settings")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text("Advanced Settings")
                        .font(.system(size: 16, weight: .bold, design: .monospaced))
                    Text("Net Speedtest")
                        .font(.system(size: 8))
                        .foregroundColor(theme.accent)
                }
            }
        }
        #endif
    }
}
