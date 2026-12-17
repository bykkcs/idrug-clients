import ActivityKit
import UIKit

@MainActor final class LiveStatus {
    private var last: Date?
    private var pending: Task<Void, Never>?
    private var cleaned = false

    @available(iOS 16.2, *)
    private nonisolated static func dismiss(_ id: String) async {
        for item in Activity<VPNActivity>.activities where item.id == id {
            await item.end(nil, dismissalPolicy: .immediate)
        }
    }

    func sync(start: Date?, enabled: Bool, force: Bool = false) {
        guard #available(iOS 16.2, *) else { return }
        let session = enabled ? start : nil
        guard !cleaned || last != session || force else { return }
        cleaned = true
        last = session
        pending?.cancel()
        pending = Task {
            for item in Activity<VPNActivity>.activities {
                if Task.isCancelled { return }
                if item.content.state.started != session || item.content.state.started.addingTimeInterval(10) <= Date() {
                    await Self.dismiss(item.id)
                }
            }
            guard !Task.isCancelled, let session else { return }
            let deadline = session.addingTimeInterval(10)
            guard deadline > Date(), ActivityAuthorizationInfo().areActivitiesEnabled else { return }
            let activityID: String
            if let current = Activity<VPNActivity>.activities.first(where: { $0.content.state.started == session }) {
                activityID = current.id
            } else {
                guard UIApplication.shared.applicationState == .active else { return }
                let content = ActivityContent<VPNActivity.ContentState>(state: .init(started: session), staleDate: deadline)
                guard let created = try? Activity.request(attributes: VPNActivity(), content: content, pushType: nil) else { return }
                activityID = created.id
            }
            let background = UIApplication.shared.beginBackgroundTask(withName: "VPN confirmation") { [weak self] in
                Task { @MainActor in self?.pending?.cancel() }
            }
            defer {
                if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            }
            try? await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
            if !Task.isCancelled || self.last != session || Date() >= deadline {
                await Self.dismiss(activityID)
            }
        }
    }
}
