import Foundation

/// Agenda events the owner chose not to see (6 Dec): one occurrence, or every
/// event with the same title (holidays, «Puente», blocks of personal time).
/// Kept on this Mac only. Hidden events are still available when starting a
/// recording, so nothing is lost by hiding.
struct HiddenAgenda: Equatable, Sendable {
    var eventIDs: Set<String> = []
    /// Normalised titles (see `key(for:)`).
    var titles: Set<String> = []

    static func key(for title: String) -> String {
        title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "es_ES"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    func hides(_ event: UpcomingCalendarEvent) -> Bool {
        eventIDs.contains(event.id) || titles.contains(Self.key(for: event.title))
    }

    var isEmpty: Bool { eventIDs.isEmpty && titles.isEmpty }
}

enum HiddenAgendaPreferences {
    static let idsKey = "hiddenAgendaEventIDs"
    static let titlesKey = "hiddenAgendaTitles"

    static func load(_ defaults: UserDefaults = .standard) -> HiddenAgenda {
        HiddenAgenda(
            eventIDs: Set(defaults.stringArray(forKey: idsKey) ?? []),
            titles: Set(defaults.stringArray(forKey: titlesKey) ?? [])
        )
    }

    static func save(_ hidden: HiddenAgenda, _ defaults: UserDefaults = .standard) {
        defaults.set(hidden.eventIDs.sorted(), forKey: idsKey)
        defaults.set(hidden.titles.sorted(), forKey: titlesKey)
    }
}
