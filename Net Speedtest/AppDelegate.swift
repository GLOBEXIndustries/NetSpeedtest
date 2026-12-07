//
//  AppDelegate.swift
//  Scorpio's Flamethrower
//
//  Created by Ian McHale on 2/23/26.
//

#if os(iOS)
import BackgroundTasks
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        registerBackgroundRefreshTask()
        registerBackgroundProcessingTask()

        DispatchQueue.main.async {
            FlamethrowerManager.shared.restorePersistedBackgroundRunIfNeeded()
            FlamethrowerManager.shared.reconcileLiveActivity()
            FlamethrowerManager.shared.processPendingShortcutCommandsIfNeeded()
        }

        return true
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        DispatchQueue.main.async {
            FlamethrowerManager.shared.restorePersistedBackgroundRunIfNeeded()
            FlamethrowerManager.shared.reconcileLiveActivity()
            FlamethrowerManager.shared.processPendingShortcutCommandsIfNeeded()
        }
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        FlamethrowerManager.shared.applicationDidEnterBackground()
    }

    func applicationWillTerminate(_ application: UIApplication) {
        FlamethrowerManager.shared.applicationWillTerminate()
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        FlamethrowerManager.shared.reconnectBackgroundSessionIfNeeded(identifier: identifier, completionHandler: completionHandler)
    }

    private func registerBackgroundRefreshTask() {
        guard let identifier = FlamethrowerManager.shared.backgroundRefreshTaskIdentifier() else {
            return
        }

        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }

            FlamethrowerManager.shared.handleBackgroundRefreshTask(refreshTask)
        }
    }

    private func registerBackgroundProcessingTask() {
        guard let identifier = FlamethrowerManager.shared.backgroundProcessingTaskIdentifier() else {
            return
        }

        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            guard let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }

            FlamethrowerManager.shared.handleBackgroundProcessingTask(processingTask)
        }
    }
}
#endif
