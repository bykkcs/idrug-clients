import ActivityKit
import UIKit

@MainActor final class LiveStatus {
    private var lastRequest: Date?
    private var refreshAfter = Date.distantPast
    private var pending: Task<Void, Never>?

    func sync(start: Date?, enabled: Bool, force: Bool = false) {
        let session = enabled ? start : nil
        guard force || session != lastRequest || (session != nil && Date() >= refreshAfter) else { return }
        if session == nil { lastCreated = nil }
        lastRequest = session
        refreshAfter = Date().addingTimeInterval(60)
        pending?.cancel()
        pending = Task {
            var existing: Activity<VPNActivity>?
            for item in Activity<VPNActivity>.activities {
                if Task.isCancelled { return }
                if existing == nil, item.content.state.started == session {
                    existing = item
                } else {
                    await item.end(nil, dismissalPolicy: .immediate)
                }
            }
            guard !Task.isCancelled, let session,
                  ActivityAuthorizationInfo().areActivitiesEnabled else { return }
            // No provider data on the lock screen. Never claim a fresh status indefinitely.
            let content = ActivityContent<VPNActivity.ContentState>(
                state: .init(started: session), staleDate: Date().addingTimeInterval(180))
            if let existing {
                await existing.update(content)
            } else if UIApplication.shared.applicationState == .active,
                      lastCreated != session {
                do {
                    _ = try Activity.request(attributes: VPNActivity(), content: content, pushType: nil)
                    lastCreated = session
                } catch {
                    refreshAfter = Date().addingTimeInterval(60)
                }
            }
        }
    }
    private var lastCreated: Date?
}
