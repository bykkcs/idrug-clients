import Foundation
import CryptoKit

public enum ConfigParser {
    public static func inspect(document: [String: Any], index: Int) throws -> ImportedProfile {
        let outbounds = document["outbounds"] as? [[String: Any]] ?? []
        let endpoints = document["endpoints"] as? [[String: Any]] ?? []
        guard !outbounds.isEmpty || !endpoints.isEmpty else {
            throw SubscriptionError.invalid
        }
        
        let hasXrayProtocol = !outbounds.isEmpty && outbounds.allSatisfy { $0["protocol"] != nil && $0["type"] == nil }
        let hasSingBoxType = (!outbounds.isEmpty && outbounds.allSatisfy { $0["type"] != nil && $0["protocol"] == nil }) || (!endpoints.isEmpty && outbounds.isEmpty)
        
        let engine: Engine
        if hasXrayProtocol && !hasSingBoxType {
            guard document["route"] == nil else {
                throw SubscriptionError.invalid
            }
            engine = .xray
        } else if hasSingBoxType && !hasXrayProtocol {
            guard document["routing"] == nil else {
                throw SubscriptionError.invalid
            }
            engine = .singBox
        } else {
            throw SubscriptionError.invalid
        }
        
        var endpointCount = outbounds.filter { o in
            switch engine {
            case .xray:
                let p = o["protocol"] as? String ?? ""
                return !["freedom", "blackhole", "loopback", "dns"].contains(p.lowercased())
            case .singBox:
                let t = o["type"] as? String ?? ""
                return !["direct", "block", "dns", "selector", "urltest"].contains(t.lowercased())
            case .amneziaWg:
                return false
            }
        }.count
        
        if engine == .singBox {
            endpointCount += endpoints.count
        }
        
        guard endpointCount > 0 else {
            throw SubscriptionError.invalid
        }
        
        let hasBalancer: Bool
        switch engine {
        case .xray:
            if let routing = document["routing"] as? [String: Any],
               let balancers = routing["balancers"] as? [[String: Any]], !balancers.isEmpty {
                hasBalancer = true
            } else {
                hasBalancer = false
            }
        case .singBox:
            hasBalancer = outbounds.contains { o in
                let t = o["type"] as? String ?? ""
                return ["selector", "urltest"].contains(t.lowercased())
            }
        case .amneziaWg:
            hasBalancer = false
        }
        
        var name = (document["remarks"] as? String) ?? (document["name"] as? String) ?? ""
        name = cleanLabel(name)
        if name.isEmpty {
            name = "\(engine == .xray ? "Xray" : "sing-box") · \(index + 1)"
        }
        
        var identityDoc = document
        identityDoc.removeValue(forKey: "remarks")
        identityDoc.removeValue(forKey: "name")
        
        let canonicalData = try JSONSerialization.data(withJSONObject: identityDoc, options: [.sortedKeys])
        let hash = SHA256.hash(data: canonicalData)
        let hashHex = hash.map { String(format: "%02x", $0) }.joined()
        let id = "json:\(hashHex)"
        
        let summary = ProfileSummary(
            id: id,
            name: name,
            engine: engine,
            endpointCount: endpointCount,
            hasBalancer: hasBalancer
        )
        
        return ImportedProfile(summary: summary, document: document)
    }
    
    private static func cleanLabel(_ text: String) -> String {
        let filtered = text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let s = String(filtered).prefix(120)
        return s.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }
}
