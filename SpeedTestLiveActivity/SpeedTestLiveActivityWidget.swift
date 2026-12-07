import ActivityKit
import SwiftUI
import WidgetKit

@main
struct SpeedTestLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        SpeedTestLiveActivityWidget()
    }
}

struct SpeedTestLiveActivityWidget: Widget {
    var body: some WidgetConfiguration { configuration }

    fileprivate var configuration: some WidgetConfiguration {
        ActivityConfiguration(for: SpeedTestActivityAttributes.self) { context in
            SpeedTestActivityRoot(context: context)
                .activityBackgroundTint(SpeedActivityStyle.background)
                .activitySystemActionForegroundColor(SpeedActivityStyle.accent)
                .widgetURL(SpeedActivityStyle.openTestURL)
        } dynamicIsland: { context in
            let presentation = SpeedActivityPresentation(context: context)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(context.attributes.direction, systemImage: presentation.symbol)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(presentation.tint)
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    SpeedActivityStatus(presentation: presentation)
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(context.attributes.serverName)
                            .font(.caption2)
                            .foregroundStyle(SpeedActivityStyle.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .truncationMode(.tail)
                        SpeedActivityMetrics(presentation: presentation, size: 34)
                        SpeedActivityFooter(presentation: presentation)
                    }
                    .padding(.top, 2)
                    .padding(.horizontal, 6)
                    .padding(.bottom, 6)
                }
            } compactLeading: {
                Image(systemName: presentation.symbol)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(presentation.tint)
                    .accessibilityLabel("\(context.attributes.direction) test, \(presentation.status)")
            } compactTrailing: {
                SpeedActivityIslandRate(presentation: presentation)
            } minimal: {
                SpeedActivityIslandRate(presentation: presentation, minimal: true)
            }
            .widgetURL(SpeedActivityStyle.openTestURL)
            .keylineTint(presentation.tint)
        }
    }
}

private enum SpeedActivityStyle {
    static let background = Color(red: 0.035, green: 0.085, blue: 0.065)
    static let accent = Color(red: 0.39, green: 0.94, blue: 0.64)
    static let secondary = Color.white.opacity(0.65)
    static let openTestURL = URL(string: "netspeedtest://test")!
}

/// Keeps the same rate, status and freshness rules on every presentation surface.
private struct SpeedActivityPresentation {
    let context: ActivityViewContext<SpeedTestActivityAttributes>

    var state: SpeedTestActivityAttributes.ContentState { context.state }
    var needsRefresh: Bool { !state.phase.isTerminal && (context.isStale || state.phase == .paused) }
    var showsRate: Bool { state.hasRecordedThroughput }
    var rate: SpeedTestActivityFormatting.Rate { SpeedTestActivityFormatting.rate(state.throughputBps) }
    // A compact island still has room for a fractional digit. Preserve it so
    // genuine throughput changes do not disappear behind whole-Mbps rounding.
    var islandRateValue: String {
        let divisor: Double = rate.unit == "Gbps" ? 1_000_000_000 : (rate.unit == "Mbps" ? 1_000_000 : 1_000)
        let value = SpeedTestActivityFormatting.finiteNonnegative(state.throughputBps) / divisor
        let places = rate.unit == "Gbps" ? 2 : 1
        return String(format: "%.*f", locale: Locale.current, places, value)
    }
    var compactRate: String {
        guard showsRate else { return needsRefresh ? "—" : "···" }
        return islandRateValue + (rate.unit == "Gbps" ? "G" : (rate.unit == "Mbps" ? "M" : "K"))
    }
    var rateAccessibilityLabel: String {
        showsRate ? "\(state.phase.isTerminal ? "Average" : (needsRefresh ? "Last recorded throughput" : "Latest throughput")), \(rate.accessibilityText)" : status
    }
    var status: String {
        if needsRefresh { return "Last reading" }
        if state.phase == .preparing && context.attributes.isUpload { return "Confirming" }
        if state.phase == .measuring { return "Latest" }
        return state.phase.label
    }
    var symbol: String {
        if needsRefresh { return "pause.circle" }
        switch state.phase {
        case .completed: return "checkmark.circle.fill"
        case .stopped: return "stop.circle"
        case .failed: return "exclamationmark.circle"
        case .preparing, .measuring, .paused: return context.attributes.directionSymbol
        }
    }
    var tint: Color {
        state.phase == .failed ? .orange : SpeedActivityStyle.accent
    }
}

private struct SpeedTestActivityRoot: View {
    let context: ActivityViewContext<SpeedTestActivityAttributes>

    var body: some View {
        SpeedTestLockScreenActivity(presentation: SpeedActivityPresentation(context: context))
    }
}

private struct SpeedTestLockScreenActivity: View {
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    let presentation: SpeedActivityPresentation

    var body: some View {
        VStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Image(systemName: presentation.context.attributes.directionSymbol)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(presentation.tint)
                        .frame(width: 26, height: 26)
                        .background(presentation.tint.opacity(isLuminanceReduced ? 0.06 : 0.14), in: Circle())
                        .accessibilityHidden(true)
                    Text("\(presentation.context.attributes.direction) test")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Spacer(minLength: 4)
                    SpeedActivityStatus(presentation: presentation)
                }
                // The destination owns a full line so growing native snapshot-age
                // text cannot squeeze the selected hostname into the title column.
                Text(presentation.context.attributes.serverName)
                    .font(.caption2)
                    .foregroundStyle(SpeedActivityStyle.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            SpeedActivityMetrics(presentation: presentation, size: 38)
            SpeedActivityFooter(presentation: presentation)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .foregroundStyle(.white)
    }
}

private struct SpeedActivityStatus: View {
    let presentation: SpeedActivityPresentation

    var body: some View {
        VStack(alignment: .trailing, spacing: 1) {
            HStack(spacing: 4) {
                if presentation.state.phase == .measuring && !presentation.needsRefresh {
                    Circle()
                        .fill(presentation.tint)
                        .frame(width: 5, height: 5)
                }
                Text(presentation.status)
                    .font(.caption2.weight(.semibold))
                    .textCase(.uppercase)
                    .lineLimit(1)
            }
            .foregroundStyle(presentation.tint)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(presentation.status)

            if presentation.showsRate && !presentation.state.phase.isTerminal {
                // Native date text keeps aging even when ActivityKit defers the
                // next content render or stale transition while the app sleeps.
                let age = Text(presentation.state.updatedAt, style: .relative)
                Text("\(age) ago")
                    .font(.system(size: 9))
                    .monospacedDigit()
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(SpeedActivityStyle.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .accessibilityLabel(Text("Last update \(age) ago"))
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The smallest island keeps the measurement useful when another activity is
/// present. The complete unit is legible beneath the value and spoken by VoiceOver.
private struct SpeedActivityIslandRate: View {
    let presentation: SpeedActivityPresentation
    var minimal = false

    var body: some View {
        Group {
            if minimal && presentation.showsRate {
                VStack(spacing: 0) {
                    Text(presentation.islandRateValue)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                    HStack(spacing: 2) {
                        if presentation.needsRefresh {
                            Image(systemName: "pause.fill")
                                .font(.system(size: 6, weight: .semibold))
                                .accessibilityHidden(true)
                        }
                        Text(presentation.rate.unit)
                            .font(.system(size: 7, weight: .medium))
                    }
                }
                .frame(width: 32, height: 27)
            } else {
                Text(presentation.compactRate)
                    .font(.system(size: minimal ? 11 : 14, weight: .semibold, design: .rounded))
                    .frame(maxWidth: minimal ? 32 : nil)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .monospacedDigit()
        .foregroundStyle(minimal && presentation.needsRefresh ? SpeedActivityStyle.secondary : presentation.tint)
        .contentTransition(.identity)
        .animation(nil, value: presentation.compactRate)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(presentation.context.attributes.direction) test, \(presentation.rateAccessibilityLabel)")
    }
}

private struct SpeedActivityMetrics: View {
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let presentation: SpeedActivityPresentation
    let size: CGFloat

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(presentation.showsRate ? presentation.rate.value : "—")
                    .font(.system(size: size, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    // Crossfade quickly instead of rolling every digit through
                    // a system-paced numeric transition on each speed sample.
                    .contentTransition(.opacity)
                    .animation(isLuminanceReduced || reduceMotion ? nil : .easeOut(duration: 0.12), value: presentation.showsRate ? presentation.rate.value : "—")
                    .minimumScaleFactor(0.65)
                if presentation.showsRate {
                    Text(presentation.rate.unit)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(SpeedActivityStyle.secondary)
                }
            }
            .lineLimit(1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(presentation.rateAccessibilityLabel)
            Spacer(minLength: 2)
            VStack(alignment: .trailing, spacing: 2) {
                Text(presentation.state.phase.isTerminal ? "AVERAGE" : "THROUGHPUT")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(presentation.tint)
                if presentation.state.peakBps > 0 {
                    let peak = SpeedTestActivityFormatting.rate(presentation.state.peakBps)
                    Text("Peak \(peak.value) \(peak.unit)")
                        .font(.caption2)
                        .foregroundStyle(SpeedActivityStyle.secondary)
                        .monospacedDigit()
                        .accessibilityLabel("Peak, \(peak.accessibilityText)")
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.7)
        }
        .foregroundStyle(.white)
    }
}

private struct SpeedActivityFooter: View {
    let presentation: SpeedActivityPresentation

    private var measuring: Bool { presentation.state.phase == .measuring && !presentation.needsRefresh }

    var body: some View {
        VStack(spacing: 5) {
            if measuring && !presentation.context.attributes.isContinuous {
                ProgressView(timerInterval: presentation.context.attributes.timerInterval, countsDown: false)
                    .tint(presentation.tint)
                    .labelsHidden()
                    .frame(height: 3)
                    .accessibilityLabel("Test time")
            }
            HStack(spacing: 6) {
                if presentation.state.phase == .preparing {
                    Text(presentation.context.attributes.isUpload ? "Waiting for server confirmation…" : "Connecting to server…")
                } else {
                    Text("\(SpeedTestActivityFormatting.bytes(presentation.state.transferredBytes)) transferred")
                }
                Spacer(minLength: 1)
                if presentation.needsRefresh {
                    Text("Open app to refresh")
                } else if measuring && presentation.context.attributes.isContinuous {
                    Text("Continuous")
                } else if measuring {
                    // Scheduled date views need a bounded proposal from the host.
                    // fixedSize() can produce invalid geometry in a Live Activity.
                    Text(timerInterval: presentation.context.attributes.timerInterval, countsDown: true)
                        .monospacedDigit()
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 80, alignment: .trailing)
                        .accessibilityLabel("Time remaining")
                } else if presentation.state.phase.isTerminal {
                    Image(systemName: presentation.symbol)
                        .foregroundStyle(presentation.tint)
                        .accessibilityHidden(true)
                }
            }
            .font(.caption2)
            .foregroundStyle(SpeedActivityStyle.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
    }
}

#if DEBUG
private extension SpeedTestActivityAttributes {
    static var preview: Self {
        Self(runID: UUID(), direction: "Download", serverName: "speed.example.com", startedAt: Date().addingTimeInterval(-14), expectedEndAt: Date().addingTimeInterval(16))
    }
}

#Preview("Download", as: .content, using: SpeedTestActivityAttributes.preview) {
    SpeedTestLiveActivityWidget()
} contentStates: {
    SpeedTestActivityAttributes.ContentState(throughputBps: 856_400_000, peakBps: 923_000_000, transferredBytes: 1_480_000_000, phase: .measuring)
    SpeedTestActivityAttributes.ContentState(throughputBps: 1_280_000_000, peakBps: 1_420_000_000, transferredBytes: 3_810_000_000, phase: .completed, endedAt: Date())
    SpeedTestActivityAttributes.ContentState(throughputBps: 0, peakBps: 923_000_000, transferredBytes: 1_480_000_000, phase: .paused)
}
#endif
