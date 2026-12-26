import Foundation

private extension SupportPayload {
    // Keep the entire JSON object graph and message sorting off the main actor.
    // Only the typed result crosses back to the chat.
    @concurrent static func decode<Value: Sendable>(
        _ data: Data, using parse: @Sendable (ObjectMap) throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        guard let object = try? JSONSerialization.jsonObject(with: data) as? ObjectMap else {
            throw ApiError.invalidResponse
        }
        try Task.checkCancellation()
        do { return try parse(object) }
        catch { throw ApiError.invalidResponse }
    }
}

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

    private func supportData(_ path: String, _ token: String?, _ guest: String?, body: [String: String]? = nil) async throws -> Data {
        let payload = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        return try await request(path: "/api/v1/support/" + path, method: body == nil ? "GET" : "POST",
                                 body: payload, token: token, guestToken: guest)
    }

    func conversation(_ token: String?, _ guest: String?) async throws -> SupportTicket? {
        do {
            let data = try await supportData("conversation", token, guest)
            return try await SupportPayload.decode(data) { try SupportPayload.history($0) }
        } catch ApiError.serverError(404) {
            let index = try await supportData("tickets", token, guest)
            guard let id = try await SupportPayload.decode(index, using: SupportPayload.openTicketID) else { return nil }
            let data = try await supportData("tickets/\(id)?after_id=0", token, guest)
            return try await SupportPayload.decode(data) { try SupportPayload.history($0, expectedID: id) }
        }
    }

    func send(_ text: String, category: String, token: String?, guest: String?, current: UInt64?) async throws -> SupportTicket? {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...4000).contains(message.unicodeScalars.count) else { throw ApiError.invalidInput }
        let body = ["message": message, "category": category]
        let reply: Data
        do {
            reply = try await supportData("messages", token, guest, body: body)
        } catch ApiError.serverError(404) {
            if let current {
                reply = try await supportData("tickets/\(current)/messages", token, guest, body: ["message": message])
            } else {
                reply = try await supportData("tickets", token, guest, body: body)
            }
        }
        guard !reply.isEmpty else { return nil }
        return try await SupportPayload.decode(reply) { object in
            guard let result = SupportPayload.ticket(object), !result.messages.isEmpty else { return nil }
            return result
        }
    }
}
