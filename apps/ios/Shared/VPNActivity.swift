import ActivityKit
import Foundation

@available(iOS 16.1, *)
struct VPNActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let started: Date
    }
}
