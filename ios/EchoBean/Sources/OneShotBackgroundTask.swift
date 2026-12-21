import Foundation
import os
import UIKit

/// Thread-safe, strictly one-shot `UIBackgroundTaskIdentifier` wrapper.
/// Guarantees that `UIApplication.shared.beginBackgroundTask` / `endBackgroundTask` always run
/// on the main thread and that the OS expiration callback and caller `end()` can never double-end
/// or leak a background assertion across `audioQueue`, `WCSession`, or `CoreBluetooth` queues.
final class OneShotBackgroundTask: @unchecked Sendable {
    private struct State {
        var taskId: UIBackgroundTaskIdentifier = .invalid
        var didExpireOrEnd: Bool = false
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    init(name: String) {
        if Thread.isMainThread {
            beginTaskOnMain(name: name)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.beginTaskOnMain(name: name)
            }
        }
    }

    private func beginTaskOnMain(name: String) {
        let alreadyEnded = lock.withLock { $0.didExpireOrEnd }
        guard !alreadyEnded else { return }

        let taskId = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.end()
        }
        let shouldEndImmediately = lock.withLock { state -> Bool in
            if state.didExpireOrEnd {
                return true
            }
            state.taskId = taskId
            return false
        }
        if shouldEndImmediately && taskId != .invalid {
            UIApplication.shared.endBackgroundTask(taskId)
        }
    }

    func end() {
        let idToEnd = lock.withLock { state -> UIBackgroundTaskIdentifier in
            state.didExpireOrEnd = true
            let existing = state.taskId
            state.taskId = .invalid
            return existing
        }
        guard idToEnd != .invalid else { return }
        Self.endTaskOnMain(idToEnd)
    }

    private static func endTaskOnMain(_ taskId: UIBackgroundTaskIdentifier) {
        if Thread.isMainThread {
            UIApplication.shared.endBackgroundTask(taskId)
        } else {
            DispatchQueue.main.async {
                UIApplication.shared.endBackgroundTask(taskId)
            }
        }
    }

    deinit {
        end()
    }
}
