/// A sheet stays bound to its initial account (including a confirmed guest).
/// A temporary Keychain failure must neither switch identities nor allow a POST.
struct SupportChatSession: Equatable, Sendable {
    enum Issue: Equatable, Sendable {
        case history, unconfirmedSend, changedAccount, expiredAccount, expiredGuest
    }

    private(set) var owner: String?
    private(set) var resolved = false
    private(set) var unavailable = false
    private(set) var issue: Issue?

    var invalid: Bool { issue == .changedAccount || issue == .expiredAccount }
    var needsSendCheck: Bool { issue == .unconfirmedSend }
    var canSend: Bool { resolved && !unavailable && !invalid && !needsSendCheck && issue != .expiredGuest }

    mutating func verifyOwner(read: () throws -> String?) -> Bool {
        guard !invalid else { return false }
        let current: String?
        do {
            current = try read()
        } catch {
            unavailable = true
            historyFailed()
            return false
        }
        unavailable = false
        if !resolved {
            owner = current
            resolved = true
        } else if current != owner {
            issue = .changedAccount
            return false
        }
        return true
    }

    mutating func historyFailed() {
        if issue == nil { issue = .history }
    }

    mutating func sendFailed() {
        if !invalid { issue = .unconfirmedSend }
    }

    mutating func expire() {
        if !invalid { issue = owner == nil ? .expiredGuest : .expiredAccount }
    }

    mutating func historyReceived(manual: Bool) {
        guard resolved, !unavailable, !invalid else { return }
        // A poll can repair a failed read. Only an explicit history check
        // can unlock sending after a POST with an unknown result.
        if issue == .history || manual { issue = nil }
    }
}
