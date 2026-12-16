import ActivityKit
import Foundation

struct VPNActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let started: Date
    }
}
