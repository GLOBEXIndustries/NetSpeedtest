import ActivityKit
import Foundation
import OSLog
import UIKit

/// Main-queue companion to the transfer engine. The widget never runs a second
/// measurement or transfer; it receives small snapshots of the engine's data.
final class SpeedTestLiveActivityController {
    static let enabledDefaultsKey = "speedTestLiveActivitiesEnabled"
    private static let startedRunDefaultsKey = "speedTestLiveActivityStartedRunID"
    private static let staleInterval: TimeInterval = 30
    private static let updateInterval: Duration = .milliseconds(500)
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "NetSpeedtest", category: "LiveActivity")
    private var activity: Activity<SpeedTestActivityAttributes>?
    private var currentRunID: UUID?
    private var dismissedRunID: UUID?
    private var lastUpdateAt: ContinuousClock.Instant?
    private var pendingOperation: Task<Void, Never>?
    private var retiringActivityIDs: Set<String> = []
    private var pendingLiveUpdate: LiveUpdate?
    private var isLiveUpdateEnqueued = false
    private var hasClearedDisabledState = false

    private struct LiveUpdate {
        let activity: Activity<SpeedTestActivityAttributes>
        let content: ActivityContent<SpeedTestActivityAttributes.ContentState>
    }

    var isEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.enabledDefaultsKey) as? Bool ?? true
    }

    func synchronize(
        attributes: SpeedTestActivityAttributes,
        state: SpeedTestActivityAttributes.ContentState,
        at instant: ContinuousClock.Instant = ContinuousClock().now
    ) {
        guard isEnabled else {
            if !hasClearedDisabledState { dismissAll() }
            return
        }
        hasClearedDisabledState = false
        if currentRunID != attributes.runID {
            pendingLiveUpdate = nil
            currentRunID = attributes.runID
            dismissedRunID = nil
            activity = nil
            lastUpdateAt = nil
            // Reattach after a background-session relaunch, and retire previous
            // runs so rapid stop/start never leaves duplicate Live Activities.
            for existing in Activity<SpeedTestActivityAttributes>.activities {
                if existing.attributes.runID == attributes.runID,
                   !retiringActivityIDs.contains(existing.id),
                   existing.activityState == .active || existing.activityState == .stale {
                    activity = existing
                } else {
                    enqueue { await existing.end(nil, dismissalPolicy: .immediate) }
                }
            }
            if activity == nil,
               UserDefaults.standard.string(forKey: Self.startedRunDefaultsKey) == attributes.runID.uuidString {
                dismissedRunID = attributes.runID
            }
        }

        if let activity, activity.activityState == .dismissed || activity.activityState == .ended {
            // Respect a person's swipe to dismiss for the rest of this test.
            dismissedRunID = attributes.runID
            self.activity = nil
            pendingLiveUpdate = nil
        }
        guard dismissedRunID != attributes.runID else { return }

        let content = ActivityContent(state: state,
                                      staleDate: min(state.updatedAt.addingTimeInterval(Self.staleInterval), attributes.expectedEndAt),
                                      relevanceScore: 1)
        if activity == nil {
            // ActivityKit only permits local creation while the app is active.
            // Background-started shortcuts can attach on the next foreground.
            guard UIApplication.shared.applicationState == .active,
                  ActivityAuthorizationInfo().areActivitiesEnabled else { return }
            do {
                activity = try Activity.request(attributes: attributes, content: content, pushType: nil)
                UserDefaults.standard.set(attributes.runID.uuidString, forKey: Self.startedRunDefaultsKey)
                lastUpdateAt = instant
            } catch {
                logger.error("Could not start Live Activity: \(error.localizedDescription, privacy: .public)")
                dismissedRunID = attributes.runID
            }
            return
        }

        // Leave headroom for the engine's 250 ms timer and callback jitter so
        // fresh readings are submitted at least once a second while executing.
        // ActivityKit still controls when the Dynamic Island renders them.
        if let lastUpdateAt, lastUpdateAt.duration(to: instant) < Self.updateInterval { return }
        guard let activity else { return }
        lastUpdateAt = instant
        // A slow system update must not create a backlog of old speed readings.
        // Keep one in-flight update and replace the single waiting snapshot.
        pendingLiveUpdate = LiveUpdate(activity: activity, content: content)
        enqueueLiveUpdateIfNeeded()
    }

    func finish(runID: UUID, state: SpeedTestActivityAttributes.ContentState, immediately: Bool) {
        if pendingLiveUpdate?.activity.attributes.runID == runID { pendingLiveUpdate = nil }
        let matches = Activity<SpeedTestActivityAttributes>.activities.filter { $0.attributes.runID == runID }
        retiringActivityIDs.formUnion(matches.map(\.id))
        if currentRunID == runID {
            activity = nil
            currentRunID = nil
        }
        guard !matches.isEmpty else { return }
        let policy: ActivityUIDismissalPolicy = immediately ? .immediate : .after(Date().addingTimeInterval(60))
        let content = ActivityContent(state: state, staleDate: nil)
        // Give the final update a short, finite opportunity to finish if the
        // transfer ends while the app is being backgrounded.
        let assertion = CompletionAssertion()
        enqueue {
            for match in matches { await match.end(content, dismissalPolicy: policy) }
            assertion.end()
        }
    }

    func dismissAll() {
        // Explicit lifecycle cleanup still runs on every request. Ordinary
        // disabled updates only need it once, including after a fresh launch.
        hasClearedDisabledState = !isEnabled
        pendingLiveUpdate = nil
        let existing = Activity<SpeedTestActivityAttributes>.activities
        retiringActivityIDs.formUnion(existing.map(\.id))
        UserDefaults.standard.removeObject(forKey: Self.startedRunDefaultsKey)
        activity = nil
        currentRunID = nil
        guard !existing.isEmpty else { return }
        enqueue {
            for match in existing { await match.end(nil, dismissalPolicy: .immediate) }
        }
    }

    private func enqueueLiveUpdateIfNeeded() {
        guard !isLiveUpdateEnqueued, pendingLiveUpdate != nil else { return }
        isLiveUpdateEnqueued = true
        // Acquire this before returning from a background URLSession callback,
        // so iOS can finish delivering the snapshot after that callback ends.
        let assertion = CompletionAssertion(name: "Update speed test Live Activity")
        enqueue { [self] in
            defer {
                isLiveUpdateEnqueued = false
                assertion.end()
                // Enqueue behind any finish/dismiss operations that arrived
                // while this update was in flight, preserving lifecycle order.
                enqueueLiveUpdateIfNeeded()
            }
            guard let next = pendingLiveUpdate else { return }
            pendingLiveUpdate = nil
            guard currentRunID == next.activity.attributes.runID,
                  activity?.id == next.activity.id,
                  !retiringActivityIDs.contains(next.activity.id) else { return }
            await next.activity.update(next.content)
        }
    }

    private func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        let previous = pendingOperation
        pendingOperation = Task { @MainActor in
            await previous?.value
            await operation()
        }
    }

    private final class CompletionAssertion {
        private var identifier: UIBackgroundTaskIdentifier = .invalid

        init(name: String = "Finish speed test Live Activity") {
            identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
                self?.end()
            }
        }

        func end() {
            guard identifier != .invalid else { return }
            UIApplication.shared.endBackgroundTask(identifier)
            identifier = .invalid
        }
    }
}
