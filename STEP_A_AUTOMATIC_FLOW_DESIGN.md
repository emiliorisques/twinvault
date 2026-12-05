# Step A — One button, automatic processing (design proposal)

*Status: approved 1 Dec 2026 (D1–D4) and implemented on a local branch; see Delivery plan. Source: §5A of
`/Users/Shared/CompanyOS-private/analisis/twinvault-mejora-calidad-velocidad.md` (1 Dec 2026).*

## Resumen (ES)

Hoy, para cerrar una reunión, se pulsa: Grabar → Parar → Transcribir → Detectar hablantes → (fusionar/nombrar).
Con el paso A se pulsa **Grabar** y **Parar**; el resto corre solo y la reunión queda en
**«Lista para revisar»**. No cambia ningún motor, no se relaja ninguna salvaguarda y nada sale del Mac.
Cinco cambios: (1) audio del sistema activado por defecto; (2) cadena automática al parar;
(3) modelos precargados al empezar a grabar; (4) idioma detectado mientras se graba;
(5) vocabulario automático con asistentes y empresas (máx. 12 términos, vía actual).
Al final hay **4 decisiones** para Emilio.

## Goal and acceptance

| Change | Acceptance (from §5A) |
|---|---|
| A1 System audio on by default | No remote speaker lost in 3 real meetings (Emilio validates). |
| A2 Automatic post-stop chain | Clicks per meeting from ~5 to 1 (Stop). Every stage still available manually. |
| A3 Model warm-up at start | No cold model wait after Stop (today 82–84 s cold preparation). |
| A4 Language ID during recording | Post-stop time-to-ready < 50 % of today on the same fixture. |
| A5 Automatic vocabulary | Proper-noun errors measured separately; no regression elsewhere. |

Out of scope for A (later steps or separate decisions): provisional live text (B), calendar
attendee import and meeting-app names (C/C2), summaries (D), Spanish UI and the 3-zone meeting
screen (last row of §5A — proposed as A-bis), DE/FR fast route, the "Idioma: Auto / Solo ES /
Solo EN / Mixto" selector.

## Safeguards that must not change

- Review intervals (`TranscriptReviewInterval`) are produced exactly as today; the chain never hides them.
  A meeting with review intervals is shown as "Lista para revisar — con N tramos sin texto", never "completa".
- Playback-leakage gate (`CrossChannelTranscriptReconciler`, acoustic reconciliation, `SpeakerAttributionPolicy`)
  runs as today inside `transcribe` → `updateAlignmentAndFindings`. Microphone ≠ "me".
- No name without confirmation: proposals are computed for display only and are never persisted as
  labels, assignments or `SpeakerIdentityMatch`. Confirming uses the existing `linkSpeakerToPerson` /
  `assignTemporarySpeakerName` paths. `SpeakerIdentityEvidenceGate` is untouched.
- Versioned evidence: every automatic transcription is a normal `TranscriptionVersion`
  (processing → completed/failed/cancelled). The chain only runs on a meeting that has no transcript,
  diarization, labels or corrections yet, so it can never clear human work.
- Nothing leaves the Mac. Warm-up never triggers a model download during a recording (see D2).
- The capture path that writes evidence files (`AVAudioRecorder`, ScreenCaptureKit `AVAssetWriter`)
  is not altered; analysis taps are side branches that drop samples rather than block a writer.

## A1 — System audio on by default

`NewMeetingView` (`Views.swift:155`): `captureSystemAudio` defaults to `true`; the toggle is
relabelled "Video call (also record the other participants' audio)", and turning it off is the
in-person case. `AppModel.startMeeting(title:captureSystemAudio:)` default becomes `true` for
symmetry. Existing fallback (permission denied or start failure → microphone only + persisted
`AudioCaptureIssue` + visible warning) is unchanged. No persistence of the last choice (keeps the
default predictable). First run will show the macOS Screen & System Audio Recording prompt.

Tests: default value; mic-only fallback still records the issue (existing test extended).

## A2 — Automatic post-stop chain

### Flow

```text
Stop ─► stopMeeting (unchanged: finalize files, hash, save)
        └─► startAutomaticProcessing(meetingID)          one Task, cancellable
              1. transcribe microphone   (skip if silent — existing containsSpeech)
              2. transcribe system audio (skip if silent)
                 └ alignment + leakage findings (already inside transcribe)
              3. diarize system audio    (if present, has speech, provider available)
              4. compute name proposals  (pure, not persisted)
              5. state = readyForReview(warnings)
```

Sequential on purpose: the current guards forbid concurrent transcription/diarization, and Core ML
contention made concurrent runs slower in earlier benchmarks. Running diarization in parallel with
microphone transcription is a measured follow-up, not part of A.

### State

New `Meeting.processingState` in the versioned meeting payload (decoded with
`decodeIfPresent`; legacy meetings = `nil` = "manual", nothing invented):

```swift
enum MeetingProcessingState: Codable, Equatable, Sendable {
    case queued
    case running(stage: Stage)          // transcribingMicrophone, transcribingSystem, diarizing
    case readyForReview(warnings: [Warning])
    case interrupted(stage: Stage)      // app quit / crash mid-chain
    case cancelled(stage: Stage)
}
```

`Warning` covers: channel skipped as silent, review intervals present, Catalan verification
failed, stage failed (message), language models unavailable. These are the messages that today go
to the modal `errorMessage`; inside the chain they are collected instead of interrupting the user.

- On launch, any meeting left in `queued`/`running` becomes `interrupted` and shows **Resume**
  (no automatic resume at launch — avoids surprise CPU load).
- A failed stage does not stop independent later stages (e.g. diarization still runs if microphone
  transcription failed). Failed `TranscriptionVersion`s are persisted as today.
- Cancel stops the chain at the current cooperative point; completed stages stay.
- Manual buttons (Transcribe Meeting, Detect Speakers, etc.) stay and are disabled while the chain runs.
- Implementation reuses `transcribeMeeting` and `diarizeSystemAudio`; the only refactor is to make
  them return a stage outcome instead of writing `errorMessage` directly when called from the chain.

### "Ready to review"

Sidebar badge + meeting header: "Lista para revisar" plus warning count, and a macOS local
notification (`UNUserNotificationCenter`, local only, opt-in on first use). The detail view opens
on the existing Conversation view with speakers and proposals at the top.

### Name proposals (A2.4)

Inputs: the meeting's **planned attendees** (A5) and the diarized system-audio clusters.
`SpeakerNameProposer` (pure, domain):

- candidates = planned attendees not yet assigned to a cluster in this meeting;
- if exactly one unassigned remote candidate and exactly one unnamed cluster → one prominent
  suggestion "¿Es Laura?" with **Confirm** / **No**;
- otherwise each cluster shows the candidate list as one-click choices (ordered by nothing but name —
  no acoustic or biometric ranking);
- TwinVault has no "me" identity, so candidates are exactly the attendees the user selected; no
  proposal exists for the microphone channel (not diarized).

Proposals are recomputed at presentation time and never stored. Only the click writes
evidence, via the existing confirmed-assignment path.

## A3 — Warm models when recording starts

New optional capability, mirroring `RegionalSpeechToTextProvider`:

```swift
protocol ModelPreparing: Sendable {
    /// Loads already-downloaded local assets. Never downloads.
    func prepareLocalModels() async -> ModelPreparationResult   // .ready / .notDownloaded / .failed
}
```

Implemented by `LocalWhisperKitEngine` (config with `download: false` when assets exist),
`LocalParakeetEngine`, `FluidAudioOfflineDiarizationEngine`; `RoutingSpeechToTextProvider`
forwards to its children. `AppModel.startMeeting` launches a `.utility` task **after** both capture
channels are confirmed active: Whisper first (needed by A4), then Parakeet. The diarizer is
prepared right after Stop, in parallel with microphone transcription (it is used ~1 minute later
and costs memory during the call otherwise).

If a model is not downloaded, warm-up reports `.notDownloaded`; the recording screen shows
"Los modelos se descargarán al terminar" and download happens post-stop exactly as today.

Risks to measure: resident memory with Whisper (626 MB) + Parakeet (~470 MB) loaded during a
video call; CPU/ANE contention with the call app. The benchmark records peak RSS.

## A4 — Language identification during recording

Problem: in the 8-case suite LID took 93.7 s of 185.4 s, all after Stop. The evidence files are
AAC M4A being written, so they cannot be read mid-recording.

### Design

1. **Analysis taps (side branches, not evidence):**
   - Microphone: a separate `AVAudioEngine` input tap, running alongside the unchanged
     `AVAudioRecorder`. Converted to 16 kHz mono float. Its start host time vs. the recorder's start
     is recorded so observation times map to file time (expected offset ≪ the 2 s minimum window).
   - System audio: in the existing `SCStreamOutput` handler, after the sample is appended to the
     writer, a copy is pushed into a bounded lock-free queue; if the analyzer falls behind, samples
     are dropped and counted, never blocking the writer queue.
2. **`LiveLanguageIdentificationSession`** (actor, one per channel): streaming version of the
   existing energy detector (same −60 dBFS clamp, same 500 ms joining) + the existing
   `LanguageAnalysisWindowPlanner` rules (2–20 s windows, complete turns kept separate). Each closed
   window is sent to the warm Whisper `detectLanguage(audioArray:)` at `.utility` priority.
   Output: `AcousticLanguageObservation`s on the file timeline, plus coverage/drop statistics.
3. **Post-stop reuse with a strict fallback:** `RoutingSpeechToTextProvider` receives the live
   observations through a new optional `TranscriptionRequest.precomputedLanguageObservations`
   (with source stats). It still runs the energy detector on the final file to plan windows, then:
   - a planned window ≥ 80 % covered by live observations reuses them;
   - uncovered windows (e.g. the last seconds, dropped samples) are identified post-hoc as today;
   - if the live session failed, dropped > 2 % of samples, or its time mapping is unknown, all live
     observations are discarded and LID runs exactly as today.
   The routing rules (`ConservativeLanguageRouter`, `CatalanTranscriptionRegionPlanner`) are unchanged.
4. **Provenance:** the version's `TranscriptionEngineMetadata.parameters` records
   `languageEvidence = live | postHoc | mixed`, live coverage and dropped-sample ratio — no schema change.

Why not switch the microphone to `AVAudioEngine` for both writing and analysis: it would change the
evidence capture path that Phase 2S/3E hardened. A side tap keeps that risk out of A.

Expected effect: in the dominant ES-only/EN-only case, post-stop work becomes Parakeet only
(65–127× real time) plus diarization; for Catalan meetings, LID is done and only regional/whole
Whisper decoding remains.

## A5 — Automatic vocabulary

Today `transcribe` passes `contextualTerms: [meeting.title]`.

- **Local calendar (EventKit, read-only, approved D1):** when the New Meeting sheet opens,
  `CalendarContextProvider` looks for the local calendar event overlapping now (or starting within
  10 minutes). Its title pre-fills an empty meeting title and its attendee display names (never
  e-mail addresses) become vocabulary candidates. Calendar access is requested only on first use;
  denial or no event leaves the fields empty. Attendee names that exactly match a local `Person`
  display name are pre-selected as planned attendees (user can untick); others are used only as
  vocabulary, never auto-created as people.
- `NewMeetingView` gets two optional fields: **Asistentes** (multi-select from local `Person`s,
  pre-filled from the calendar) and **Términos** (free text, comma-separated, for companies or
  anything else).
- Stored in the meeting payload as `plannedAttendeePersonIDs: [UUID]` and `contextTerms: [String]`
  (calendar names that match no Person are stored in `contextTerms` before the manual terms)
  (`decodeIfPresent`, default empty). These are *planned attendance*, not `MeetingParticipant`
  (which stays reserved for confirmed links and is pruned by unlink logic).
- `ContextualVocabularyBuilder` (pure): `[title] + attendee display names + context terms`, passed
  through the existing `ContextualVocabulary.sanitize` (dedup, 3–60 chars, max 12). Priority order is
  title, then names, then companies; overflow is dropped deterministically and recorded in
  engine parameters (`vocabularyTermCount`, `vocabularyTruncated`).
- Still prompt guidance only; no post-hoc text replacement.

**Honest limit:** Parakeet ignores contextual terms (its CTC boosting path is unbenchmarked). Since
ES-only/EN-only meetings route to Parakeet, auto-vocabulary helps only WhisperKit paths (Catalan,
gap repair). Enabling Parakeet boosting is a separate benchmarked change, not part of A.

## Tests (deterministic, no models, no private audio)

- AppModel: Stop triggers the chain; stage order; silent channel skipped; failed stage continues;
  cancel keeps completed stages; chain never runs on a meeting with existing transcript/diarization/
  labels; interrupted → resume; manual buttons disabled while running; warnings collected instead of
  `errorMessage`.
- Proposals: one-to-one suggestion; many candidates; already-assigned excluded; nothing persisted
  until confirm; leakage-blocked segments unaffected.
- Warm-up: `.notDownloaded` never downloads; warm-up failure does not affect recording.
- Live LID: streaming detector matches the file detector on synthetic PCM; window planner parity;
  router reuses ≥ 80 % covered windows, fills gaps post-hoc, discards on drops/failure; routing
  decision identical to post-hoc on the same observations.
- Vocabulary: order, dedup, 12-term cap, truncation recorded.
- Persistence: legacy payload decodes with `processingState == nil` and empty planned attendees.

## Benchmark: time-to-ready, before vs after

New opt-in test `TimeToReadyBenchmarkTests` (skipped unless `TWINVAULT_TTR_*` env vars are set;
private audio and outputs stay outside the repo, aggregate numbers go to `BENCHMARKS.md`):

- **Before:** cold process, current sequence executed programmatically (Transcribe Meeting → Detect
  Speakers), excluding human click latency. Measured: Stop → last stage done.
- **After:** warm-up time measured separately (it happens during recording); live LID simulated by
  streaming each channel file through `LiveLanguageIdentificationSession` (its real-time factor is
  reported to prove it keeps up); then the chain. Measured: Stop → `readyForReview`.
- Also reported: routing decision equality before/after, segment-text equality (or diff), peak RSS,
  live LID drop ratio.
- Fixtures: (a) one or two of Emilio's own two-channel TwinVault meetings already in the local vault
  (see D3); (b) the existing public 8-case suite (single channel) for the LID share.

## Delivery plan (after approval)

*Implemented 2 Dec 2026 on local branch `step-a-automatic-flow` (worktree `~/dev/wt-twinvault-step-a`).
A1, A5 and A2 landed together in one commit; the order below is otherwise as delivered.*

Branch `step-a-automatic-flow` from `main`, local only, no push. Commits in this order, each with tests:
1. A1 default + A5 vocabulary/planned attendees (smallest, independently useful);
2. A2 chain + processing state + proposals;
3. A3 warm-up;
4. A4 live LID;
5. benchmark test + `BENCHMARKS.md` entry + README/ARCHITECTURE phase notes.

## Decisions needed from Emilio

*1 Dec 2026: D2, D3 and D4 approved as proposed («D2-D4 ok»). D1 approved: vocabulary filled automatically from the local Calendar (event title + attendee names) plus an optional free-text field; Company OS Fichas only once a direct connection exists, not in A («ok»).*

- **D1 — Vocabulary source.** Updated option, since reading the Mac's local Calendar (EventKit)
  was approved for TwinVault on 1 Dec: when recording starts, take the title and attendee display
  names of the local calendar event that overlaps now (read-only, on-device, no network), pre-fill the
  attendee list for confirmation, and keep a free-text "Empresas / términos" field. Company OS Fichas
  stay out of A (no reader, no network). Calendar attendees not matching a local `Person` are used only
  as vocabulary terms, never auto-created as people.
- **D2 — Downloads during a call.** Proposal: never download models while recording; if missing,
  download after Stop as today. OK?
- **D3 — Benchmark audio.** May the benchmark use one or two of your existing two-channel meetings
  from the local vault (processing stays on this Mac, only aggregate timings go into `BENCHMARKS.md`)?
  If yes, which ones (or "the two most recent with system audio")?
- **D4 — Scope.** Keep the Spanish UI / 3-zone meeting screen (last row of §5A) out of A as a
  separate A-bis? Proposal: yes.
