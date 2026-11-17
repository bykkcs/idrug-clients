import Foundation
import CryptoKit

public struct LocationSection: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let entries: [Entry]
    
    public init(id: String, title: String, entries: [Entry]) {
        self.id = id
        self.title = title
        self.entries = entries
    }
}

public enum Presentation {
    public static func countryCode(for name: String) -> String {
        let emojiMapping: [(String, String)] = [
            ("🇪🇺", "eu"),
            ("🇷🇺", "ru"),
            ("🇫🇮", "fi"),
            ("🇩🇪", "de"),
            ("🇨🇭", "ch"),
            ("🇳🇴", "no"),
            ("🇬🇧", "gb"),
            ("🇧🇬", "bg"),
            ("🇳🇱", "nl"),
            ("🇫🇷", "fr"),
            ("🇺🇸", "us"),
            ("🇯🇵", "jp"),
            ("🇪🇸", "es"),
            ("🇸🇪", "se"),
            ("🇨🇿", "cz"),
            ("🇵🇱", "pl"),
            ("🇹🇷", "tr"),
            ("🇰🇿", "kz")
        ]
        for (emoji, code) in emojiMapping {
            if name.contains(emoji) {
                return code
            }
        }
        
        let textMapping: [(String, String)] = [
            ("Лучший для вас", "eu"),
            ("Best for you", "eu"),
            ("Европ", "eu"),
            ("Нидерланд", "nl"),
            ("Амстердам", "nl"),
            ("Герман", "de"),
            ("Франкфурт", "de"),
            ("Финлянд", "fi"),
            ("Хельсин", "fi"),
            ("Франц", "fr"),
            ("Париж", "fr"),
            ("США", "us"),
            ("Япони", "jp"),
            ("Москв", "ru"),
            ("Росси", "ru"),
            ("Испан", "es"),
            ("Швеци", "se"),
            ("Швейцар", "ch"),
            ("Цюрих", "ch"),
            ("Праг", "cz"),
            ("Чехи", "cz"),
            ("Норвег", "no"),
            ("Осло", "no"),
            ("Лондон", "gb"),
            ("Великобрит", "gb"),
            ("Англи", "gb"),
            ("Болгар", "bg"),
            ("София", "bg"),
            ("Польш", "pl"),
            ("Варшав", "pl"),
            ("Турц", "tr"),
            ("Стамбул", "tr"),
            ("Казахстан", "kz")
        ]
        for (term, code) in textMapping {
            if name.localizedCaseInsensitiveContains(term) {
                return code
            }
        }
        return ""
    }
    
    public static func isSmart(_ entry: Entry) -> Bool {
        return isSmartName(entry.name) || entry.transport.hasPrefix("Auto")
    }
    
    public static func isSmartName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return name.contains("🧠")
            || name.contains("🛟")
            || name.contains("🔀")
            || lower.contains("лучший для вас")
            || lower.contains("best for you")
            || lower.contains("smart config")
            || lower.contains("smart edge")
    }
    
    public static func isAutoRecommended(_ entry: Entry) -> Bool {
        let lower = entry.name.lowercased()
        return lower.contains("лучший для вас")
            || lower.contains("best for you")
            || entry.transport.hasPrefix("Auto")
    }
    
    public static func formatProtocolTransport(for entry: Entry) -> String {
        if entry.protocol.caseInsensitiveCompare("amneziawg") == .orderedSame {
            return "AmneziaWG"
        }
        let proto: String
        switch entry.protocol.lowercased() {
        case "vless": proto = "VLESS"
        case "trojan": proto = "Trojan"
        case "shadowsocks", "ss": proto = "Shadowsocks"
        default: proto = entry.protocol.uppercased()
        }
        let shortTransport: String
        if isAutoRecommended(entry) {
            shortTransport = "Auto"
        } else {
            shortTransport = entry.transport.components(separatedBy: " · ").first ?? entry.transport
        }
        if shortTransport.isEmpty || shortTransport.caseInsensitiveCompare(proto) == .orderedSame {
            return proto
        }
        return "\(proto) · \(shortTransport)"
    }
    
    public static func displayName(for name: String) -> String {
        let meta = extractMetadata(source: "", name: name, document: [:])
        return meta.label
    }
    
    public static func extractMetadata(source: String, name: String, document: [String: Any]) -> (protocol: String, label: String, key: String, transport: String) {
        var proto = "JSON"
        var address = ""
        var transport = "JSON"
        var hasEmbeddedRules = false
        
        let routingDict = document["routing"] as? [String: Any]
        let balancers = routingDict?["balancers"] as? [[String: Any]] ?? []
        let rules = routingDict?["rules"] as? [[String: Any]] ?? []
        let hasBalancer = !balancers.isEmpty
        hasEmbeddedRules = hasBalancer || rules.count > 1
        
        if let outbounds = document["outbounds"] as? [[String: Any]] {
            let nonDirect = outbounds.first { o in
                let p = (o["protocol"] as? String) ?? (o["type"] as? String) ?? ""
                return !["freedom", "blackhole", "dns", "direct", "block"].contains(p.lowercased())
            }
            if let o = nonDirect {
                proto = (o["protocol"] as? String) ?? (o["type"] as? String) ?? "JSON"
                if let settings = o["settings"] as? [String: Any] {
                    if let vnext = settings["vnext"] as? [[String: Any]], let first = vnext.first {
                        address = (first["address"] as? String) ?? ""
                    } else if let servers = settings["servers"] as? [[String: Any]], let first = servers.first {
                        address = (first["address"] as? String) ?? ""
                    }
                } else if let server = o["server"] as? String {
                    address = server
                }
                
                let stream = o["streamSettings"] as? [String: Any]
                let rawNet = hasBalancer ? "Auto" : ((stream?["network"] as? String) ?? ((o["transport"] as? [String: Any])?["type"] as? String) ?? "tcp")
                let netDisplay: String
                switch rawNet.lowercased() {
                case "auto": netDisplay = "Auto"
                case "raw", "tcp": netDisplay = "TCP"
                case "splithttp", "xhttp": netDisplay = "XHTTP"
                default: netDisplay = rawNet.uppercased()
                }
                let security = (stream?["security"] as? String) ?? ""
                if security.isEmpty || security == "none" {
                    transport = netDisplay
                } else if security.lowercased() == "reality" {
                    transport = "\(netDisplay) · Reality"
                } else {
                    transport = "\(netDisplay) · \(security.uppercased())"
                }
            }
        }
        
        let noiseWords: Set<String> = [
            "xhttp", "splithttp", "tcp", "raw", "ws", "websocket", "grpc", "httpupgrade",
            "быстрый", "устойчивый", "reality", "tls", "vision"
        ]
        
        var base = name
        for d in [" | ", " — ", " – "] {
            if let part = base.components(separatedBy: d).first {
                base = part
            }
        }
        
        var parts = base.components(separatedBy: " · ")
        while parts.count > 1 {
            let last = (parts.last ?? "").trimmingCharacters(in: .whitespaces)
            let wordsInLast = last.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
            if !wordsInLast.isEmpty && wordsInLast.allSatisfy({ noiseWords.contains($0.lowercased()) }) {
                parts.removeLast()
            } else {
                break
            }
        }
        let joined = parts.joined(separator: " · ")
        
        var words = joined.components(separatedBy: .whitespaces).filter { w in
            let trimmed = w.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            return !trimmed.isEmpty || w == "·"
        }
        while let last = words.last {
            let cleanLast = last.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).lowercased()
            if noiseWords.contains(cleanLast) {
                words.removeLast()
            } else {
                break
            }
        }
        while words.last == "·" {
            words.removeLast()
        }
        
        var label = words.joined(separator: " ")
        label = label.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            .trimmingCharacters(in: .whitespaces)
        if name.localizedCaseInsensitiveContains("smart config") || name.localizedCaseInsensitiveContains("smart edge") {
            label = "Smart"
        } else if label.isEmpty {
            label = name
        }
        
        let smart = isSmartName(name) || hasBalancer
        let hasApple = name.contains("🍏")
        let discriminator = (smart || hasApple || hasEmbeddedRules)
            ? "\0\(smart ? "smart" : "std")\0\(hasApple ? "apple" : "")\0\(name.trimmingCharacters(in: .whitespacesAndNewlines))"
            : ""
        
        let keyInput = "\(source)\0\(proto.lowercased())\0\(label.lowercased())\0\(address.lowercased())\(discriminator)"
        let hash = SHA256.hash(data: Data(keyInput.utf8))
        let keyHex = hash.map { String(format: "%02x", $0) }.joined()
        
        return (proto, label, keyHex, transport)
    }
    
    public static func groupEntries(_ entries: [Entry]) -> [Entry] {
        var groups: [String: [Entry]] = [:]
        var order: [String] = []
        for entry in entries {
            if groups[entry.locationKey] == nil {
                groups[entry.locationKey] = []
                order.append(entry.locationKey)
            }
            groups[entry.locationKey]?.append(entry)
        }
        
        var result: [Entry] = []
        for key in order {
            guard let list = groups[key] else { continue }
            let chosen = list.first(where: { $0.selected })
                ?? list.first(where: { $0.favorite })
                ?? list.first(where: { $0.transport.hasPrefix("XHTTP") })
                ?? list[0]
            result.append(chosen)
        }
        return result
    }
    
    public static func partitionSections(_ entries: [Entry]) -> [LocationSection] {
        let grouped = groupEntries(entries)
        var smart: [Entry] = []
        var vless: [Entry] = []
        var awg: [Entry] = []
        var trojan: [Entry] = []
        var shadowsocks: [Entry] = []
        var other: [Entry] = []
        
        for entry in grouped {
            if isSmart(entry) {
                smart.append(entry)
            } else if entry.protocol.caseInsensitiveCompare("vless") == .orderedSame {
                vless.append(entry)
            } else if entry.protocol.caseInsensitiveCompare("amneziawg") == .orderedSame {
                awg.append(entry)
            } else if entry.protocol.caseInsensitiveCompare("trojan") == .orderedSame {
                trojan.append(entry)
            } else if entry.protocol.caseInsensitiveCompare("shadowsocks") == .orderedSame
                        || entry.protocol.caseInsensitiveCompare("ss") == .orderedSame {
                shadowsocks.append(entry)
            } else {
                other.append(entry)
            }
        }
        
        // Keep "Лучший для вас" first in Smart, preserving subscription order for the rest
        let autoEntries = smart.filter { isAutoRecommended($0) }
        let nonAutoSmart = smart.filter { !isAutoRecommended($0) }
        smart = autoEntries + nonAutoSmart
        
        var sections: [LocationSection] = []
        if !smart.isEmpty {
            sections.append(LocationSection(id: "smart", title: "Smart", entries: smart))
        }
        if !vless.isEmpty {
            sections.append(LocationSection(id: "vless", title: "VLESS", entries: vless))
        }
        if !awg.isEmpty {
            sections.append(LocationSection(id: "amneziawg", title: "AmneziaWG", entries: awg))
        }
        if !trojan.isEmpty {
            sections.append(LocationSection(id: "trojan", title: "Trojan", entries: trojan))
        }
        if !shadowsocks.isEmpty {
            sections.append(LocationSection(id: "shadowsocks", title: "Shadowsocks", entries: shadowsocks))
        }
        if !other.isEmpty {
            sections.append(LocationSection(id: "other", title: "Другие", entries: other))
        }
        return sections
    }
}
