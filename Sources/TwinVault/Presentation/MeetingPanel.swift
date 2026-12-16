import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

/// What the floating panel needs to remember while a meeting runs.
@MainActor
@Observable
final class MeetingPanelState {
    var isStrip = false
    var shareReminderDismissed = false
    var showingHelp = false
    var editingNoteIndex: Int?
    /// True for a moment after ⌃⌥⌘M, so the owner sees the mark was kept.
    var showsMarkConfirmation = false
}

/// Small window that stays above Teams, Meet or Zoom (also in full screen),
/// with recording status and the meeting script. macOS only; it is not part
/// of any data contract.
///
/// Screen sharing: there is no reliable way to hide a window from captures,
/// so nothing here promises it. The strip mode (button or ⌥⌘T) shrinks the
/// panel to a neutral «● 12:34» with no script or notes.
@MainActor
final class MeetingPanelController {
    static let shared = MeetingPanelController()

    nonisolated static let fullSize = NSSize(width: 340, height: 520)
    nonisolated static let stripSize = NSSize(width: 118, height: 34)

    private var panel: NSPanel?
    private var frames = PanelFrames()
    private let state = MeetingPanelState()
    private var hotKey: GlobalHotKey?
    private var markHotKey: GlobalHotKey?
    private var markConfirmationTask: Task<Void, Never>?

    func show(model: AppModel) {
        restoreExpandedFrame()
        state.shareReminderDismissed = false
        state.editingNoteIndex = nil
        if panel == nil {
            let panel = FloatingPanel(
                contentRect: NSRect(origin: .zero, size: Self.fullSize),
                // Not closable: the panel lives as long as the recording, and a
                // closed panel would keep ⌥⌘T registered with nothing to show.
                styleMask: [.titled, .resizable, .utilityWindow, .nonactivatingPanel, .fullSizeContentView],
                backing: .buffered, defer: false
            )
            panel.title = "Reunión"
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            panel.hidesOnDeactivate = false
            panel.isMovableByWindowBackground = true
            panel.isReleasedWhenClosed = false
            panel.minSize = Self.stripSize
            panel.contentView = NSHostingView(rootView: MeetingPanelView(
                state: state,
                toggleStrip: { [weak self] in self?.toggleStrip() }
            ).environment(model))
            if let screen = NSScreen.main {
                let visible = screen.visibleFrame
                panel.setFrameOrigin(NSPoint(x: visible.maxX - Self.fullSize.width - 24, y: visible.maxY - Self.fullSize.height - 24))
            }
            self.panel = panel
        }
        panel?.orderFrontRegardless()
        hotKey = nil
        hotKey = GlobalHotKey(.toggleStrip) { [weak self] in
            self?.toggleStrip()
        }
        markHotKey = nil
        markHotKey = GlobalHotKey(.markMoment) { [weak self, weak model] in
            guard let self, let model, model.markImportant() else { return }
            self.confirmMark()
        }
    }

    private func confirmMark() {
        markConfirmationTask?.cancel()
        state.showsMarkConfirmation = true
        markConfirmationTask = Task { [state] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            state.showsMarkConfirmation = false
        }
    }

    func hide() {
        hotKey = nil
        markHotKey = nil
        markConfirmationTask?.cancel()
        state.showsMarkConfirmation = false
        restoreExpandedFrame()
        panel?.orderOut(nil)
    }

    func toggleStrip() {
        guard let panel else { return }
        state.editingNoteIndex = nil
        let frame = frames.isStrip ? frames.expand(from: panel.frame) : frames.collapse(from: panel.frame)
        state.isStrip = frames.isStrip
        panel.setFrame(frame, display: true, animate: false)
    }

    /// Leaves the panel at its full size, so the next meeting never opens
    /// the full content inside a strip-sized window.
    private func restoreExpandedFrame() {
        if let panel, let frame = frames.reset(from: panel.frame) {
            panel.setFrame(frame, display: false, animate: false)
        }
        state.isStrip = false
    }
}

/// Size bookkeeping for strip mode, apart from AppKit so it can be tested.
/// Both directions keep the window's top edge where it is.
struct PanelFrames: Equatable {
    private(set) var isStrip = false
    private(set) var expandedFrame: NSRect?

    mutating func collapse(from frame: NSRect) -> NSRect {
        guard !isStrip else { return frame }
        expandedFrame = frame
        isStrip = true
        let size = MeetingPanelController.stripSize
        return NSRect(origin: NSPoint(x: frame.minX, y: frame.maxY - size.height), size: size)
    }

    mutating func expand(from frame: NSRect) -> NSRect {
        guard isStrip else { return frame }
        let size = expandedFrame?.size ?? MeetingPanelController.fullSize
        isStrip = false
        expandedFrame = nil
        return NSRect(origin: NSPoint(x: frame.minX, y: frame.maxY - size.height), size: size)
    }

    /// The full-size frame to restore before hiding or reusing the panel,
    /// or nil when it is already full size.
    mutating func reset(from frame: NSRect) -> NSRect? {
        isStrip ? expand(from: frame) : nil
    }
}

/// Floating panel that can take keyboard focus (keys 1–9, notes) when
/// clicked, without activating TwinVault's main window.
private final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// The system-wide shortcuts, for the keyboard or a Stream Deck key. None of
/// them can start or stop a recording, approve, send or delete.
enum GlobalShortcut: UInt32, CaseIterable {
    /// ⌥⌘T, only while recording.
    case toggleStrip = 1
    /// ⌃⌥⌘M, only while recording.
    case markMoment = 2
    /// ⌃⌥⌘N, while TwinVault is open: shows the «New Meeting» form.
    case newMeeting = 3

    static let signature = OSType(0x5456_4B59) // "TVKY"

    var keyCode: UInt32 {
        switch self {
        case .toggleStrip: UInt32(kVK_ANSI_T)
        case .markMoment: UInt32(kVK_ANSI_M)
        case .newMeeting: UInt32(kVK_ANSI_N)
        }
    }

    var modifiers: UInt32 {
        switch self {
        case .toggleStrip: UInt32(optionKey | cmdKey)
        case .markMoment, .newMeeting: UInt32(controlKey | optionKey | cmdKey)
        }
    }

    /// Every installed handler sees every shortcut press, so each one must
    /// answer only to its own.
    func matches(_ id: EventHotKeyID) -> Bool {
        id.signature == Self.signature && id.id == rawValue
    }
}

/// Brings up the «New Meeting» form from any app. It never records: the owner
/// still presses «Start Recording».
@MainActor
final class NewMeetingShortcut {
    static let shared = NewMeetingShortcut()
    private var hotKey: GlobalHotKey?

    func register(model: AppModel) {
        guard hotKey == nil, !Self.isTestHost else { return }
        hotKey = GlobalHotKey(.newMeeting) { [weak model] in
            guard let model else { return }
            switch Self.response(model: model, hasOpenDialog: Self.hasOpenDialog) {
            case .ignore:
                break
            case .askForAttention:
                NSApp.requestUserAttention(.informationalRequest)
            case .openForm:
                // No button keeps the focus: a key pressed before the form
                // appears must not act on the page behind it.
                for window in NSApp.windows { window.makeFirstResponder(nil) }
                model.requestNewMeeting()
                // Same as a click on the Dock icon: macOS reopens the main
                // window if it was closed or minimised.
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
            }
        }
    }

    /// The test bundle runs inside the app. There the app must not take the
    /// system-wide shortcut: the shortcut tests register it themselves, and
    /// macOS refuses a second registration of the same keys.
    static var isTestHost: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    enum Response: Equatable { case ignore, askForAttention, openForm }

    static func response(model: AppModel, hasOpenDialog: Bool) -> Response {
        // While recording (or starting) nothing happens: bringing the main
        // window to the front could show it on a shared screen.
        guard model.canRequestNewMeeting else { return .ignore }
        // With a dialog open (a form half written, deleting), TwinVault stays
        // behind and the Dock icon bounces. Coming to the front would give the
        // focus back to the dialog's button, and the next key could press it.
        return hasOpenDialog ? .askForAttention : .openForm
    }

    static var hasOpenDialog: Bool {
        NSApp.modalWindow != nil || NSApp.windows.contains { $0.attachedSheet != nil }
    }
}

/// System-wide shortcut through Carbon `RegisterEventHotKey`, which needs no
/// Accessibility permission. Released when the object goes away.
@MainActor
final class GlobalHotKey {
    nonisolated(unsafe) private var reference: EventHotKeyRef?
    nonisolated(unsafe) private var handler: EventHandlerRef?
    private let shortcut: GlobalShortcut
    private let action: () -> Void

    init?(_ shortcut: GlobalShortcut, action: @escaping () -> Void) {
        self.shortcut = shortcut
        self.action = action
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            var id = EventHotKeyID()
            guard let userData, GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &id
            ) == noErr else { return OSStatus(eventNotHandledErr) }
            let hotKey = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
            return MainActor.assumeIsolated {
                // Not ours: let the next handler see it.
                guard hotKey.shortcut.matches(id) else { return OSStatus(eventNotHandledErr) }
                hotKey.action()
                return noErr
            }
        }, 1, &eventType, context, &handler)
        guard status == noErr else { return nil }
        let id = EventHotKeyID(signature: GlobalShortcut.signature, id: shortcut.rawValue)
        // On failure `deinit` removes the handler; removing it here too would
        // release it twice.
        guard RegisterEventHotKey(
            shortcut.keyCode, shortcut.modifiers, id, GetApplicationEventTarget(), 0, &reference
        ) == noErr else { return nil }
    }

    deinit {
        if let reference { UnregisterEventHotKey(reference) }
        if let handler { RemoveEventHandler(handler) }
    }
}

// MARK: - View

struct MeetingPanelView: View {
    @Environment(AppModel.self) private var model
    @Bindable var state: MeetingPanelState
    let toggleStrip: () -> Void
    @State private var now = Date.now
    @State private var noteDraft = ""
    @FocusState private var noteFocused: Bool
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var elapsed: String {
        guard let start = model.activeSession?.meeting.startDate else { return "0:00" }
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        let h = seconds / 3600, m = (seconds % 3600) / 60, s = seconds % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    var body: some View {
        Group {
            if state.isStrip { strip } else { full }
        }
        .onReceive(timer) { now = $0 }
    }

    private var isRecording: Bool { model.activeSession != nil }

    private var strip: some View {
        Button(action: toggleStrip) {
            HStack(spacing: 6) {
                if state.showsMarkConfirmation {
                    Image(systemName: "star.fill").font(.system(size: 10)).foregroundStyle(.orange)
                } else {
                    Circle().fill(isRecording ? Color.red : Color.secondary).frame(width: 9, height: 9)
                }
                Text(elapsed).font(.system(size: 14, weight: .semibold)).monospacedDigit()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Desplegar el panel (⌥⌘T)")
    }

    private var full: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if !state.shareReminderDismissed { shareReminder }
            captureStatus
            Text("La transcripción se hará al terminar.")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            script
            Spacer(minLength: 0)
            footer
        }
        .padding(.horizontal, 14)
        .padding(.top, 26)
        .padding(.bottom, 12)
        .frame(minWidth: 280, minHeight: 300)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Circle().fill(isRecording ? Color.red : Color.secondary).frame(width: 9, height: 9)
            Text(isRecording ? "Grabando \(elapsed)" : "Sin grabar")
                .font(.headline).monospacedDigit()
                .foregroundStyle(isRecording ? Color.red : Color.secondary)
            Spacer()
            if let progress = model.scriptProgress {
                Text(progress.templateTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    private var shareReminder: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "rectangle.on.rectangle").foregroundStyle(.orange)
            Text("Si compartes pantalla, el panel puede verse: comparte solo la ventana o pulsa «Tira».")
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Button("Entendido") { state.shareReminderDismissed = true }
                .controlSize(.mini)
        }
        .padding(8)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private var captureStatus: some View {
        if let status = model.recordingCaptureStatus {
            VStack(alignment: .leading, spacing: 4) {
                channelRow("Tu micrófono", status.microphone)
                channelRow("Audio de la llamada", status.systemAudio)
            }
        }
    }

    @ViewBuilder
    private func channelRow(_ label: String, _ status: RecordingChannelStatus) -> some View {
        switch status {
        case .recording:
            Label("\(label): grabando", systemImage: "checkmark.circle.fill")
                .font(.caption).foregroundStyle(.green)
        case .notRequested:
            Label("\(label): no se graba", systemImage: "minus.circle")
                .font(.caption).foregroundStyle(.secondary)
        case .unavailable:
            Label("\(label): interrumpido", systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private var script: some View {
        if let progress = model.scriptProgress {
            HStack {
                Text("Guion").font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(progress.doneCount) de \(progress.items.count)").font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(progress.items.enumerated()), id: \.element.id) { index, item in
                        scriptRow(index: index, item: item, minutes: minutes(for: item.id))
                    }
                }
            }
            Text("Teclas 1–9 marcan cada punto cuando el panel está activo.")
                .font(.caption2).foregroundStyle(.tertiary)
        } else {
            Text("Sin guion para esta reunión.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func minutes(for itemID: String) -> Int? {
        guard let templateID = model.scriptProgress?.templateID else { return nil }
        return model.availableTemplates.first { $0.id == templateID }?.items.first { $0.id == itemID }?.minutes
    }

    @ViewBuilder
    private func scriptRow(index: Int, item: MeetingScriptProgress.ItemState, minutes: Int?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Button { model.toggleScriptItem(index) } label: {
                    Image(systemName: item.done ? "checkmark.square.fill" : "square")
                        .foregroundStyle(item.done ? Color.green : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(index < 9 ? "Marcar (\(index + 1))" : "Marcar")
                Text("\(index + 1). \(item.text)")
                    .font(.callout)
                    .strikethrough(item.done, color: .secondary)
                    .foregroundStyle(item.done ? Color.secondary : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if let minutes { Text("\(minutes)′").font(.caption).foregroundStyle(.tertiary) }
                Button {
                    // The open note is already in the model (saved while
                    // typing); switching just opens the other one.
                    noteDraft = item.note
                    state.editingNoteIndex = index
                    noteFocused = true
                } label: {
                    Image(systemName: item.note.isEmpty ? "square.and.pencil" : "note.text")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Nota de una línea")
            }
            if state.editingNoteIndex == index {
                // The setter runs only when the owner types, with this row's
                // index, so a note is kept without pressing Return and an
                // opened note never overwrites another one.
                TextField("Nota de una línea", text: Binding(
                    get: { noteDraft },
                    set: { value in
                        noteDraft = value
                        model.setScriptNote(value, at: index, typing: true)
                    }
                ))
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .focused($noteFocused)
                    .onSubmit {
                        model.setScriptNote(noteDraft, at: index)
                        state.editingNoteIndex = nil
                    }
            } else if !item.note.isEmpty {
                Text(item.note).font(.caption).foregroundStyle(.secondary).padding(.leading, 22)
            }
        }
    }

    private var footer: some View {
        HStack {
            Button(
                state.showsMarkConfirmation ? "Marcado" : "Momento",
                systemImage: state.showsMarkConfirmation ? "star.fill" : "star"
            ) { model.markImportant() }
                .disabled(!isRecording)
                .help("Marcar un momento importante (⌃⌥⌘M desde cualquier app)")
            Spacer()
            Button("Tira", systemImage: "rectangle.compress.vertical", action: toggleStrip)
                .help("Encoger a «● 12:34» sin guion ni notas (⌥⌘T)")
        }
        .controlSize(.small)
        .background(keyHandler)
    }

    /// Keys 1–9 toggle the matching point while no note is being edited.
    private var keyHandler: some View {
        Color.clear
            .focusable()
            .focusEffectDisabled()
            .onKeyPress(characters: .decimalDigits) { press in
                guard state.editingNoteIndex == nil,
                      let digit = Int(press.characters), (1...9).contains(digit) else { return .ignored }
                model.toggleScriptItem(digit - 1)
                return .handled
            }
    }
}
