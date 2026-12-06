import Foundation

protocol MeetingRepository: Sendable {
    func meetings() async throws -> [Meeting]
    func meeting(id: UUID) async throws -> Meeting?
    func save(_ meeting: Meeting) async throws
    func delete(id: UUID) async throws
    /// Reads the stored meeting, applies `change` and saves the result as
    /// one step, so edits saved meanwhile by someone else are kept. Returns
    /// the saved meeting; throws `MeetingRepositoryError.meetingNotFound`
    /// (saving nothing) when it no longer exists.
    func updateMeeting(
        id: UUID,
        _ change: @Sendable (inout Meeting) throws -> Void
    ) async throws -> Meeting
    func persons() async throws -> [Person]
    func person(id: UUID) async throws -> Person?
    func save(_ person: Person) async throws
    func save(_ person: Person, and meeting: Meeting) async throws
    /// Saves `person` and applies `change` to the stored meeting as one step
    /// (like `updateMeeting`), so what someone else saved on the meeting in
    /// the meantime (the Core sender's receipt) is seen by `change`. Throws
    /// `meetingNotFound` (saving nothing) when the meeting no longer exists.
    func save(
        _ person: Person,
        andUpdateMeeting id: UUID,
        _ change: @Sendable (inout Meeting) throws -> Void
    ) async throws -> Meeting
    func workspaces() async throws -> [Workspace]
    func externalIdentityLinks(workspaceID: UUID) async throws -> [ExternalIdentityLink]
    func save(_ link: ExternalIdentityLink) async throws
    func save(_ person: Person, with link: ExternalIdentityLink) async throws
    /// The only way to change a recording's diarization generation: as one
    /// step, checks that the stored generation is still `expectedGeneration`
    /// (`MeetingRepositoryError.staleDiarization` otherwise, saving nothing),
    /// applies `change` (the new turns) and sets `newGeneration`. An ordinary
    /// save never changes a generation (see `SQLiteMeetingRepository`).
    func acceptDiarization(
        meetingID: UUID,
        recordingID: UUID,
        expectedGeneration: UUID?,
        newGeneration: UUID,
        _ change: @Sendable (inout Meeting) throws -> Void
    ) async throws -> Meeting
}

extension MeetingRepository {
    /// Read-modify-write fallback for simple repositories (tests). The real
    /// repositories override it with a version atomic inside their actor.
    func updateMeeting(
        id: UUID,
        _ change: @Sendable (inout Meeting) throws -> Void
    ) async throws -> Meeting {
        guard var meeting = try await meeting(id: id) else { throw MeetingRepositoryError.meetingNotFound }
        try change(&meeting)
        try await save(meeting)
        return meeting
    }
    /// Fallback for repositories without biometric data (JSON, tests).
    func acceptDiarization(
        meetingID: UUID,
        recordingID: UUID,
        expectedGeneration: UUID?,
        newGeneration: UUID,
        _ change: @Sendable (inout Meeting) throws -> Void
    ) async throws -> Meeting {
        try await updateMeeting(id: meetingID) { meeting in
            guard meeting.diarizationGeneration(for: recordingID) == expectedGeneration else {
                throw MeetingRepositoryError.staleDiarization
            }
            try change(&meeting)
            meeting.setDiarizationGeneration(newGeneration, for: recordingID)
        }
    }
    func persons() async throws -> [Person] { [] }
    func person(id: UUID) async throws -> Person? { nil }
    func save(_ person: Person) async throws {
        throw MeetingRepositoryError.peopleUnsupported
    }
    func save(_ person: Person, and meeting: Meeting) async throws {
        try await save(person)
        try await save(meeting)
    }
    /// Non-atomic fallback for simple repositories (tests); the real ones override it.
    func save(
        _ person: Person,
        andUpdateMeeting id: UUID,
        _ change: @Sendable (inout Meeting) throws -> Void
    ) async throws -> Meeting {
        guard var meeting = try await meeting(id: id) else { throw MeetingRepositoryError.meetingNotFound }
        try change(&meeting)
        try await save(person)
        try await save(meeting)
        return meeting
    }
    func workspaces() async throws -> [Workspace] { [.local] }
    func externalIdentityLinks(workspaceID: UUID) async throws -> [ExternalIdentityLink] { [] }
    func save(_ link: ExternalIdentityLink) async throws {
        throw MeetingRepositoryError.externalIdentityUnsupported
    }
    func save(_ person: Person, with link: ExternalIdentityLink) async throws {
        try await save(person)
        try await save(link)
    }
}

enum MeetingRepositoryError: Error, Equatable {
    case unsupportedSchema(Int)
    case corruptStore
    case peopleUnsupported
    case externalIdentityUnsupported
    case meetingNotFound
    /// The meeting copy (or diarization) is based on a diarization
    /// generation that is no longer the stored one: nothing was saved.
    case staleDiarization
}
