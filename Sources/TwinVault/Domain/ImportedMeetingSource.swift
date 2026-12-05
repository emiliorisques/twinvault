import Foundation

/// A meeting that was not captured by TwinVault but imported from another
/// note-taking tool's export. Its text is kept as the tool delivered it and is
/// never treated as TwinVault transcript evidence: there is no local audio,
/// no segment timing, and no speaker attribution behind it.
///
/// Stored in its own table (`imported_meeting_sources`) instead of the meeting
/// payload, so a build that predates this type can open and re-save the
/// meeting without silently dropping the imported text.
struct ImportedMeetingSource: Codable, Equatable, Sendable {
    enum Provider: String, Codable, Sendable {
        case granola

        var displayName: String {
            switch self {
            case .granola: "Granola"
            }
        }
    }

    let meetingID: UUID
    let provider: Provider
    /// The provider's own identifier for the note (Granola `document_id`).
    let externalID: String
    let sourceCreatedAt: Date
    let importedAt: Date
    var summaryMarkdown: String
    var ownNotes: String
    var transcriptText: String

    init(
        meetingID: UUID, provider: Provider, externalID: String,
        sourceCreatedAt: Date, importedAt: Date = .now,
        summaryMarkdown: String, ownNotes: String, transcriptText: String
    ) {
        self.meetingID = meetingID
        self.provider = provider
        self.externalID = externalID
        self.sourceCreatedAt = sourceCreatedAt
        self.importedAt = importedAt
        self.summaryMarkdown = summaryMarkdown
        self.ownNotes = ownNotes
        self.transcriptText = transcriptText
    }
}
