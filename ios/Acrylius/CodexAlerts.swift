import ActivityKit
import Observation
import UIKit
import UserNotifications

@MainActor @Observable
final class CodexAlerts {
    let keepAlive = CodexKeepAlive()
    private let center = UNUserNotificationCenter.current()
    private let identifier = "codex.session"
    private var activityID: String?
    private var pending: Task<Void, Never>?
    private var renewal: Task<Void, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var background = false
    private(set) var enabled = UserDefaults.standard.bool(forKey: "codexNotifications") {
        didSet { UserDefaults.standard.set(enabled, forKey: "codexNotifications") }
    }

    init() {
        pending = Task.detached {
            for old in Activity<CodexActivity>.activities {
                await old.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    func toggle() async {
        if enabled {
            enabled = false
            clearNotifications()
        } else {
            enabled = (try? await center.requestAuthorization(options: [.alert, .sound])) == true
        }
    }

    func enterBackground(_ sessions: CodexSessions) {
        background = true
        if let progress = sessions.progress, !progress.finished {
            update(progress, notify: false)
        }
    }

    func enterForeground(_ sessions: CodexSessions) {
        keepAlive.refresh()
        guard background else { return }
        background = false
        clearNotifications()
        if let progress = sessions.progress, !progress.finished {
            update(progress, notify: false)
            sessions.read()
        }
    }

    private func finishBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func clearNotifications() {
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    func update(_ progress: CodexProgress?, notify: Bool) {
        renewal?.cancel()
        if background && keepAlive.active && progress == .working {
            renewal = Task { [weak self] in
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self, self.background, self.keepAlive.active else { return }
                self.update(.working, notify: false)
            }
        }
        let previous = pending
        let alert = background && enabled && notify
        pending = Task {
            await previous?.value
            await publish(progress, alert: alert)
        }
    }

    private nonisolated static func activity(withID id: String?) -> sending Activity<CodexActivity>? {
        guard let id else { return nil }
        return Activity<CodexActivity>.activities.first { $0.id == id }
    }

    private func publish(_ progress: CodexProgress?, alert: Bool) async {
        defer { if progress != .working { finishBackgroundTask() } }
        let activity = Self.activity(withID: activityID)
        guard let progress else {
            activityID = nil
            await activity?.end(nil, dismissalPolicy: .immediate)
            clearNotifications()
            return
        }
        if progress == .working && !background && backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Codex reply") { [weak self] in
                self?.finishBackgroundTask()
            }
        }
        let content = ActivityContent(
            state: CodexActivity.ContentState(progress: progress, updated: Date()),
            staleDate: background && !progress.finished ? Date().addingTimeInterval(keepAlive.active ? 90 : 30) : nil
        )
        if activityID != nil {
            if progress.finished {
                activityID = nil
                await activity?.end(content, dismissalPolicy: .after(Date().addingTimeInterval(15)))
            } else {
                await activity?.update(content)
            }
        } else if !background, !progress.finished, ActivityAuthorizationInfo().areActivitiesEnabled {
            activityID = try? Activity.request(attributes: CodexActivity(), content: content, pushType: nil).id
        }

        if background && enabled && alert {
            let message = UNMutableNotificationContent()
            message.title = String(localized: "Codex")
            message.body = progress.label
            message.sound = .default
            try? await center.add(UNNotificationRequest(identifier: identifier, content: message, trigger: nil))
        }
    }
}
