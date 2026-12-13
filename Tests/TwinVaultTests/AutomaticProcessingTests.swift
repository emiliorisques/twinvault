import Foundation
import XCTest
@testable import TwinVault

/// Step A: automatic post-meeting chain, vocabulary, calendar context and
/// name proposals. Deterministic fakes only; no models or private audio.
@MainActor
final class AutomaticProcessingTests: XCTestCase {
    // MARK: A1

    func testNewMeetingsRequestSystemAudioByDefault() async {
        let model = makeModel(directory: FileManager.default.temporaryDirectory)
        await model.startMeeting(title: "Video call")
        XCTAssertEqual(model.activeSession?.meeting.requestedSystemAudioCapture, true)
        await model.stopMeeting()
    }

    // MARK: Global shortcuts

    func testNewMeetingRequestOpensTheFormOnceAndNeverRecords() async {
        let model = makeModel(directory: FileManager.default.temporaryDirectory)
        XCTAssertFalse(model.takeNewMeetingRequest())
        model.requestNewMeeting()
        XCTAssertNil(model.activeSession)
        XCTAssertTrue(model.takeNewMeetingRequest())
        XCTAssertFalse(model.takeNewMeetingRequest())
        XCTAssertNil(model.activeSession)
    }

    func testNewMeetingRequestIsIgnoredWhileRecording() async {
        let model = makeModel(directory: FileManager.default.temporaryDirectory)
        // Asked just before the recording starts: it must not open later.
        model.requestNewMeeting()
        await model.startMeeting(title: "Call", captureSystemAudio: false)
        XCTAssertFalse(model.takeNewMeetingRequest())
        model.requestNewMeeting()
        XCTAssertFalse(model.newMeetingRequested)
        await model.stopMeeting()
        XCTAssertFalse(model.takeNewMeetingRequest())
    }

    func testNewMeetingRequestIsDroppedWhenOldOrBehindADialog() {
        let model = makeModel(directory: FileManager.default.temporaryDirectory)
        let now = Date.now
        model.requestNewMeeting(now: now)
        XCTAssertFalse(model.takeNewMeetingRequest(now: now.addingTimeInterval(6)))
        XCTAssertFalse(model.newMeetingRequested)
        model.requestNewMeeting()
        XCTAssertFalse(model.takeNewMeetingRequest(hasOpenDialog: true))
        XCTAssertFalse(model.takeNewMeetingRequest())
    }

    /// With a dialog open the app must not come to the front: its focused
    /// button would receive the next key.
    func testNewMeetingShortcutNeverBringsBackAnOpenDialog() async {
        let model = makeModel(directory: FileManager.default.temporaryDirectory)
        XCTAssertEqual(NewMeetingShortcut.response(model: model, hasOpenDialog: false), .openForm)
        XCTAssertEqual(NewMeetingShortcut.response(model: model, hasOpenDialog: true), .askForAttention)
        await model.startMeeting(title: "Call", captureSystemAudio: false)
        XCTAssertEqual(NewMeetingShortcut.response(model: model, hasOpenDialog: false), .ignore)
        XCTAssertEqual(NewMeetingShortcut.response(model: model, hasOpenDialog: true), .ignore)
        await model.stopMeeting()
        XCTAssertEqual(NewMeetingShortcut.response(model: model, hasOpenDialog: false), .openForm)
    }

    func testMarkImportantReportsWhetherTheMomentWasKept() async {
        let model = makeModel(directory: FileManager.default.temporaryDirectory)
        XCTAssertFalse(model.markImportant())
        await model.startMeeting(title: "Call", captureSystemAudio: false)
        XCTAssertTrue(model.markImportant())
        XCTAssertEqual(model.activeSession?.meeting.importantMoments.count, 1)
        await model.stopMeeting()
        XCTAssertFalse(model.markImportant())
        XCTAssertEqual(model.meetings.first?.importantMoments.count, 1)
    }

    // MARK: A5

    func testVocabularyOrdersTitleNamesThenTermsAndCapsAtTwelve() {
        let terms = (1...20).map { "Term \($0)" }
        let result = ContextualVocabularyBuilder.build(
            title: "Weekly sync",
            attendeeNames: ["Laura Pérez", "laura perez", "Jordi"],
            contextTerms: ["Acme"] + terms
        )
        XCTAssertEqual(Array(result.terms.prefix(4)), ["Weekly sync", "Laura Pérez", "Jordi", "Acme"])
        XCTAssertEqual(result.terms.count, ContextualVocabulary.maximumTerms)
        XCTAssertTrue(result.isTruncated)
        XCTAssertEqual(result.candidateCount, 24)
    }

    func testFreeTextTermsAreSplitOnSeparators() {
        XCTAssertEqual(
            ContextualVocabularyBuilder.parseTerms("Acme, Fira de Barcelona; Laura\nMotherTrees ,"),
            ["Acme", "Fira de Barcelona", "Laura", "MotherTrees"]
        )
    }

    func testTranscriptionReceivesAttendeeAndCalendarVocabularyAndRecordsIt() async throws {
        let directory = testDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = StepARepository()
        let laura = Person(displayName: "Laura Pérez")
        await repository.save(laura)
        let meetingID = UUID()
        let microphone = AudioRecordingReference(meetingID: meetingID, relativePath: "mic.m4a")
        try Data([0]).write(to: directory.appending(path: microphone.relativePath))
        await repository.save(Meeting(
            id: meetingID,
            title: "Pipeline review",
            audioRecordings: [microphone],
            plannedAttendeePersonIDs: [laura.id],
            contextTerms: ["Jordi Vila", "Acme"],
            status: .completed
        ))
        let provider = RecordingSpeechProvider()
        let model = makeModel(directory: directory, repository: repository, provider: provider)
        await model.load()

        await model.transcribe(meetingID: meetingID, recordingID: microphone.id)

        let received = await provider.receivedTerms()
        XCTAssertEqual(received, [["Pipeline review", "Laura Pérez", "Jordi Vila", "Acme"]])
        let stored = await repository.meeting(id: meetingID)
        let engine = try XCTUnwrap(stored?.transcriptionVersions.last?.engines.first)
        XCTAssertEqual(engine.parameters["contextualTermCount"], "4")
        XCTAssertEqual(engine.parameters["contextualTermsTruncated"], "false")
    }

    func testCalendarSelectorPrefersOngoingEventAndIgnoresAllDay() {
        let now = Date(timeIntervalSince1970: 10_000)
        let allDay = candidate("Holiday", start: -5_000, end: 50_000, at: now, allDay: true)
        let earlier = candidate("Long workshop", start: -3_600, end: 3_600, at: now)
        let ongoing = candidate("Call with Acme", start: -120, end: 1_800, at: now)
        let soon = candidate("Next", start: 300, end: 2_000, at: now)
        let later = candidate("Too late", start: 1_200, end: 3_000, at: now)

        XCTAssertEqual(
            CalendarEventSelector.select([allDay, earlier, ongoing, soon, later], at: now)?.title,
            "Call with Acme"
        )
        XCTAssertEqual(CalendarEventSelector.select([allDay, soon, later], at: now)?.title, "Next")
        XCTAssertNil(CalendarEventSelector.select([allDay, later], at: now))
    }

    func testCalendarNamesMatchOnlyUniqueLocalPeople() {
        let laura = Person(displayName: "Laura Pérez")
        let jordiA = Person(displayName: "Jordi")
        let jordiB = Person(displayName: "Jordi")
        let match = CalendarEventSelector.match(
            attendeeNames: ["laura perez", "Jordi", "Marta Soler"],
            persons: [laura, jordiA, jordiB]
        )
        XCTAssertEqual(match.personIDs, [laura.id])
        XCTAssertEqual(match.unmatchedNames, ["Jordi", "Marta Soler"])
    }

    // MARK: A2

    func testStopRunsAutomaticChainToReadyForReview() async throws {
        let directory = testDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data([0]).write(to: directory.appending(path: "microphone.m4a"))
        try Data([0]).write(to: directory.appending(path: "system.m4a"))
        let repository = StepARepository()
        let diarizer = StepADiarizer()
        let model = makeModel(
            directory: directory,
            repository: repository,
            systemAudio: CapturingSystemAudio(),
            diarizer: diarizer
        )
        model.automaticProcessingEnabled = true

        await model.startMeeting(title: "Automatic")
        let meetingID = try XCTUnwrap(model.activeSession?.meeting.id)
        await model.stopMeeting()
        await waitUntil { model.processingMeetingID == nil && !self.isActive(model, meetingID) }

        let storedOptional = await repository.meeting(id: meetingID)

        let stored = try XCTUnwrap(storedOptional)
        guard case let .readyForReview(warnings) = stored.processingState else {
            return XCTFail("Unexpected state \(String(describing: stored.processingState))")
        }
        // Metadata inspection of the fake files fails at Stop; that is a capture
        // issue, not a processing warning.
        XCTAssertTrue(warnings.isEmpty, "\(warnings)")
        XCTAssertEqual(Set(stored.transcriptSegments.map(\.sourceRecordingID)).count, 2)
        XCTAssertEqual(stored.transcriptionVersions.filter { $0.status == .completed }.count, 2)
        // Both channels have speech, so both are diarized: room and call.
        XCTAssertEqual(Set(stored.diarizationTurns.map(\.sourceRecordingID)).count, 2)
        XCTAssertTrue(stored.speakerLabels.isEmpty)
        XCTAssertTrue(stored.speakerPersonAssignments.isEmpty)
        // The only alert is the pre-existing Stop-time metadata warning for the
        // fake one-byte files; the chain itself raised none.
        XCTAssertTrue(model.errorMessage?.hasPrefix("The meeting was saved, but some audio metadata") ?? true)
    }

    func testSilentSystemChannelIsSkippedWithWarningAndOnlyTheMicrophoneIsDiarized() async throws {
        let directory = testDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (repository, meetingID) = try await seededMeeting(in: directory)
        let diarizer = StepADiarizer()
        let model = makeModel(
            directory: directory,
            repository: repository,
            detector: SilentFileDetector(silentFilename: "system.m4a"),
            diarizer: diarizer
        )
        await model.load()

        await model.runAutomaticProcessing(meetingID: meetingID)

        let storedOptional = await repository.meeting(id: meetingID)

        let stored = try XCTUnwrap(storedOptional)
        guard case let .readyForReview(warnings) = stored.processingState else {
            return XCTFail("Unexpected state")
        }
        XCTAssertEqual(warnings.map(\.kind), [.channelSkippedSilent])
        XCTAssertEqual(warnings.first?.stage, .transcribingSystemAudio)
        let system = try XCTUnwrap(stored.audioRecordings.first { $0.channel == .systemAudio })
        let microphone = try XCTUnwrap(stored.audioRecordings.first { $0.channel == .microphone })
        XCTAssertFalse(stored.diarizationTurns.contains { $0.sourceRecordingID == system.id })
        XCTAssertTrue(stored.diarizationTurns.allSatisfy { $0.sourceRecordingID == microphone.id })
        let channels = await diarizer.receivedChannels()
        XCTAssertEqual(channels, [.microphone])
        XCTAssertNil(model.errorMessage)
    }

    func testFailedStageIsWarningAndLaterStagesStillRun() async throws {
        let directory = testDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (repository, meetingID) = try await seededMeeting(in: directory)
        let model = makeModel(
            directory: directory,
            repository: repository,
            provider: RecordingSpeechProvider(failingFilename: "mic.m4a"),
            diarizer: StepADiarizer()
        )
        await model.load()

        await model.runAutomaticProcessing(meetingID: meetingID)

        let storedOptional = await repository.meeting(id: meetingID)

        let stored = try XCTUnwrap(storedOptional)
        guard case let .readyForReview(warnings) = stored.processingState else {
            return XCTFail("Unexpected state")
        }
        XCTAssertEqual(warnings.map(\.kind), [.stageFailed])
        XCTAssertEqual(warnings.first?.stage, .transcribingMicrophone)
        XCTAssertEqual(stored.transcriptionVersions.map(\.status).sorted { $0.rawValue < $1.rawValue }, [.completed, .failed])
        XCTAssertEqual(stored.diarizationTurns.count, 1)
        XCTAssertNil(model.errorMessage)
    }

    func testChainNeverRunsOverHumanReviewWork() async throws {
        let directory = testDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (repository, meetingID) = try await seededMeeting(in: directory)
        let meetingOptional = await repository.meeting(id: meetingID)
        var meeting = try XCTUnwrap(meetingOptional)
        let system = try XCTUnwrap(meeting.audioRecordings.first { $0.channel == .systemAudio })
        meeting.speakerLabels = [MeetingSpeakerLabel(
            meetingID: meetingID,
            sourceRecordingID: system.id,
            canonicalTemporarySpeakerID: "speaker-1",
            displayName: "Laura"
        )]
        await repository.save(meeting)
        let provider = RecordingSpeechProvider()
        let model = makeModel(directory: directory, repository: repository, provider: provider)
        await model.load()

        await model.runAutomaticProcessing(meetingID: meetingID)

        let calls = await provider.receivedTerms()
        XCTAssertTrue(calls.isEmpty)
        let currentState = await repository.meeting(id: meetingID)?.processingState
        XCTAssertEqual(currentState, .queued)
    }

    func testRecoveryMarksActiveChainInterruptedAndResumeSkipsCompletedChannel() async throws {
        let directory = testDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (repository, meetingID) = try await seededMeeting(in: directory)
        let provider = RecordingSpeechProvider()
        let model = makeModel(
            directory: directory,
            repository: repository,
            provider: provider,
            diarizer: StepADiarizer()
        )
        await model.load()
        // Simulate a previous process that transcribed the microphone and quit.
        let micID = try XCTUnwrap(model.meetings.first?.audioRecordings.first { $0.channel == .microphone }?.id)
        await model.transcribe(meetingID: meetingID, recordingID: micID)
        let meetingOptional = await repository.meeting(id: meetingID)
        var meeting = try XCTUnwrap(meetingOptional)
        meeting.processingState = .running(stage: .transcribingSystemAudio)
        await repository.save(meeting)

        await model.recoverInterruptedProcessing()
        let currentState = await repository.meeting(id: meetingID)?.processingState
        XCTAssertEqual(currentState,
            .interrupted(stage: .transcribingSystemAudio)
        )

        await model.runAutomaticProcessing(meetingID: meetingID)

        let calls = await provider.receivedFilenames()
        XCTAssertEqual(calls, ["mic.m4a", "system.m4a"], "microphone must not be transcribed twice")
        let finalState = await repository.meeting(id: meetingID)?.processingState
        guard case .readyForReview = finalState else {
            return XCTFail("Resume should finish the chain")
        }
    }

    func testCancellingChainKeepsCompletedStagesAndAllowsResume() async throws {
        let directory = testDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (repository, meetingID) = try await seededMeeting(in: directory)
        let model = makeModel(
            directory: directory,
            repository: repository,
            provider: RecordingSpeechProvider(slowFilename: "system.m4a"),
            diarizer: StepADiarizer()
        )
        await model.load()

        model.startAutomaticProcessing(meetingID: meetingID)
        await waitUntil { model.transcriptionActivity?.recordingID != nil
            && model.meetings.first?.audioRecordings.first(where: { $0.id == model.transcriptionActivity?.recordingID })?.channel == .systemAudio }
        model.cancelAutomaticProcessing()
        await waitUntil { model.processingMeetingID == nil }

        let storedOptional = await repository.meeting(id: meetingID)

        let stored = try XCTUnwrap(storedOptional)
        XCTAssertEqual(stored.processingState, .cancelled(stage: .transcribingSystemAudio))
        XCTAssertEqual(stored.transcriptionVersions.filter { $0.status == .completed }.count, 1)
        XCTAssertTrue(AppModel.isEligibleForAutomaticProcessing(stored))
    }

    // MARK: Microphone diarization

    func testMicrophoneOnlyMeetingSeparatesTwoPeopleInTheRoom() async throws {
        let directory = testDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = StepARepository()
        let meetingID = UUID()
        let microphone = AudioRecordingReference(meetingID: meetingID, relativePath: "mic.m4a", meetingTimelineOffset: 0)
        try Data([0]).write(to: directory.appending(path: microphone.relativePath))
        await repository.save(Meeting(
            id: meetingID, title: "Sala", audioRecordings: [microphone], processingState: .queued, status: .completed
        ))
        let diarizer = TwoVoiceRoomDiarizer()
        let model = makeModel(directory: directory, repository: repository, diarizer: diarizer)
        await model.load()

        await model.runAutomaticProcessing(meetingID: meetingID)

        let storedOptional = await repository.meeting(id: meetingID)
        let stored = try XCTUnwrap(storedOptional)
        guard case let .readyForReview(warnings) = stored.processingState else {
            return XCTFail("Unexpected state \(String(describing: stored.processingState))")
        }
        XCTAssertTrue(warnings.isEmpty, "\(warnings)")
        let channels = await diarizer.receivedChannels()
        XCTAssertEqual(channels, [.microphone])
        XCTAssertEqual(stored.diarizationTurns.count, 4)
        XCTAssertTrue(stored.diarizationTurns.allSatisfy { $0.sourceRecordingID == microphone.id })
    }

    func testMicrophoneTurnsAreAttributedToMicrophoneSegmentsAsHablantes() async throws {
        let directory = testDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = StepARepository()
        let meetingID = UUID()
        let microphone = AudioRecordingReference(meetingID: meetingID, relativePath: "mic.m4a", meetingTimelineOffset: 0)
        try Data([0]).write(to: directory.appending(path: microphone.relativePath))
        await repository.save(Meeting(
            id: meetingID, title: "Sala", audioRecordings: [microphone], processingState: .queued, status: .completed
        ))
        let model = AppModel(
            repository: repository,
            audio: StepAMicrophone(),
            systemAudio: CapturingSystemAudio(),
            playback: StepAPlayback(),
            speechToText: FourTurnSpeechProvider(),
            audioDirectory: directory,
            speechTurnDetector: SilentFileDetector(silentFilename: ""),
            channelAlignmentAnalyzer: NoAlignment(),
            acousticLeakageAnalyzer: NoLeakage(),
            diarizationProvider: TwoVoiceRoomDiarizer()
        )
        await model.load()

        await model.runAutomaticProcessing(meetingID: meetingID)

        let storedOptional = await repository.meeting(id: meetingID)
        let stored = try XCTUnwrap(storedOptional)
        let segments = stored.transcriptSegments.sorted { $0.startTime < $1.startTime }
        XCTAssertEqual(segments.count, 4)
        let attribution = TranscriptSpeakerAttribution()
        let labels = segments.map { segment in
            attribution.temporarySpeakerID(for: segment, turns: stored.diarizationTurns).map {
                TemporarySpeakerDisplayName.label(for: $0, recordingID: segment.sourceRecordingID, in: stored)
            }
        }
        XCTAssertEqual(labels, ["Hablante 1", "Hablante 2", "Hablante 1", "Hablante 2"])
    }

    func testMicrophoneSpeakerCanBeLinkedToAPersonAndIsProposed() async throws {
        let directory = testDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = StepARepository()
        let laura = Person(displayName: "Laura")
        await repository.save(laura)
        let meetingID = UUID()
        let microphone = AudioRecordingReference(meetingID: meetingID, relativePath: "mic.m4a", meetingTimelineOffset: 0)
        await repository.save(Meeting(
            id: meetingID,
            title: "Sala",
            audioRecordings: [microphone],
            diarizationTurns: [
                turn(meetingID, microphone.id, "speaker-1"),
                DiarizationTurn(
                    meetingID: meetingID, startTime: 3, endTime: 4, sourceRecordingID: microphone.id,
                    providerIdentifier: "test", temporarySpeakerID: "speaker-2"
                )
            ],
            plannedAttendeePersonIDs: [laura.id],
            status: .completed
        ))
        let model = makeModel(directory: directory, repository: repository)
        await model.load()

        let proposals = model.speakerNameProposals(meetingID: meetingID)
        XCTAssertEqual(proposals.map(\.canonicalTemporarySpeakerID), ["speaker-1", "speaker-2"])
        XCTAssertTrue(proposals.allSatisfy { $0.sourceRecordingID == microphone.id })

        await model.linkSpeakerToPerson(
            meetingID: meetingID, sourceRecordingID: microphone.id,
            temporarySpeakerID: "speaker-2", personID: laura.id
        )

        let storedOptional = await repository.meeting(id: meetingID)
        let stored = try XCTUnwrap(storedOptional)
        XCTAssertNil(model.errorMessage)
        let assignment = try XCTUnwrap(stored.speakerPersonAssignments.first)
        XCTAssertEqual(assignment.sourceRecordingID, microphone.id)
        XCTAssertEqual(assignment.canonicalTemporarySpeakerID, "speaker-2")
        XCTAssertEqual(stored.participants.first { $0.id == assignment.meetingParticipantID }?.personID, laura.id)
        XCTAssertTrue(model.speakerNameProposals(meetingID: meetingID).isEmpty, "Laura is assigned now")
    }

    func testManualDetectSpeakersCoversMicrophoneWithoutSystemAudio() async throws {
        let directory = testDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = StepARepository()
        let meetingID = UUID()
        let microphone = AudioRecordingReference(meetingID: meetingID, relativePath: "mic.m4a")
        await repository.save(Meeting(
            id: meetingID,
            title: "Sala",
            audioRecordings: [microphone],
            transcriptSegments: [TranscriptSegment(
                meetingID: meetingID, startTime: 0, endTime: 2, text: "Hola", sourceRecordingID: microphone.id
            )],
            status: .completed
        ))
        let diarizer = TwoVoiceRoomDiarizer()
        let model = makeModel(directory: directory, repository: repository, diarizer: diarizer)
        await model.load()

        await model.diarizeMeeting(meetingID: meetingID)

        let channels = await diarizer.receivedChannels()
        XCTAssertEqual(channels, [.microphone])
        let storedOptional = await repository.meeting(id: meetingID)
        XCTAssertEqual(storedOptional?.diarizationTurns.count, 4)
        XCTAssertNil(model.errorMessage)
    }

    func testRoomCountRerunsOnlyThatChannelWithTheConfirmedNumber() async throws {
        let directory = testDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = StepARepository()
        let meetingID = UUID()
        let microphone = AudioRecordingReference(meetingID: meetingID, relativePath: "mic.m4a")
        let system = AudioRecordingReference(meetingID: meetingID, relativePath: "s.m4a", channel: .systemAudio)
        let systemTurn = turn(meetingID, system.id, "speaker-1")
        await repository.save(Meeting(
            id: meetingID,
            title: "Sala",
            audioRecordings: [microphone, system],
            diarizationTurns: [turn(meetingID, microphone.id, "speaker-1"), systemTurn],
            status: .completed
        ))
        let diarizer = TwoVoiceRoomDiarizer()
        let model = makeModel(directory: directory, repository: repository, diarizer: diarizer)
        await model.load()

        model.startDiarization(meetingID: meetingID, recordingID: microphone.id, speakerCount: 2)
        await waitUntil { model.diarizationActivity == nil && (model.meetings.first?.diarizationTurns.count ?? 0) > 2 }

        let channels = await diarizer.receivedChannels()
        let counts = await diarizer.receivedCounts()
        XCTAssertEqual(channels, [.microphone])
        XCTAssertEqual(counts, [2])
        let storedOptional = await repository.meeting(id: meetingID)
        let stored = try XCTUnwrap(storedOptional)
        XCTAssertEqual(stored.diarizationTurns.filter { $0.sourceRecordingID == microphone.id }.count, 4)
        XCTAssertTrue(stored.diarizationTurns.contains(systemTurn), "call speakers untouched")
    }

    func testSpeakerLabelsNameTheChannelWhenBothAreDiarized() {
        let meetingID = UUID()
        let microphone = AudioRecordingReference(meetingID: meetingID, relativePath: "m.m4a")
        let system = AudioRecordingReference(meetingID: meetingID, relativePath: "s.m4a", channel: .systemAudio)
        var meeting = Meeting(
            id: meetingID,
            title: "Mixta",
            audioRecordings: [microphone, system],
            diarizationTurns: [turn(meetingID, microphone.id, "speaker-1")],
            status: .completed
        )
        XCTAssertEqual(TemporarySpeakerDisplayName.label(for: "speaker-1", recordingID: microphone.id, in: meeting), "Hablante 1")
        meeting.diarizationTurns.append(turn(meetingID, system.id, "speaker-1"))
        XCTAssertEqual(TemporarySpeakerDisplayName.label(for: "speaker-1", recordingID: microphone.id, in: meeting), "Hablante 1 · sala")
        XCTAssertEqual(TemporarySpeakerDisplayName.label(for: "speaker-1", recordingID: system.id, in: meeting), "Hablante 1 · llamada")
    }

    // MARK: Name proposals

    func testSingleAttendeeAndSpeakerYieldsOneSuggestionThatIsNotPersisted() async throws {
        let laura = Person(displayName: "Laura")
        let meetingID = UUID()
        let system = AudioRecordingReference(meetingID: meetingID, relativePath: "s.m4a", channel: .systemAudio)
        let meeting = Meeting(
            id: meetingID,
            title: "Call",
            audioRecordings: [system],
            diarizationTurns: [turn(meetingID, system.id, "speaker-1")],
            plannedAttendeePersonIDs: [laura.id],
            status: .completed
        )
        let proposals = SpeakerNameProposer.proposals(for: meeting, persons: [laura])
        XCTAssertEqual(proposals, [SpeakerNameProposal(
            sourceRecordingID: system.id,
            canonicalTemporarySpeakerID: "speaker-1",
            candidatePersonIDs: [laura.id],
            isSingleMatch: true
        )])
        XCTAssertTrue(meeting.speakerLabels.isEmpty && meeting.speakerPersonAssignments.isEmpty)
    }

    func testAssignedAttendeesAndNamedSpeakersAreExcluded() {
        let laura = Person(displayName: "Laura")
        let jordi = Person(displayName: "Jordi")
        let meetingID = UUID()
        let system = AudioRecordingReference(meetingID: meetingID, relativePath: "s.m4a", channel: .systemAudio)
        let participant = MeetingParticipant(meetingID: meetingID, personID: laura.id)
        let meeting = Meeting(
            id: meetingID,
            title: "Call",
            audioRecordings: [system],
            diarizationTurns: [
                turn(meetingID, system.id, "speaker-1"),
                turn(meetingID, system.id, "speaker-2"),
                turn(meetingID, system.id, "speaker-3")
            ],
            participants: [participant],
            speakerPersonAssignments: [MeetingSpeakerPersonAssignment(
                meetingID: meetingID,
                meetingParticipantID: participant.id,
                sourceRecordingID: system.id,
                canonicalTemporarySpeakerID: "speaker-1"
            )],
            plannedAttendeePersonIDs: [laura.id, jordi.id],
            status: .completed
        )
        let proposals = SpeakerNameProposer.proposals(for: meeting, persons: [laura, jordi])
        XCTAssertEqual(proposals.map(\.canonicalTemporarySpeakerID), ["speaker-2", "speaker-3"])
        XCTAssertTrue(proposals.allSatisfy { $0.candidatePersonIDs == [jordi.id] && !$0.isSingleMatch })
    }

    // MARK: Persistence

    func testLegacyMeetingPayloadDecodesWithoutStepAFields() throws {
        let legacy = Meeting(title: "Old", status: .completed)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
        json.removeValue(forKey: "plannedAttendeePersonIDs")
        json.removeValue(forKey: "contextTerms")
        json.removeValue(forKey: "processingState")
        let decoded = try JSONDecoder().decode(Meeting.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.processingState)
        XCTAssertTrue(decoded.plannedAttendeePersonIDs.isEmpty)
        XCTAssertTrue(decoded.contextTerms.isEmpty)
        XCTAssertFalse(AppModel.isEligibleForAutomaticProcessing(decoded))
    }

    func testProcessingStateRoundTrips() throws {
        let state = MeetingProcessingState.readyForReview(warnings: [MeetingProcessingWarning(
            kind: .reviewIntervalsPresent,
            stage: .transcribingMicrophone,
            message: "Gap"
        )])
        let meeting = Meeting(title: "X", processingState: state, status: .completed)
        let decoded = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(meeting))
        XCTAssertEqual(decoded.processingState, state)
    }

    // MARK: Helpers

    private func isActive(_ model: AppModel, _ meetingID: UUID) -> Bool {
        model.meetings.first { $0.id == meetingID }?.processingState?.isActive == true
    }

    private func waitUntil(_ condition: @escaping () -> Bool) async {
        for _ in 0..<2_000 where !condition() {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    private func seededMeeting(in directory: URL) async throws -> (StepARepository, UUID) {
        let repository = StepARepository()
        let meetingID = UUID()
        let microphone = AudioRecordingReference(meetingID: meetingID, relativePath: "mic.m4a", meetingTimelineOffset: 0)
        let system = AudioRecordingReference(
            meetingID: meetingID,
            relativePath: "system.m4a",
            channel: .systemAudio,
            meetingTimelineOffset: 0
        )
        try Data([0]).write(to: directory.appending(path: microphone.relativePath))
        try Data([0]).write(to: directory.appending(path: system.relativePath))
        await repository.save(Meeting(
            id: meetingID,
            title: "Seeded",
            audioRecordings: [microphone, system],
            processingState: .queued,
            status: .completed
        ))
        return (repository, meetingID)
    }

    private func makeModel(
        directory: URL,
        repository: StepARepository = StepARepository(),
        provider: RecordingSpeechProvider = RecordingSpeechProvider(),
        systemAudio: any SystemAudioCaptureService = CapturingSystemAudio(),
        detector: any SpeechTurnDetecting = SilentFileDetector(silentFilename: ""),
        diarizer: (any DiarizationProvider)? = nil
    ) -> AppModel {
        AppModel(
            repository: repository,
            audio: StepAMicrophone(),
            systemAudio: systemAudio,
            playback: StepAPlayback(),
            speechToText: provider,
            audioDirectory: directory,
            speechTurnDetector: detector,
            channelAlignmentAnalyzer: NoAlignment(),
            acousticLeakageAnalyzer: NoLeakage(),
            diarizationProvider: diarizer
        )
    }

    private func candidate(
        _ title: String,
        start: TimeInterval,
        end: TimeInterval,
        at now: Date,
        allDay: Bool = false
    ) -> CalendarEventSelector.Candidate {
        CalendarEventSelector.Candidate(
            title: title,
            startDate: now.addingTimeInterval(start),
            endDate: now.addingTimeInterval(end),
            isAllDay: allDay,
            attendeeNames: []
        )
    }

    private func turn(_ meetingID: UUID, _ recordingID: UUID, _ speaker: String) -> DiarizationTurn {
        DiarizationTurn(
            meetingID: meetingID,
            startTime: 1,
            endTime: 2,
            sourceRecordingID: recordingID,
            providerIdentifier: "test",
            temporarySpeakerID: speaker
        )
    }

    private func testDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "TwinVaultStepATests-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

// MARK: - Fakes

private actor StepARepository: MeetingRepository {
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

private actor RecordingSpeechProvider: SpeechToTextProvider {
    nonisolated let identifier = "test.step-a"
    private let failingFilename: String?
    private let slowFilename: String?
    private var terms: [[String]] = []
    private var filenames: [String] = []

    init(failingFilename: String? = nil, slowFilename: String? = nil) {
        self.failingFilename = failingFilename
        self.slowFilename = slowFilename
    }

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        let recording = try XCTUnwrap(request.recordings.first)
        terms.append(request.contextualTerms)
        filenames.append(recording.relativePath)
        request.progressHandler?(TranscriptionProgress(stage: .transcribing))
        if recording.relativePath == failingFilename { throw StepAError.failed }
        if recording.relativePath == slowFilename { try await Task.sleep(for: .seconds(30)) }
        return TranscriptionOutput(segments: [TranscriptSegment(
            meetingID: request.meetingID,
            startTime: 1,
            endTime: 2,
            text: "Text from \(recording.relativePath)",
            sourceRecordingID: recording.id,
            providerIdentifier: identifier,
            localeIdentifier: request.localeIdentifiers.first
        )])
    }

    func receivedTerms() -> [[String]] { terms }
    func receivedFilenames() -> [String] { filenames }
}

private enum StepAError: LocalizedError {
    case failed
    var errorDescription: String? { "Engine failed." }
}

private actor StepADiarizer: DiarizationProvider {
    nonisolated let identifier = "test.step-a.diarizer"
    private var calls = 0
    private var channels: [AudioRecordingReference.Channel] = []

    func diarize(_ request: DiarizationRequest) async throws -> [DiarizationTurn] {
        calls += 1
        channels.append(request.recording.channel)
        return [DiarizationTurn(
            meetingID: request.meetingID,
            startTime: 1,
            endTime: 2,
            sourceRecordingID: request.recording.id,
            providerIdentifier: identifier,
            temporarySpeakerID: "speaker-1"
        )]
    }

    func callCount() -> Int { calls }
    func receivedChannels() -> [AudioRecordingReference.Channel] { channels }
}

/// The measured room case: two people on one microphone, four turns.
private actor TwoVoiceRoomDiarizer: DiarizationProvider {
    nonisolated let identifier = "test.room.diarizer"
    private var channels: [AudioRecordingReference.Channel] = []
    private var counts: [Int?] = []

    func diarize(_ request: DiarizationRequest) async throws -> [DiarizationTurn] {
        channels.append(request.recording.channel)
        counts.append(request.expectedSpeakerCount)
        return [(0.0, 2.5, "speaker-1"), (2.5, 5.0, "speaker-2"), (5.0, 7.5, "speaker-1"), (7.5, 10.0, "speaker-2")]
            .map { start, end, speaker in
                DiarizationTurn(
                    meetingID: request.meetingID,
                    startTime: start,
                    endTime: end,
                    sourceRecordingID: request.recording.id,
                    providerIdentifier: identifier,
                    temporarySpeakerID: speaker
                )
            }
    }

    func receivedChannels() -> [AudioRecordingReference.Channel] { channels }
    func receivedCounts() -> [Int?] { counts }
}

/// Four microphone segments, one per spoken turn.
private actor FourTurnSpeechProvider: SpeechToTextProvider {
    nonisolated let identifier = "test.room.speech"

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        let recording = try XCTUnwrap(request.recordings.first)
        return TranscriptionOutput(segments: (0..<4).map { index in
            TranscriptSegment(
                meetingID: request.meetingID,
                startTime: Double(index) * 2.5 + 0.2,
                endTime: Double(index) * 2.5 + 2.3,
                text: "Turno \(index + 1)",
                sourceRecordingID: recording.id,
                providerIdentifier: identifier,
                localeIdentifier: request.localeIdentifiers.first
            )
        })
    }
}

private struct SilentFileDetector: SpeechTurnDetecting {
    let silentFilename: String
    func detectTurns(in audioFileURL: URL) throws -> [SpeechTurn] {
        audioFileURL.lastPathComponent == silentFilename ? [] : [SpeechTurn(startTime: 0, endTime: 1)]
    }
}

private struct NoAlignment: AudioChannelAlignmentAnalyzing {
    func analyze(
        microphone: AudioRecordingReference,
        systemAudio: AudioRecordingReference
    ) async throws -> ChannelAlignmentEstimate? { nil }
}

private struct NoLeakage: AcousticPlaybackLeakageAnalyzing {
    func similarities(
        microphone: AudioRecordingReference,
        systemAudio: AudioRecordingReference,
        microphoneSegments: [TranscriptSegment],
        alignment: ChannelAlignmentEstimate
    ) async throws -> [UUID: Double] { [:] }
}

@MainActor
private final class StepAMicrophone: AudioRecordingService {
    var permission: MicrophonePermission = .granted
    var isRecording = false
    func requestPermission() async -> MicrophonePermission { .granted }
    func start(meetingID: UUID, meetingStartDate: Date) throws -> AudioRecordingReference {
        isRecording = true
        return AudioRecordingReference(
            meetingID: meetingID,
            relativePath: "microphone.m4a",
            meetingTimelineOffset: 0,
            createdAt: meetingStartDate
        )
    }
    func stop() { isRecording = false }
}

@MainActor
private final class CapturingSystemAudio: SystemAudioCaptureService {
    var isCapturing = false
    func authorizationStatus() -> CaptureAuthorizationStatus { .authorized }
    func startSystemAudioCapture(meetingID: UUID, meetingStartDate: Date) async throws -> AudioRecordingReference {
        isCapturing = true
        return AudioRecordingReference(
            meetingID: meetingID,
            relativePath: "system.m4a",
            channel: .systemAudio,
            meetingTimelineOffset: 0,
            createdAt: meetingStartDate
        )
    }
    func stopSystemAudioCapture() async throws { isCapturing = false }
}

@MainActor
private final class StepAPlayback: AudioPlaybackService {
    var isPlaying = false
    func play(fileURL: URL, startTime: TimeInterval) async throws {}
    func stop() {}
}
