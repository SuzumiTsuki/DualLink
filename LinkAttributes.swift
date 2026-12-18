import ActivityKit

struct LinkAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var status: String
        var power: String
        var total: Int
    }
}
