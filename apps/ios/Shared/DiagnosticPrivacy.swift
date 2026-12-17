import Foundation

enum DiagnosticPrivacy {
    // Limit work before regex matching and discard the rest of credential-bearing
    // lines, including quoted values, JSON arrays, and truncated credentials.
    nonisolated private static let patterns: [String] = [
        #"(?i)\b(?:authorization|cookie|set-cookie|(?:access|refresh|auth|id)?[_-]?token|password|passwd|passphrase|psk|secret|key|auth|(?:api|private|public|pre[_-]?shared)[_-]?key|uuid|user(?:name)?|credential|hwid|subscription|endpoint|sni|address|dns|host|server|email|profile|профиль|сервер|пароль|токен)["']?\s*[:=].*"#,
        #"(?i)\b(?:bearer|basic)\s+.*"#,
        #"(?i)\b[a-z][a-z0-9+.-]*://\S*"#,
        #"\S+@\S+"#,
        #"(?<![0-9])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?::[0-9]+)?"#,
        #"(?i)(?<![a-f0-9])(?=[a-f0-9:]*::|(?:[a-f0-9]{1,4}:){3})[a-f0-9:]+(?:%\w+)?"#,
        #"(?i)(?:[\p{L}0-9_-]+\.)+[\p{L}][\p{L}0-9-]*(?::[0-9]+)?"#,
        #"[A-Za-z0-9_+/=-]{20,}"#
    ]

    nonisolated static func clean(_ raw: String) -> String {
        let input = String(decoding: raw.utf8.prefix(2048), as: UTF8.self)
        var line = input.components(separatedBy: CharacterSet.whitespacesAndNewlines
            .union(.controlCharacters)).filter { !$0.isEmpty }.joined(separator: " ")
        for pattern in patterns {
            line = line.replacingOccurrences(of: pattern, with: "[redacted]", options: .regularExpression)
        }
        guard line.utf8.count > 512 else { return line }
        return String(decoding: line.utf8.prefix(507), as: UTF8.self) + "…"
    }
}
