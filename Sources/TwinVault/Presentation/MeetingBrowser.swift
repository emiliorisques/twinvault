import Foundation
import SwiftUI

// MARK: - Grouping

enum MeetingListGrouping {
    struct Group: Identifiable, Equatable {
        let id: String
        let title: String
        let meetings: [Meeting]
    }

    static let spanish = Locale(identifier: "es_ES")

    /// Upcoming first (soonest first), then today, this week and one group per
    /// month (newest first). Meetings marked as tests are returned apart.
    static func groups(
        _ meetings: [Meeting],
        testIDs: Set<UUID>,
        now: Date = .now,
        calendar baseCalendar: Calendar = .current
    ) -> (groups: [Group], tests: [Meeting]) {
        var calendar = baseCalendar
        calendar.locale = spanish
        calendar.firstWeekday = 2
        let tests = meetings.filter { testIDs.contains($0.id) }.sorted { $0.startDate > $1.startDate }
        let regular = meetings.filter { !testIDs.contains($0.id) }

        let upcoming = regular.filter { $0.startDate > now }.sorted { $0.startDate < $1.startDate }
        let past = regular.filter { $0.startDate <= now }.sorted { $0.startDate > $1.startDate }

        var result: [Group] = []
        if !upcoming.isEmpty { result.append(Group(id: "upcoming", title: "Próximas", meetings: upcoming)) }

        let today = past.filter { calendar.isDate($0.startDate, inSameDayAs: now) }
        if !today.isEmpty { result.append(Group(id: "today", title: "Hoy", meetings: today)) }

        let week = past.filter {
            !calendar.isDate($0.startDate, inSameDayAs: now)
                && calendar.isDate($0.startDate, equalTo: now, toGranularity: .weekOfYear)
        }
        if !week.isEmpty { result.append(Group(id: "week", title: "Esta semana", meetings: week)) }

        let older = past.filter { !calendar.isDate($0.startDate, equalTo: now, toGranularity: .weekOfYear) }
        let formatter = DateFormatter()
        formatter.locale = spanish
        formatter.calendar = calendar
        var monthOrder: [String] = []
        var byMonth: [String: [Meeting]] = [:]
        for meeting in older {
            let parts = calendar.dateComponents([.year, .month], from: meeting.startDate)
            let key = String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
            if byMonth[key] == nil { monthOrder.append(key) }
            byMonth[key, default: []].append(meeting)
        }
        for key in monthOrder {
            let items = byMonth[key]!
            let sameYear = calendar.isDate(items[0].startDate, equalTo: now, toGranularity: .year)
            formatter.setLocalizedDateFormatFromTemplate(sameYear ? "LLLL" : "LLLL yyyy")
            let title = formatter.string(from: items[0].startDate)
            result.append(Group(id: key, title: title.prefix(1).uppercased() + title.dropFirst(), meetings: items))
        }
        return (result, tests)
    }

    /// Case- and accent-insensitive search over title and imported text.
    static func matches(_ meeting: Meeting, query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        func has(_ text: String) -> Bool {
            text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], locale: spanish) != nil
        }
        if has(meeting.title) { return true }
        if meeting.notes.contains(where: { has($0.text) }) { return true }
        if let source = meeting.importedSource {
            return has(source.summaryMarkdown) || has(source.ownNotes) || has(source.transcriptText)
        }
        return meeting.transcriptSegments.contains { has($0.text) }
    }
}

// MARK: - Test meetings

/// Meetings the owner marked as tests. Kept on this Mac only (preferences),
/// never in the vault, and nothing is deleted.
enum TestMeetingPreferences {
    static let key = "testMeetingIDs"

    static func load(_ defaults: UserDefaults = .standard) -> Set<UUID> {
        Set((defaults.stringArray(forKey: key) ?? []).compactMap(UUID.init(uuidString:)))
    }

    static func save(_ ids: Set<UUID>, _ defaults: UserDefaults = .standard) {
        defaults.set(ids.map(\.uuidString).sorted(), forKey: key)
    }
}

// MARK: - Row

enum MeetingOrigin {
    case recorded, imported(ImportedMeetingSource.Provider), upcoming

    init(_ meeting: Meeting, now: Date = .now) {
        if let source = meeting.importedSource { self = .imported(source.provider) }
        else if meeting.startDate > now { self = .upcoming }
        else { self = .recorded }
    }

    var color: Color {
        switch self {
        case .recorded: .green
        case .imported: .purple
        case .upcoming: .blue
        }
    }

    var label: String {
        switch self {
        case .recorded: "Grabada en TwinVault"
        case let .imported(provider): "Importada de \(provider.displayName)"
        case .upcoming: "Próxima"
        }
    }
}

/// Section header in the sidebar: dark and bold so groups read at a glance.
struct SidebarHeader: View {
    let title: String
    var body: some View {
        Text(title)
            .font(.system(size: 12, weight: .bold))
            .foregroundStyle(.primary)
            .textCase(nil)
            .padding(.top, 6)
    }
}

/// One meeting in the sidebar, Mail/Notes style: one bold line for the
/// title (full title on hover), one grey line with time and origin.
struct SidebarRow: View {
    let title: String
    let detail: String
    let color: Color

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle().fill(color).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
        .help(title)
    }
}

struct MeetingRow: View {
    let meeting: Meeting

    var body: some View {
        let origin = MeetingOrigin(meeting)
        var parts = [Self.shortDate(meeting)]
        if let label = MeetingProcessingText.sidebarLabel(meeting.processingState) {
            parts.append(label)
        } else {
            switch origin {
            case let .imported(provider): parts.append(provider.displayName)
            case .recorded: parts.append("TwinVault")
            case .upcoming: break
            }
        }
        return SidebarRow(title: meeting.title, detail: parts.joined(separator: " · "), color: origin.color)
    }

    static func shortDate(_ meeting: Meeting, now: Date = .now) -> String {
        let formatter = DateFormatter()
        formatter.locale = MeetingListGrouping.spanish
        let sameYear = Calendar.current.isDate(meeting.startDate, equalTo: now, toGranularity: .year)
        formatter.setLocalizedDateFormatFromTemplate(sameYear ? "EEE d MMM HH:mm" : "d MMM yyyy")
        var text = formatter.string(from: meeting.startDate)
        if meeting.importedSource == nil, meeting.endDate != nil {
            text += " · \(Int((meeting.duration / 60).rounded())) min"
        }
        return text
    }
}

// MARK: - Markdown

enum MarkdownBlock: Equatable {
    case heading(level: Int, text: String)
    case bullet(indent: Int, text: String)
    case paragraph(String)

    /// Minimal block parser for meeting summaries: ATX headings, "-", "*" or
    /// "•" bullets (two spaces or a tab per indent level) and paragraphs.
    static func parse(_ markdown: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        for rawLine in markdown.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine).replacingOccurrences(of: "\t", with: "  ")
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let hashes = trimmed.prefix { $0 == "#" }.count
            if (1...6).contains(hashes), trimmed.dropFirst(hashes).first == " " {
                blocks.append(.heading(level: hashes, text: trimmed.dropFirst(hashes).trimmingCharacters(in: .whitespaces)))
                continue
            }
            if let marker = trimmed.first, "-*•".contains(marker), trimmed.dropFirst().first == " " {
                let leading = line.prefix { $0 == " " }.count
                blocks.append(.bullet(indent: leading / 2, text: String(trimmed.dropFirst(2))))
                continue
            }
            blocks.append(.paragraph(trimmed))
        }
        return blocks
    }
}

struct MarkdownBlocksView: View {
    let markdown: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(MarkdownBlock.parse(markdown).enumerated()), id: \.offset) { index, block in
                switch block {
                case let .heading(level, text):
                    Text(inline(text))
                        .font(level <= 1 ? .title3.weight(.semibold) : .headline)
                        .padding(.top, index == 0 ? 0 : 10)
                case let .bullet(indent, text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(indent == 0 ? "•" : "◦").foregroundStyle(.secondary)
                        Text(inline(text)).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(indent) * 18)
                case let .paragraph(text):
                    Text(inline(text)).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .textSelection(.enabled)
    }

    private func inline(_ text: String) -> AttributedString {
        (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(text)
    }
}
