@main
private struct LiveActivityControllerChecks {
    private typealias TestActivity = Activity<SpeedTestActivityAttributes>
    private static let origin = Date(timeIntervalSince1970: 1_800_000_000)
    private static let monotonicOrigin = ContinuousClock().now

    @MainActor
    static func main() async {
        defer { UserDefaults.standard.removePersistentDomain(forName: testDefaultsSuite) }
        await rateAndOrderingChecks()
        await jitteredCadenceChecks()
        await wallClockRollbackChecks()
        await restorationAndDismissalChecks()
        await rapidPreferenceChecks()
        await disabledCleanupChecks()
        await lateOldRunChecks()
        await creationEligibilityChecks()
        await stalledUpdateChecks()
        await finishClearsWaitingChecks()
        await dismissClearsWaitingChecks()
        await swipeClearsWaitingChecks()
        await expirationChecks()
        print("PASS: production controller orchestration checks completed; OS rendering/delivery is outside this harness")
    }

    private static func attributes(runID: UUID = UUID()) -> SpeedTestActivityAttributes {
        .init(runID: runID, direction: "Download", serverName: "speed.example.com",
              startedAt: origin, expectedEndAt: origin.addingTimeInterval(120))
    }

    private static func state(at seconds: Double, phase: SpeedTestActivityAttributes.Phase = .measuring, wallOffset: Double = 0)
        -> SpeedTestActivityAttributes.ContentState {
        let date = origin.addingTimeInterval(seconds + wallOffset)
        return .init(throughputBps: seconds * 1_000_000, peakBps: 10_000_000,
                     transferredBytes: Int64(seconds * 1_000), phase: phase,
                     updatedAt: date, endedAt: phase.isTerminal ? date : nil)
    }

    @MainActor
    private static func submit(
        _ controller: SpeedTestLiveActivityController,
        attributes: SpeedTestActivityAttributes,
        at seconds: Double,
        wallOffset: Double = 0
    ) {
        controller.synchronize(attributes: attributes, state: state(at: seconds, wallOffset: wallOffset),
                               at: monotonicOrigin.advanced(by: .seconds(seconds)))
    }

    @MainActor
    private static func reset() {
        testDefaults.removePersistentDomain(forName: testDefaultsSuite)
        FakeActivityStore.all = []
        FakeActivityStore.events = []
        FakeActivityStore.activityEnumerationCount = 0
        FakeActivityStore.authorized = true
        precondition(FakeActivityStore.suspendedUpdate == nil && FakeActivityStore.suspensionWaiter == nil)
        FakeActivityStore.suspendNextUpdate = false
        UIApplication.shared.applicationState = .active
        precondition(UIApplication.shared.assertions.isEmpty,
                     "A previous final update leaked its background assertion")
        UIApplication.shared.endedAssertions = []
        UIApplication.shared.assertionNames = [:]
    }

    @MainActor
    private static func drain(_ controller: SpeedTestLiveActivityController) async {
        // A completed update can enqueue its newest replacement behind an
        // existing lifecycle barrier. Follow that new tail as well.
        for _ in 0..<100 {
            await controller.pendingOperation?.value
            if !controller.isLiveUpdateEnqueued { return }
        }
        preconditionFailure("Controller's live-update queue did not settle")
    }

    @MainActor
    private static func rateAndOrderingChecks() async {
        reset()
        let controller = SpeedTestLiveActivityController(), attrs = attributes()
        for tick in 0...29 {
            submit(controller, attributes: attrs, at: Double(tick) / 10)
            await drain(controller)
        }
        precondition(TestActivity.activities.count == 1, "Repeated samples must create only one activity per run")
        let activity = TestActivity.activities[0]
        controller.finish(runID: attrs.runID, state: state(at: 3, phase: .completed), immediately: false)
        await drain(controller)
        precondition(activity.updatedContents.map { $0.state.updatedAt } == [0.5, 1, 1.5, 2, 2.5].map { origin.addingTimeInterval($0) },
                     "Ten samples per second must submit fresh readings every half second")
        precondition(FakeActivityStore.events.map(\.kind) == ["request", "update", "update", "update", "update", "update", "end"],
                     "The terminal state must follow all pending live updates")
        precondition(activity.content.state.phase == .completed && activity.content.state.updatedAt == origin.addingTimeInterval(3))
        precondition(activity.content.staleDate == nil && activity.activityState == .ended)
        precondition(UIApplication.shared.assertions.isEmpty)
        guard case .after = activity.endPolicies.last else { preconditionFailure("Normal completion should retain its short final summary") }
        print("PASS: one request per run, half-second update cadence, async FIFO final-state ordering and released background assertion")
    }

    @MainActor
    private static func jitteredCadenceChecks() async {
        reset()
        let controller = SpeedTestLiveActivityController(), attrs = attributes()
        submit(controller, attributes: attrs, at: 0)
        let activity = TestActivity.activities[0]
        // Engine ticks arriving just before a one-second throttle boundary
        // previously postponed the reading until the following 250 ms tick.
        let ticks: [Double] = [0.249, 0.499, 0.749, 0.999, 1.249, 1.499,
                               1.749, 1.999, 2.249, 2.499, 2.749, 2.999,
                               3.249, 3.499, 3.749, 3.999]
        for seconds in ticks {
            submit(controller, attributes: attrs, at: seconds)
            await drain(controller)
        }
        let dates = [origin] + activity.updatedContents.map { $0.state.updatedAt }
        for (previous, next) in zip(dates, dates.dropFirst()) {
            precondition(next.timeIntervalSince(previous) <= 1,
                         "A continuously executing engine must submit at least once a second despite timer jitter")
        }
        precondition(ticks.last! - dates.last!.timeIntervalSince(origin) < 1)
        precondition(activity.updatedContents.count >= 6,
                     "A missing update path must not pass the maximum-gap check vacuously")
        precondition(abs(activity.content.state.throughputBps - activity.content.state.updatedAt.timeIntervalSince(origin) * 1_000_000) < 1,
                     "Each submitted payload must carry the newest measured rate")
        controller.finish(runID: attrs.runID, state: state(at: 4, phase: .completed), immediately: false)
        await drain(controller)
        precondition(UIApplication.shared.assertions.isEmpty)
        print("PASS: jittered 250 ms engine ticks submit current throughput with no gap exceeding one second")
    }

    @MainActor
    private static func wallClockRollbackChecks() async {
        reset()
        let controller = SpeedTestLiveActivityController(), attrs = attributes()
        submit(controller, attributes: attrs, at: 0)
        let activity = TestActivity.activities[0]
        submit(controller, attributes: attrs, at: 0.25, wallOffset: -60)
        await drain(controller)
        precondition(activity.updatedContents.isEmpty, "A clock change must preserve the half-second pacing interval")

        submit(controller, attributes: attrs, at: 0.5, wallOffset: -60)
        await drain(controller)
        submit(controller, attributes: attrs, at: 1, wallOffset: -60)
        await drain(controller)
        precondition(activity.updatedContents.map { $0.state.transferredBytes } == [500, 1_000],
                     "A wall-clock rollback must not suppress current readings")
        precondition(activity.content.state.updatedAt == origin.addingTimeInterval(-59),
                     "The content timestamp should still reflect wall time")
        print("PASS: a 60-second clock rollback preserves the update cadence and current content")
    }

    @MainActor
    private static func restorationAndDismissalChecks() async {
        reset()
        let original = SpeedTestLiveActivityController(), attrs = attributes()
        submit(original, attributes: attrs, at: 0)
        let activity = TestActivity.activities[0]
        let restored = SpeedTestLiveActivityController()
        submit(restored, attributes: attrs, at: 1)
        await drain(restored)
        precondition(TestActivity.activities.count == 1 && activity.updatedContents.count == 1,
                     "Restoration must reattach an existing activity without a duplicate request")
        activity.activityState = .dismissed
        submit(restored, attributes: attrs, at: 2)
        submit(restored, attributes: attrs, at: 3)
        precondition(FakeActivityStore.events.filter { $0.kind == "request" }.count == 1)
        // ActivityKit may omit a dismissed activity from its next process's list.
        FakeActivityStore.all = []
        let afterRelaunch = SpeedTestLiveActivityController()
        submit(afterRelaunch, attributes: attrs, at: 4)
        await drain(afterRelaunch)
        precondition(TestActivity.activities.isEmpty,
                     "The persisted started-run marker must prevent recreation after a swipe and relaunch")
        print("PASS: same-run restoration attaches once; a swipe remains respected after relaunch with no surviving system activity")
    }

    @MainActor
    private static func rapidPreferenceChecks() async {
        reset()
        let controller = SpeedTestLiveActivityController(), attrs = attributes()
        submit(controller, attributes: attrs, at: 0)
        let old = TestActivity.activities[0]
        testDefaults.set(false, forKey: SpeedTestLiveActivityController.enabledDefaultsKey)
        submit(controller, attributes: attrs, at: 0.1)
        testDefaults.set(true, forKey: SpeedTestLiveActivityController.enabledDefaultsKey)
        submit(controller, attributes: attrs, at: 0.2)
        precondition(TestActivity.activities.count == 2,
                     "Re-enabling must create a replacement while the retiring activity still appears active")
        let replacement = TestActivity.activities.first { $0.id != old.id }!
        await drain(controller)
        precondition(old.activityState == .ended && replacement.activityState == .active,
                     "A queued dismissal must not retire the replacement activity")
        submit(controller, attributes: attrs, at: 1.2)
        await drain(controller)
        precondition(replacement.updatedContents.count == 1)
        print("PASS: immediate preference off/on cannot reattach an activity already queued for dismissal")
    }

    @MainActor
    private static func disabledCleanupChecks() async {
        reset()
        let original = SpeedTestLiveActivityController(), attrs = attributes()
        submit(original, attributes: attrs, at: 0)
        let stale = TestActivity.activities[0]
        testDefaults.set(false, forKey: SpeedTestLiveActivityController.enabledDefaultsKey)
        let restored = SpeedTestLiveActivityController()
        submit(restored, attributes: attrs, at: 1)
        await drain(restored)
        precondition(stale.activityState == .ended && stale.endPolicies.count == 1,
                     "The first disabled update after launch must clean up an existing activity")
        precondition(testDefaults.string(forKey: "speedTestLiveActivityStartedRunID") == nil,
                     "Disabled launch cleanup must remove the old run's recreation marker")
        let enumerations = FakeActivityStore.activityEnumerationCount
        for tick in 1...100 {
            submit(restored, attributes: attrs, at: 1 + Double(tick) / 100)
        }
        await drain(restored)
        precondition(FakeActivityStore.activityEnumerationCount == enumerations && stale.endPolicies.count == 1,
                     "Repeated disabled updates must skip activity enumeration and dismissal work")

        // Explicit foreground/preference reconciliation must still perform its
        // cleanup even after ordinary disabled updates have become no-ops.
        restored.dismissAll()
        precondition(FakeActivityStore.activityEnumerationCount == enumerations + 1)
        await drain(restored)
        testDefaults.set(true, forKey: SpeedTestLiveActivityController.enabledDefaultsKey)
        submit(restored, attributes: attrs, at: 3)
        let replacement = TestActivity.activities.first { $0.id != stale.id }!
        precondition(replacement.activityState == .active,
                     "Re-enabling after disabled restoration must create a replacement")
        await drain(restored)
        submit(restored, attributes: attrs, at: 4)
        await drain(restored)
        precondition(replacement.updatedContents.count == 1,
                     "Re-enabling must resume throughput updates")

        testDefaults.set(false, forKey: SpeedTestLiveActivityController.enabledDefaultsKey)
        restored.dismissAll()
        let afterPreferenceChange = FakeActivityStore.activityEnumerationCount
        submit(restored, attributes: attrs, at: 4.1)
        await drain(restored)
        precondition(replacement.activityState == .ended &&
                     FakeActivityStore.activityEnumerationCount == afterPreferenceChange,
                     "A disabled preference cleanup must not be repeated by the next ordinary update")
        precondition(FakeActivityStore.events.filter { $0.kind == "request" }.count == 2)
        print("PASS: disabled launch removes stale activity once; repeated updates skip cleanup; explicit reconciliation and re-enable preserve lifecycle and update cadence")
    }

    @MainActor
    private static func lateOldRunChecks() async {
        reset()
        let controller = SpeedTestLiveActivityController(), oldAttrs = attributes(), newAttrs = attributes()
        submit(controller, attributes: oldAttrs, at: 0)
        let old = TestActivity.activities[0]
        FakeActivityStore.suspendNextUpdate = true
        submit(controller, attributes: oldAttrs, at: 1)
        await FakeActivityStore.waitForSuspendedUpdate()
        submit(controller, attributes: oldAttrs, at: 2)
        submit(controller, attributes: newAttrs, at: 3)
        let replacement = TestActivity.activities.first { $0.attributes.runID == newAttrs.runID }!
        submit(controller, attributes: newAttrs, at: 4)
        controller.finish(runID: oldAttrs.runID, state: state(at: 5, phase: .stopped), immediately: true)
        FakeActivityStore.resumeUpdate()
        await drain(controller)
        precondition(old.activityState == .ended && replacement.activityState == .active)
        precondition(TestActivity.activities.count == 2 && replacement.updatedContents.count == 1,
                     "A late old-run completion must neither clear nor end the newer activity")
        precondition(old.updatedContents.map { $0.state.updatedAt } == [origin.addingTimeInterval(1)])
        precondition(replacement.content.state.updatedAt == origin.addingTimeInterval(4))
        print("PASS: run transition drops old waiting data; late old-run completion preserves the new run's pending update identity")
    }

    @MainActor
    private static func creationEligibilityChecks() async {
        reset()
        let controller = SpeedTestLiveActivityController(), attrs = attributes()
        UIApplication.shared.applicationState = .background
        submit(controller, attributes: attrs, at: 0)
        precondition(TestActivity.activities.isEmpty, "Local creation is forbidden while the app is backgrounded")
        UIApplication.shared.applicationState = .active
        FakeActivityStore.authorized = false
        submit(controller, attributes: attrs, at: 1)
        precondition(TestActivity.activities.isEmpty)
        FakeActivityStore.authorized = true
        submit(controller, attributes: attrs, at: 2)
        let activity = TestActivity.activities[0]
        precondition(activity.content.staleDate == origin.addingTimeInterval(32),
                     "A frozen rate must become stale after thirty seconds, allowing brief system update delays")
        submit(controller, attributes: attrs, at: 119)
        await drain(controller)
        precondition(activity.content.staleDate == attrs.expectedEndAt,
                     "Freshness must never extend beyond the run's scheduled deadline")
        controller.finish(runID: attrs.runID, state: state(at: 120, phase: .stopped), immediately: true)
        await drain(controller)
        guard case .immediate = activity.endPolicies.last else { preconditionFailure("Replacement end policy must be immediate") }
        print("PASS: foreground/authorization creation gates, deferred attachment, bounded stale deadlines and immediate replacement dismissal")
    }

    @MainActor
    private static func stalledUpdateChecks() async {
        reset()
        let controller = SpeedTestLiveActivityController(), attrs = attributes()
        submit(controller, attributes: attrs, at: 0)
        let activity = TestActivity.activities[0]
        FakeActivityStore.suspendNextUpdate = true
        submit(controller, attributes: attrs, at: 1)
        await FakeActivityStore.waitForSuspendedUpdate()
        precondition(UIApplication.shared.assertions.count == 1,
                     "An in-flight background update needs a finite execution assertion")
        for second in 2...20 {
            submit(controller, attributes: attrs, at: Double(second))
        }
        precondition(activity.updatedContents.isEmpty)
        FakeActivityStore.resumeUpdate()
        await drain(controller)
        precondition(activity.updatedContents.map { $0.state.updatedAt } == [origin.addingTimeInterval(1), origin.addingTimeInterval(20)],
                     "A stalled ActivityKit call must retain only the newest waiting sample, not replay an obsolete backlog")
        precondition(activity.content.state.throughputBps == 20_000_000 && UIApplication.shared.assertions.isEmpty)
        precondition(Set(UIApplication.shared.endedAssertions).count == UIApplication.shared.endedAssertions.count)
        print("PASS: a suspended system update coalesces nineteen waiting samples to the newest rate and releases its execution assertion")
    }

    @MainActor
    private static func finishClearsWaitingChecks() async {
        reset()
        let controller = SpeedTestLiveActivityController(), attrs = attributes()
        submit(controller, attributes: attrs, at: 0)
        let activity = TestActivity.activities[0]
        FakeActivityStore.suspendNextUpdate = true
        submit(controller, attributes: attrs, at: 1)
        await FakeActivityStore.waitForSuspendedUpdate()
        submit(controller, attributes: attrs, at: 2)
        submit(controller, attributes: attrs, at: 3)
        controller.finish(runID: attrs.runID, state: state(at: 4, phase: .completed), immediately: false)
        FakeActivityStore.resumeUpdate()
        await drain(controller)
        precondition(activity.updatedContents.map { $0.state.updatedAt } == [origin.addingTimeInterval(1)],
                     "Completion must discard the waiting live sample instead of delaying final content behind it")
        precondition(FakeActivityStore.events.map(\.kind) == ["request", "update", "end"])
        precondition(activity.content.state.phase == .completed && activity.content.state.updatedAt == origin.addingTimeInterval(4))
        precondition(UIApplication.shared.assertions.isEmpty)
        print("PASS: completion drops waiting live rates, follows the in-flight update and leaves final content last")
    }

    @MainActor
    private static func dismissClearsWaitingChecks() async {
        reset()
        let controller = SpeedTestLiveActivityController(), attrs = attributes()
        submit(controller, attributes: attrs, at: 0)
        let activity = TestActivity.activities[0]
        FakeActivityStore.suspendNextUpdate = true
        submit(controller, attributes: attrs, at: 1)
        await FakeActivityStore.waitForSuspendedUpdate()
        submit(controller, attributes: attrs, at: 2)
        submit(controller, attributes: attrs, at: 3)
        controller.dismissAll()
        FakeActivityStore.resumeUpdate()
        await drain(controller)
        precondition(activity.updatedContents.map { $0.state.updatedAt } == [origin.addingTimeInterval(1)],
                     "Dismissal must discard any waiting live sample")
        precondition(activity.activityState == .ended && UIApplication.shared.assertions.isEmpty)
        print("PASS: dismissal clears waiting rates and retires the activity after its in-flight update")
    }

    @MainActor
    private static func swipeClearsWaitingChecks() async {
        reset()
        let controller = SpeedTestLiveActivityController(), attrs = attributes()
        submit(controller, attributes: attrs, at: 0)
        let activity = TestActivity.activities[0]
        FakeActivityStore.suspendNextUpdate = true
        submit(controller, attributes: attrs, at: 1)
        await FakeActivityStore.waitForSuspendedUpdate()
        submit(controller, attributes: attrs, at: 2)
        activity.activityState = .dismissed
        submit(controller, attributes: attrs, at: 3)
        FakeActivityStore.resumeUpdate()
        await drain(controller)
        precondition(activity.updatedContents.map { $0.state.updatedAt } == [origin.addingTimeInterval(1)],
                     "A person's swipe must cancel the waiting sample even while an older update is suspended")
        precondition(TestActivity.activities.count == 1 && activity.activityState == .dismissed)
        precondition(UIApplication.shared.assertions.isEmpty)
        print("PASS: a swipe cancels waiting throughput without recreating the dismissed activity")
    }

    @MainActor
    private static func expirationChecks() async {
        reset()
        let controller = SpeedTestLiveActivityController(), attrs = attributes()
        submit(controller, attributes: attrs, at: 0)
        FakeActivityStore.suspendNextUpdate = true
        submit(controller, attributes: attrs, at: 1)
        await FakeActivityStore.waitForSuspendedUpdate()
        precondition(UIApplication.shared.assertions.count == 1)
        let updateIdentifier = UIApplication.shared.assertions.first!
        let expireUpdate = UIApplication.shared.expirationHandlers[updateIdentifier]!
        expireUpdate()
        expireUpdate()
        precondition(UIApplication.shared.assertions.isEmpty && UIApplication.shared.endedAssertions == [updateIdentifier])
        FakeActivityStore.resumeUpdate()
        await drain(controller)
        precondition(UIApplication.shared.endedAssertions == [updateIdentifier],
                     "A late update must not end an already expired background assertion twice")
        controller.finish(runID: attrs.runID, state: state(at: 2, phase: .completed), immediately: false)
        precondition(UIApplication.shared.assertions.count == 1)
        let expire = UIApplication.shared.expirationHandlers.values.first!
        // Expire before queued ActivityKit calls complete, including a duplicate
        // expiry delivery to prove the production guard is idempotent.
        expire()
        expire()
        precondition(UIApplication.shared.assertions.isEmpty && UIApplication.shared.endedAssertions.count == 2)
        await drain(controller)
        precondition(UIApplication.shared.assertions.isEmpty && UIApplication.shared.endedAssertions.count == 2,
                     "Late ActivityKit completion must not end the expired UIKit assertion a second time")
        precondition(TestActivity.activities[0].content.state.phase == .completed)
        precondition(Set(UIApplication.shared.endedAssertions).count == 2)
        print("PASS: update and completion assertion expiry each ends once; late system completions preserve final content without duplicate release")
    }
}
