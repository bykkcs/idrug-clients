import Foundation

extension ApiClient {
    public func getSupportGuestSession(previous: String?) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: [:])
        let data = try await request(path: "/api/v1/support/guest-session", method: "POST", body: body, guestToken: previous)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["token"] as? String, !token.isEmpty else {
            throw ApiError.invalidResponse
        }
        return token
    }

    private func supportJSON(_ path: String, _ token: String?, _ guest: String?, body: [String: String]? = nil) async throws -> ObjectMap {
        let payload = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        let data = try await request(path: "/api/v1/support/" + path, method: body == nil ? "GET" : "POST", body: payload, token: token, guestToken: guest)
        if data.isEmpty && body != nil { return [:] }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? ObjectMap else { throw ApiError.invalidResponse }
        return json
    }

    func conversation(_ token: String?, _ guest: String?) async throws -> SupportTicket? {
        do {
            let obj = try await supportJSON("conversation", token, guest)
            if obj["conversation"] is NSNull { return nil }
            return SupportPayload.ticket(obj)
        } catch ApiError.serverError(404) {
            let obj = try await supportJSON("tickets", token, guest)
            let rows = obj["tickets"] as? [ObjectMap] ?? []
            guard let active = rows.lazy.compactMap(SupportPayload.ticket).first(where: { $0.status == "open" }) else { return nil }
            let full = try await supportJSON("tickets/\(active.id)?after_id=0", token, guest)
            return SupportPayload.ticket(full) ?? active
        }
    }

    func send(_ text: String, category: String, token: String?, guest: String?, current: UInt64?) async throws -> SupportTicket? {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...4000).contains(message.unicodeScalars.count) else { throw ApiError.invalidInput }
        let body = ["message": message, "category": category]
        let reply: ObjectMap
        do {
            reply = try await supportJSON("messages", token, guest, body: body)
        } catch ApiError.serverError(404) {
            if let current {
                reply = try await supportJSON("tickets/\(current)/messages", token, guest, body: ["message": message])
            } else {
                reply = try await supportJSON("tickets", token, guest, body: body)
            }
        }
        guard let result = SupportPayload.ticket(reply), !result.messages.isEmpty else { return nil }
        return result
    }
}
