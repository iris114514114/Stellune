import ActivityKit

@available(iOS 16.2, *)
struct ConnectionActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var state: String
        var route: String
        var language: String? = nil
    }
}
