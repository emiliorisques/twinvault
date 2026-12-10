import Foundation
import XCTest
@testable import TwinVault

/// Phase 3 (10 Dec): automatic vocabulary per meeting and the event check at
/// Stop. Synthetic names and events only.
final class MeetingVocabularyTests: XCTestCase {
    private let day = Date(timeIntervalSince1970: 1_797_000_000) // fixed reference

    // MARK: Vocabulary

    func testVocabularyOrderDedupeAndSourceCounts() {
        let result = MeetingVocabularyBuilder.build(MeetingVocabularyBuilder.Input(
            personNames: ["Nuria Gómez"],
            calendarAttendeeNames: ["Vicente Atienza", "nuria gomez"],
            attendeeEmails: ["nuria@acme-labs.co.uk", "someone@gmail.com", "emilio@themothertrees.com", "pere@fundacio.cat",
                             "other@acme-labs.co.uk"],
            title: "Jornada Demo Day 15 de desembre",
            location: "Pier 01, Barcelona\nhttps://teams.microsoft.com/l/meetup-join/abc",
            templateItems: ["Preparar la demo de ChatGPT"],
            manualTerms: ["Cambra", "ACME LABS"]
        ))
        XCTAssertEqual(result.terms, [
            "Nuria Gómez", "Vicente Atienza", "Acme Labs", "Fundacio", "Pier 01", "Barcelona",
            "Jornada Demo Day", "ChatGPT", "Cambra"
        ])
        XCTAssertFalse(result.isTruncated)
        XCTAssertEqual(result.sourceCounts[.people], 2)
        XCTAssertEqual(result.sourceCounts[.organizations], 2)
        XCTAssertEqual(result.sourceCounts[.location], 2)
        XCTAssertEqual(result.sourceCounts[.title], 1)
        XCTAssertEqual(result.sourceCounts[.template], 1)
        XCTAssertEqual(result.sourceCounts[.manual], 1)
        XCTAssertEqual(result.parameters["vocabularyPeople"], "2")
        XCTAssertEqual(result.parameters["vocabularyManual"], "1")
    }

    func testVocabularyIsCappedAtTheProviderLimitKeepingPeopleFirst() {
        let people = (1...5).map { "Persona Número \($0)" }
        let manual = (1...20).map { "Término \($0)" }
        let result = MeetingVocabularyBuilder.build(MeetingVocabularyBuilder.Input(
            personNames: people, attendeeEmails: ["a@acme.com"], title: "Revisión con Acme", manualTerms: manual
        ))
        XCTAssertEqual(result.terms.count, ContextualVocabulary.maximumTerms)
        XCTAssertEqual(Array(result.terms.prefix(6)), people + ["Acme"])
        XCTAssertTrue(result.isTruncated)
        XCTAssertEqual(result.candidateCount, 5 + 1 + 20) // «Acme» of the title is a duplicate
        XCTAssertEqual(MeetingVocabularyBuilder.build(.init(manualTerms: manual), limit: 3).terms, Array(manual.prefix(3)))
        // Deterministic.
        XCTAssertEqual(result, MeetingVocabularyBuilder.build(MeetingVocabularyBuilder.Input(
            personNames: people, attendeeEmails: ["a@acme.com"], title: "Revisión con Acme", manualTerms: manual
        )))
    }

    func testGenericAndInternalDomainsGiveNoOrganization() {
        let organizations = MeetingVocabularyBuilder.organizations(
            fromEmails: ["a@gmail.com", "b@outlook.com", "c@hotmail.es", "d@icloud.com", "e@themothertrees.com",
                         "not-an-email", "f@sub.bigcorp.com"],
            internalDomains: AttendeeEmail.defaultInternalDomains
        )
        XCTAssertEqual(organizations, ["Bigcorp"])
    }

    func testTitleProperNouns() {
        XCTAssertEqual(MeetingVocabularyBuilder.properNouns(in: "Jornada Demo Day 15 de desembre"), ["Jornada Demo Day"])
        XCTAssertEqual(MeetingVocabularyBuilder.properNouns(in: "Cambra alignment"), [])
        XCTAssertEqual(MeetingVocabularyBuilder.properNouns(in: "Reunión con Fira de Barcelona sobre Q4"), ["Fira de Barcelona", "Q4"])
        XCTAssertEqual(MeetingVocabularyBuilder.properNouns(in: "ChatGPT y los datos"), ["ChatGPT"])
    }

    // MARK: Event check at Stop

    private func candidate(
        _ title: String, from start: TimeInterval, to end: TimeInterval,
        attendees: [String] = [], emails: [String] = [], location: String? = nil
    ) -> CalendarEventSelector.Candidate {
        CalendarEventSelector.Candidate(
            title: title, startDate: day.addingTimeInterval(start), endDate: day.addingTimeInterval(end),
            isAllDay: false, attendeeNames: attendees, attendeeEmails: emails, location: location
        )
    }

    private let hour: TimeInterval = 3_600

    func testThresholdsAreTheAgreedConstants() {
        XCTAssertEqual(CalendarEventRelinkAdvisor.wellCoveredShare, 0.6)
        XCTAssertEqual(CalendarEventRelinkAdvisor.minimumCandidateShare, 0.5)
        XCTAssertEqual(CalendarEventRelinkAdvisor.minimumImprovement, 0.25)
        XCTAssertEqual(CalendarEventRelinkAdvisor.attendeeImprovement, 0.1)
        XCTAssertEqual(CalendarEventRelinkAdvisor.minimumRecordingDuration, 300)
    }

    func testSuggestsTheEventThatOverlapsTheRecordingMuchBetter() {
        // 9:30–10:00 block chosen; the recording ran 9:58–11:00; the real
        // meeting was 10:00–11:00 with attendees and a location.
        let block = candidate("Cambra alignment", from: 9.5 * hour, to: 10 * hour)
        let demo = candidate("Jornada Demo Day 15 de desembre", from: 10 * hour, to: 11 * hour,
                             attendees: ["Nuria Gómez", "Vicente Atienza"], location: "Pier 01")
        let lunch = candidate("Comida", from: 13 * hour, to: 14 * hour)
        let suggestion = CalendarEventRelinkAdvisor.suggestion(
            recordingStart: day.addingTimeInterval(9 * hour + 58 * 60),
            recordingEnd: day.addingTimeInterval(11 * hour),
            chosen: MeetingCalendarEvent(block),
            candidates: [block, demo, lunch]
        )
        XCTAssertEqual(suggestion?.title, demo.title)
    }

    func testNoSuggestionWhenTheChosenEventAlreadyOverlapsWell() {
        let demo = candidate("Demo Day", from: 10 * hour, to: 11 * hour, attendees: ["Nuria Gómez"])
        let overlapping = candidate("Follow-up", from: 10.5 * hour, to: 11.5 * hour, attendees: ["Pere"])
        XCTAssertNil(CalendarEventRelinkAdvisor.suggestion(
            recordingStart: day.addingTimeInterval(10 * hour + 120),
            recordingEnd: day.addingTimeInterval(10 * hour + 55 * 60),
            chosen: MeetingCalendarEvent(demo),
            candidates: [demo, overlapping]
        ))
        // Too short a recording is not checked at all.
        XCTAssertNil(CalendarEventRelinkAdvisor.suggestion(
            recordingStart: day.addingTimeInterval(10 * hour),
            recordingEnd: day.addingTimeInterval(10 * hour + 120),
            chosen: nil,
            candidates: [demo]
        ))
    }

    func testAttendeesTipTheBalanceOnlyWithASmallerMargin() {
        // Chosen block without attendees covers 45 %; another event with
        // attendees covers 60 %: +0.15 is enough only because of attendees.
        let block = candidate("Bloque", from: 0, to: 0.45 * hour)
        let withPeople = candidate("Reunión con Acme", from: 0.4 * hour, to: 1 * hour, emails: ["a@acme.com"])
        let withoutPeople = candidate("Otro bloque", from: 0.4 * hour, to: 1 * hour)
        let start = day, end = day.addingTimeInterval(hour)
        XCTAssertEqual(CalendarEventRelinkAdvisor.suggestion(
            recordingStart: start, recordingEnd: end, chosen: MeetingCalendarEvent(block), candidates: [block, withPeople]
        )?.title, "Reunión con Acme")
        XCTAssertNil(CalendarEventRelinkAdvisor.suggestion(
            recordingStart: start, recordingEnd: end, chosen: MeetingCalendarEvent(block), candidates: [block, withoutPeople]
        ))
    }

    // MARK: Applying the change

    private func recordedMeeting() -> Meeting {
        var meeting = reviewFixture()
        meeting.processingState = .readyForReview(warnings: [])
        meeting.title = "Cambra alignment"
        meeting.calendarEvent = MeetingCalendarEvent(
            title: "Cambra alignment", startDate: day.addingTimeInterval(9.5 * hour),
            endDate: day.addingTimeInterval(10 * hour), attendeeNames: ["Sala Cambra"]
        )
        meeting.contextTerms = ["Sala Cambra", "ACME"]
        meeting.attendeeEmails = ["old@example.org"]
        return meeting
    }

    func testRelinkUpdatesTitleAttendeesEmailsAndFingerprints() throws {
        var meeting = recordedMeeting()
        let nuria = Person(displayName: "Nuria Gómez")
        let demo = candidate("Jornada Demo Day 15 de desembre", from: 10 * hour, to: 11 * hour,
                             attendees: ["Nuria Gomez", "Vicente Atienza"],
                             emails: ["Nuria@Acme-Labs.com", "vicente@fundacio.cat"], location: "Pier 01")
        let before = (meeting.reviewableContentFingerprint, meeting.publishablePayloadFingerprint)

        let transcribed = try meeting.relink(to: demo, persons: [nuria], at: day)

        XCTAssertTrue(transcribed)
        XCTAssertEqual(meeting.title, "Jornada Demo Day 15 de desembre")
        XCTAssertEqual(meeting.calendarEvent?.attendeeNames, ["Nuria Gomez", "Vicente Atienza"])
        XCTAssertEqual(meeting.calendarEvent?.location, "Pier 01")
        XCTAssertEqual(meeting.attendeeEmails, ["nuria@acme-labs.com", "vicente@fundacio.cat"])
        XCTAssertEqual(meeting.plannedAttendeePersonIDs, [nuria.id])
        XCTAssertEqual(meeting.contextTerms, ["ACME"])
        XCTAssertNotEqual(meeting.reviewableContentFingerprint, before.0)
        XCTAssertNotEqual(meeting.publishablePayloadFingerprint, before.1)
    }

    func testRelinkIsRefusedOnApprovedMeetings() throws {
        var meeting = recordedMeeting()
        try meeting.approve()
        let snapshot = meeting
        XCTAssertThrowsError(try meeting.relink(to: candidate("Otro", from: 0, to: hour), persons: [])) {
            XCTAssertEqual($0 as? MeetingRelinkError, .approved)
        }
        XCTAssertEqual(meeting, snapshot)
    }

    @MainActor
    func testAppModelRelinkSavesTheChangeAndExplainsTheOldTranscript() async throws {
        let repository = VocabularyTestRepository()
        let meeting = recordedMeeting()
        await repository.save(meeting)
        let model = makeModel(repository: repository)
        await model.load()

        let saved = await model.relinkMeeting(
            meetingID: meeting.id,
            to: candidate("Jornada Demo Day", from: 10 * hour, to: 11 * hour, emails: ["nuria@acme-labs.com"])
        )

        XCTAssertTrue(saved)
        let storedOptional = await repository.meeting(id: meeting.id)
        let stored = try XCTUnwrap(storedOptional)
        XCTAssertEqual(stored.title, "Jornada Demo Day")
        XCTAssertEqual(stored.attendeeEmails, ["nuria@acme-labs.com"])
        XCTAssertTrue(model.calendarRelinkNotices[meeting.id]?.contains("vuelves a transcribir") == true)
    }

    @MainActor
    func testAppModelRelinkIsRefusedOnApprovedMeetings() async throws {
        let repository = VocabularyTestRepository()
        var meeting = recordedMeeting()
        try meeting.approve()
        await repository.save(meeting)
        let model = makeModel(repository: repository)
        await model.load()

        let saved = await model.relinkMeeting(meetingID: meeting.id, to: candidate("Otro", from: 0, to: hour))

        XCTAssertFalse(saved)
        XCTAssertEqual(model.errorMessage, MeetingRelinkError.approved.localizedDescription)
        let storedOptional = await repository.meeting(id: meeting.id)
        XCTAssertEqual(storedOptional?.title, "Cambra alignment")
        XCTAssertTrue(storedOptional?.isApproved == true)
    }

    @MainActor
    func testTranscriptionUsesAutomaticVocabularyForCalendarMeetings() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "TwinVaultVocabularyTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = VocabularyTestRepository()
        let nuria = Person(displayName: "Nuria Gómez")
        await repository.save(nuria)
        let meetingID = UUID()
        let microphone = AudioRecordingReference(meetingID: meetingID, relativePath: "mic.m4a")
        try Data([0]).write(to: directory.appending(path: microphone.relativePath))
        await repository.save(Meeting(
            id: meetingID, title: "Jornada Demo Day", audioRecordings: [microphone],
            plannedAttendeePersonIDs: [nuria.id], contextTerms: ["Vicente Atienza", "ChatGPT"],
            attendeeEmails: ["nuria@acme-labs.com"],
            calendarEvent: MeetingCalendarEvent(
                title: "Jornada Demo Day", startDate: day, endDate: day.addingTimeInterval(hour),
                attendeeNames: ["Nuria Gómez", "Vicente Atienza"], location: "Pier 01"
            ),
            status: .completed
        ))
        let speech = VocabularyTestSpeechProvider()
        let model = makeModel(repository: repository, speech: speech, directory: directory)
        await model.load()

        await model.transcribe(meetingID: meetingID, recordingID: microphone.id)

        let received = await speech.receivedTerms()
        XCTAssertEqual(received, [["Nuria Gómez", "Vicente Atienza", "Acme Labs", "Pier 01", "Jornada Demo Day", "ChatGPT"]])
        let storedOptional = await repository.meeting(id: meetingID)
        let engine = try XCTUnwrap(storedOptional?.transcriptionVersions.last?.engines.first)
        XCTAssertEqual(engine.parameters["contextualTermCount"], "6")
        XCTAssertEqual(engine.parameters["vocabularyPeople"], "2")
        XCTAssertEqual(engine.parameters["vocabularyOrganizations"], "1")
        XCTAssertEqual(engine.parameters["vocabularyLocation"], "1")
        XCTAssertEqual(engine.parameters["vocabularyTitle"], "1")
        XCTAssertEqual(engine.parameters["vocabularyManual"], "1")
    }

    @MainActor
    private func makeModel(
        repository: VocabularyTestRepository,
        speech: VocabularyTestSpeechProvider = VocabularyTestSpeechProvider(),
        directory: URL = FileManager.default.temporaryDirectory
    ) -> AppModel {
        AppModel(
            repository: repository,
            audio: VocabularyTestMicrophone(),
            systemAudio: VocabularyTestSystemAudio(),
            playback: VocabularyTestPlayback(),
            speechToText: speech,
            audioDirectory: directory,
            speechTurnDetector: VocabularyTestDetector(),
            channelAlignmentAnalyzer: VocabularyTestNoAlignment(),
            acousticLeakageAnalyzer: VocabularyTestNoLeakage()
        )
    }
}

// MARK: - Fakes

private actor VocabularyTestRepository: MeetingRepository {
    private var stored: [Meeting] = []
    private var storedPersons: [Person] = []

    func meetings() -> [Meeting] { stored }
    func meeting(id: UUID) -> Meeting? { stored.first { $0.id == id } }
    func save(_ meeting: Meeting) {
        stored.removeAll { $0.id == meeting.id }
        stored.append(meeting)
    }
    func delete(id: UUID) { stored.removeAll { $0.id == id } }
    func persons() async -> [Person] { storedPersons }
    func person(id: UUID) async -> Person? { storedPersons.first { $0.id == id } }
    func save(_ person: Person) async {
        storedPersons.removeAll { $0.id == person.id }
        storedPersons.append(person)
    }
    func save(_ person: Person, and meeting: Meeting) async {
        await save(person)
        save(meeting)
    }
}

private actor VocabularyTestSpeechProvider: SpeechToTextProvider {
    nonisolated let identifier = "test.vocabulary.speech"
    private var terms: [[String]] = []

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        terms.append(request.contextualTerms)
        let recording = try XCTUnwrap(request.recordings.first)
        return TranscriptionOutput(segments: [TranscriptSegment(
            meetingID: request.meetingID, startTime: 1, endTime: 2, text: "Hola",
            sourceRecordingID: recording.id, providerIdentifier: identifier
        )])
    }

    func receivedTerms() -> [[String]] { terms }
}

private struct VocabularyTestDetector: SpeechTurnDetecting {
    func detectTurns(in audioFileURL: URL) throws -> [SpeechTurn] { [SpeechTurn(startTime: 0, endTime: 1)] }
}

private struct VocabularyTestNoAlignment: AudioChannelAlignmentAnalyzing {
    func analyze(
        microphone: AudioRecordingReference,
        systemAudio: AudioRecordingReference
    ) async throws -> ChannelAlignmentEstimate? { nil }
}

private struct VocabularyTestNoLeakage: AcousticPlaybackLeakageAnalyzing {
    func similarities(
        microphone: AudioRecordingReference,
        systemAudio: AudioRecordingReference,
        microphoneSegments: [TranscriptSegment],
        alignment: ChannelAlignmentEstimate
    ) async throws -> [UUID: Double] { [:] }
}

@MainActor
private final class VocabularyTestMicrophone: AudioRecordingService {
    var permission: MicrophonePermission = .granted
    var isRecording = false
    func requestPermission() async -> MicrophonePermission { .granted }
    func start(meetingID: UUID, meetingStartDate: Date) throws -> AudioRecordingReference {
        AudioRecordingReference(meetingID: meetingID, relativePath: "microphone.m4a", meetingTimelineOffset: 0)
    }
    func stop() { isRecording = false }
}

@MainActor
private final class VocabularyTestSystemAudio: SystemAudioCaptureService {
    var isCapturing = false
    func authorizationStatus() -> CaptureAuthorizationStatus { .authorized }
    func startSystemAudioCapture(meetingID: UUID, meetingStartDate: Date) async throws -> AudioRecordingReference {
        AudioRecordingReference(meetingID: meetingID, relativePath: "system.m4a", channel: .systemAudio)
    }
    func stopSystemAudioCapture() async throws { isCapturing = false }
}

@MainActor
private final class VocabularyTestPlayback: AudioPlaybackService {
    var isPlaying = false
    func play(fileURL: URL, startTime: TimeInterval) async throws {}
    func stop() {}
}
