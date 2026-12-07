// Minimal platform surface for testing controller decisions. No widget rendering
// or ActivityKit behavior is claimed by these in-memory stand-ins.
private let testDefaultsSuite = "netspeedtest-live-activity-controller-" + UUID().uuidString
private let testDefaults = UserDefaults(suiteName: testDefaultsSuite)!

private protocol ActivityAttributes {
    associatedtype ContentState: Codable & Hashable
}
extension SpeedTestActivityAttributes: ActivityAttributes {}

private struct ActivityContent<State> {
    let state: State
    let staleDate: Date?
    let relevanceScore: Double
    init(state: State, staleDate: Date?, relevanceScore: Double = 0) {
        self.state = state
        self.staleDate = staleDate
        self.relevanceScore = relevanceScore
    }
}

private enum ActivityState { case active, stale, ended, dismissed }
private enum ActivityPushType { case token }
private enum ActivityUIDismissalPolicy { case immediate, after(Date) }

private enum FakeActivityStore {
    struct Event: Equatable {
        let kind: String
        let activityID: String
    }
    static var all: [AnyObject] = []
    static var events: [Event] = []
    static var activityEnumerationCount = 0
    static var authorized = true
    static var suspendNextUpdate = false
    static var suspendedUpdate: CheckedContinuation<Void, Never>?
    static var suspensionWaiter: CheckedContinuation<Void, Never>?

    static func waitForSuspendedUpdate() async {
        guard suspendedUpdate == nil else { return }
        await withCheckedContinuation { suspensionWaiter = $0 }
    }

    static func resumeUpdate() {
        let continuation = suspendedUpdate
        suspendedUpdate = nil
        continuation?.resume()
    }
}

private struct ActivityAuthorizationInfo {
    var areActivitiesEnabled: Bool { FakeActivityStore.authorized }
}

private final class Activity<Attributes: ActivityAttributes>: @unchecked Sendable {
    static var activities: [Activity<Attributes>] {
        FakeActivityStore.activityEnumerationCount += 1
        return FakeActivityStore.all.compactMap { $0 as? Activity<Attributes> }
    }
    let id = UUID().uuidString
    let attributes: Attributes
    var activityState: ActivityState = .active
    var content: ActivityContent<Attributes.ContentState>
    var updatedContents: [ActivityContent<Attributes.ContentState>] = []
    var endPolicies: [ActivityUIDismissalPolicy] = []

    private init(attributes: Attributes, content: ActivityContent<Attributes.ContentState>) {
        self.attributes = attributes
        self.content = content
    }
    static func request(attributes: Attributes, content: ActivityContent<Attributes.ContentState>,
                        pushType: ActivityPushType?) throws -> Activity<Attributes> {
        let activity = Activity(attributes: attributes, content: content)
        FakeActivityStore.all.append(activity)
        FakeActivityStore.events.append(.init(kind: "request", activityID: activity.id))
        return activity
    }
    func update(_ content: ActivityContent<Attributes.ContentState>) async {
        // Suspend like a real system call so queue ordering is exercised.
        await Task.yield()
        if FakeActivityStore.suspendNextUpdate {
            FakeActivityStore.suspendNextUpdate = false
            await withCheckedContinuation { continuation in
                FakeActivityStore.suspendedUpdate = continuation
                FakeActivityStore.suspensionWaiter?.resume()
                FakeActivityStore.suspensionWaiter = nil
            }
        }
        self.content = content
        updatedContents.append(content)
        FakeActivityStore.events.append(.init(kind: "update", activityID: id))
    }
    func end(_ content: ActivityContent<Attributes.ContentState>?, dismissalPolicy: ActivityUIDismissalPolicy) async {
        await Task.yield()
        if let content { self.content = content }
        endPolicies.append(dismissalPolicy)
        activityState = .ended
        FakeActivityStore.events.append(.init(kind: "end", activityID: id))
    }
}

private struct UIBackgroundTaskIdentifier: Hashable {
    let rawValue: Int
    static let invalid = Self(rawValue: -1)
}

private final class UIApplication {
    enum State { case active, background }
    static let shared = UIApplication()
    var applicationState: State = .active
    var assertions: Set<UIBackgroundTaskIdentifier> = []
    var expirationHandlers: [UIBackgroundTaskIdentifier: () -> Void] = [:]
    var endedAssertions: [UIBackgroundTaskIdentifier] = []
    var assertionNames: [UIBackgroundTaskIdentifier: String] = [:]
    private var nextAssertion = 0
    func beginBackgroundTask(withName name: String, expirationHandler: (() -> Void)? = nil) -> UIBackgroundTaskIdentifier {
        nextAssertion += 1
        let identifier = UIBackgroundTaskIdentifier(rawValue: nextAssertion)
        assertions.insert(identifier)
        assertionNames[identifier] = name
        expirationHandlers[identifier] = expirationHandler
        return identifier
    }
    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
        assertions.remove(identifier)
        expirationHandlers.removeValue(forKey: identifier)
        endedAssertions.append(identifier)
    }
}
