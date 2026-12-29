import Foundation

// MARK: - Widget Shared Constants

enum WidgetConstants {
    static let appGroupId = "group.com.neus.lampbible"
    static let widgetPlanDataKey = "widgetPlanData"
    static let widgetAvailablePlansKey = "widgetAvailablePlans"
    static let widgetAvailableAppsKey = "widgetAvailableApps"
}

// MARK: - Widget Data Models (shared between main app and widget)

struct WidgetPlanData: Codable {
    let planId: String
    let planName: String
    let date: Date
    let readings: [WidgetReading]

    var completedCount: Int {
        readings.filter(\.isCompleted).count
    }

    var totalReadingTime: Int {
        readings.reduce(0) { $0 + $1.readingTime }
    }
}

extension WidgetPlanData {
    /// An older version saved the plan's ID here and not in its readings.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let planId = try values.decode(String.self, forKey: .planId)
        self.init(
            planId: planId, planName: try values.decode(String.self, forKey: .planName),
            date: try values.decode(Date.self, forKey: .date),
            readings: try values.decode([WidgetReading].self, forKey: .readings).map {
                var reading = $0
                reading.planId = reading.planId ?? planId
                return reading
            }
        )
    }
}

struct WidgetReading: Codable, Identifiable {
    let id: String
    let description: String
    let sv: Int
    let ev: Int
    let readingTime: Int
    let genre: String
    let isCompleted: Bool
    /// Nil in what an older version of the app saved, until it is read with
    /// its plan.
    var planId: String?

    var deepLinkURL: URL? { link(external: false) }

    var externalAppDeepLinkURL: URL? { link(external: true) }

    private func link(external: Bool) -> URL? {
        var components = URLComponents()
        components.scheme = "lampbible"
        components.host = "reading"
        components.path = "/\(sv)/\(ev)"
        let query = (external ? [URLQueryItem(name: "external", value: "1")] : [])
            + (planId.map { PlanReadingLink(planID: $0, readingID: id).queryItems } ?? [])
        components.queryItems = query.isEmpty ? nil : query
        return components.url
    }
}

/// Which plan's reading a link to a passage is for. Two plans, or two
/// readings of one day, can start at the same verse.
struct PlanReadingLink: Equatable {
    let planID: String
    let readingID: String?

    init(planID: String, readingID: String?) {
        self.planID = planID
        self.readingID = readingID
    }

    /// Nil for a link that names no plan.
    init?(_ url: URL) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        guard let plan = value("plan") else { return nil }
        self.init(planID: plan, readingID: value("reading"))
    }

    var queryItems: [URLQueryItem] {
        [URLQueryItem(name: "plan", value: planID)]
            + (readingID.map { [URLQueryItem(name: "reading", value: $0)] } ?? [])
    }
}

struct WidgetAvailablePlan: Codable, Identifiable {
    let id: String
    let name: String
}

struct WidgetAvailableApp: Codable, Identifiable {
    var id: String { name }
    let name: String
    let scheme: String
}
