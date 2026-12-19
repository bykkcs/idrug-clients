import Foundation

struct AccountLinks: Equatable, Sendable {
    var email = ""
    var google = false
    var telegram = false

    init() {}

    init(_ response: ObjectMap) {
        let user = response["user"] as? ObjectMap ?? [:]
        let provider = (user["auth_provider"] ?? response["auth_provider"]) as? String
        email = user["email"] as? String ?? ""
        google = !email.isEmpty || provider?.lowercased().contains("google") == true
        telegram = (response["telegram"] as? ObjectMap)?["linked"] as? Bool == true
    }
}

/// A response replaces all displayed fields together. Tokens, subscription
/// links and the full response dictionary never become part of published UI state.
struct AccountSnapshot: Equatable, Sendable {
    var signedIn: Bool
    var name = ""
    var photo: URL?
    var links = AccountLinks()
    var subscriptionStatus = ""
    var daysLeft: Int?
    var expiry = ""
    var prices = [UInt32: Int]()

    init(signedIn: Bool) { self.signedIn = signedIn }

    init(_ response: ObjectMap) {
        signedIn = true
        links = AccountLinks(response)
        let user = response["user"] as? ObjectMap
        name = [user?["first_name"], user?["username"]]
            .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? "iDrug"
        let avatar = (user?["photo_url"] ?? user?["avatar_url"]) as? String ?? ""
        photo = AccountResponse.webURL(avatar)
        for (key, value) in response["prices"] as? [String: Int] ?? [:] {
            if let days = UInt32(key), days > 0, value >= 0 { prices[days] = value }
        }
        let subscription = response["subscription"] as? ObjectMap
        subscriptionStatus = subscription?["status"] as? String ?? ""
        daysLeft = subscription?["days_left"] as? Int
        expiry = subscription?["expires_at"] as? String ?? ""
    }
}

struct AccountDevice: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let osName: String
    let seen: String
}

struct DeviceInventory: Equatable, Sendable {
    let limit: Int?
    let count: Int?
    let devices: [AccountDevice]

    init(_ response: ObjectMap = [:]) {
        limit = response["limit"] as? Int
        count = response["used"] as? Int
        var seen = Set<String>()
        devices = (response["devices"] as? [ObjectMap] ?? []).compactMap { row in
            guard let id = row["id"] as? String, !id.isEmpty, let name = row["name"] as? String,
                  seen.insert(id).inserted else { return nil }
            return AccountDevice(id: id, name: name, osName: row["os"] as? String ?? "",
                                 seen: row["last_used_at"] as? String ?? "")
        }
    }
}
