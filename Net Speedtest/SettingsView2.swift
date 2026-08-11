//
//  SettingsView2.swift
//  Scorpio's Flamethrower
//
//  Created by Ian McHale on 2/22/26.
//

import SwiftUI

struct SettingsView2: View {
    @ObservedObject private var manager = FlamethrowerManager.shared
    @EnvironmentObject private var theme: MetsGameTheme
    @AppStorage(DriveTestRecorder.recordingEnabledDefaultsKey) private var routeRecordingEnabled = false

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

            Section(header: Text("Safety Measures"),
                    footer: Text("Automatically stops the test if battery drops below 20%.")) {
                Toggle("Battery Protection", isOn: $manager.batteryProtectionEnabled)
                    .tint(theme.accent)
            }

            Section(header: Text("Network"),
                    footer: Text("Number of fixed parallel downloads used during a test. Manual sweeps can compare 1, 2, 4, 8, 12, and 24 streams without adaptive changes.")) {
                Stepper(value: $manager.parallelDownloads, in: 1...24) {
                    HStack {
                        Text("Parallel Downloads")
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

            Section(header: Text("Downloader Mode"),
                    footer: Text("Turn this on if you want your test to run without having to stare at this app the entire time. This option allows your test to continue to run while you use your phone for other things. I shouldn't have to tell you at this point but this is REALLY BAD for your phone's battery life")) {
                Toggle("Use Background Downloader", isOn: $manager.useBackgroundDownloader)
                    .tint(theme.accent)
            }

            Section(
                header: Text("Drive Test Recording"),
                footer: Text("When enabled, each test records a one-second throughput sample with route position, speed, heading, interface, and selected slice. Location access is requested only when you explicitly enable it below. Background route logging requires Always permission.")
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
                    .disabled(manager.isRunning)

                if routeRecordingEnabled {
                    Button("Enable Location Access") {
                        DriveTestRecorder.shared.requestLocationAccess()
                    }
                    .disabled(manager.isRunning)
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
                .disabled(manager.isRunning)
            }

            Section {
                Picker("Multipath Service Type", selection: $manager.multipathService) {
                    ForEach(FlamethrowerManager.MultipathOption.allCases, id: \.self) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                .pickerStyle(.menu)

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
                    case .aggregate:
                        Text("Aggregate: Use this when Free Bird is playing. It punches it on all available network interfaces. Basically a war crime if you have a limited data plan.")
                    }
                }
            }

            Section {
                Toggle("Allow Constrained Networks (Low Data Mode)", isOn: $manager.allowsConstrained)
                    .tint(theme.accent)
            } header: {
                Text("Constrained Networks")
            } footer: {
                Text("Allows downloads on constrained networks (e.g. Low Data Mode). Invokes a more aggressive download run but will hinder performance in other applications as well as increasing system battery consumption and heat output")
            }

            Section {
                Toggle("Allow Expensive Networks (Cellular/5G)", isOn: $manager.allowsExpensive)
                    .tint(theme.accent)
            } header: {
                Text("Expensive Networks")
            } footer: {
                Text("Allows downloads over cellular/5G or other “expensive” connections. May increase data usage or carrier costs. That being said, if you do not have an unlimited cellular data plan YOU SHOULD NOT BE USING THIS APP")
            }

            Section(
                header: Text("Endpoint Range Requests"),
                footer: Text("Uses randomly distributed 512 MB byte ranges only after the Endpoint Inspector confirms byte-range support for the exact URL. Leave this off for endpoints with stateful or nonstandard range handling.")
            ) {
                Toggle("Use Range-Aware Downloads", isOn: $manager.useRangeRequests)
                    .tint(theme.accent)
                    .disabled(manager.isRunning)
            }
        }
        .gamedayStripeBackground()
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
