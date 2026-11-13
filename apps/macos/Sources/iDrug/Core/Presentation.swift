import Foundation
import CryptoKit

public enum Presentation {
    public static func countryCode(for name: String) -> String {
        let mapping: [(String, String)] = [
            ("Нидерланд", "nl"),
            ("Герман", "de"),
            ("Финлянд", "fi"),
            ("Франц", "fr"),
            ("США", "us"),
            ("Япони", "jp"),
            ("Москв", "ru"),
            ("Испан", "es"),
            ("Швеци", "se"),
            ("Швейцар", "ch"),
            ("Праг", "cz")
        ]
        for (term, code) in mapping {
            if name.localizedCaseInsensitiveContains(term) {
                return code
            }
        }
        return ""
    }
    
    public static func displayName(for name: String) -> String {
        let code = countryCode(for: name)
        if !code.isEmpty {
            if let range = name.range(of: #"[А-Яа-я].*"#, options: .regularExpression) {
                return String(name[range])
            }
        }
        return name
    }
    
    public static func extractMetadata(source: String, name: String, document: [String: Any]) -> (protocol: String, label: String, key: String, transport: String) {
        var proto = "JSON"
        var address = ""
        var transport = "JSON"
        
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
                let network = (stream?["network"] as? String) ?? ((o["transport"] as? [String: Any])?["type"] as? String) ?? "tcp"
                let security = (stream?["security"] as? String) ?? ""
                if security.isEmpty || security == "none" {
                    transport = network.uppercased()
                } else if security.lowercased() == "reality" {
                    transport = "\(network.uppercased()) · Reality"
                } else {
                    transport = "\(network.uppercased()) · \(security.uppercased())"
                }
            }
        }
        
        let delimiters = [" · ", " | ", " — ", " – "]
        var first = name
        for d in delimiters {
            if let part = first.components(separatedBy: d).first {
                first = part
            }
        }
        
        var words = first.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
        let ignoredKeywords: Set<String> = [
            "xhttp", "splithttp", "tcp", "raw", "ws", "grpc", "httpupgrade",
            "быстрый", "устойчивый", "reality", "tls", "vision"
        ]
        while let last = words.last, ignoredKeywords.contains(last.lowercased()) {
            words.removeLast()
        }
        
        var label = words.joined(separator: " ")
        label = label.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        if name.localizedCaseInsensitiveContains("smart config") || name.localizedCaseInsensitiveContains("smart edge") {
            label = "Smart"
        } else if label.isEmpty {
            label = name
        }
        
        let keyInput = "\(source)\0\(proto.lowercased())\0\(label.lowercased())\0\(address.lowercased())"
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
            // Pick selected one first, else favorite, else first
            let chosen = list.first(where: { $0.selected }) ?? list.first(where: { $0.favorite }) ?? list[0]
            result.append(chosen)
        }
        return result
    }
}
