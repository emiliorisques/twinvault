import AppKit
import Foundation

/// What happened when the draft was handed to Mail. Neither macOS path
/// confirms that the compose window really appeared, so the UI words it
/// neutrally («Se ha pedido a Mail…»), never «Borrador abierto».
enum MailDraftOpenResult: Equatable, Sendable {
    /// Handed to Mail with recipients, subject and body.
    case handedToMail
    /// The body was too long for a `mailto:` URL: Mail got recipients and
    /// subject, and the body was copied to the clipboard.
    case handedToMailBodyOnClipboard
    /// Recipients and subject alone were already too long for a `mailto:`
    /// URL: Mail was not opened, and the whole draft was copied.
    case draftOnClipboard
    case failed

    /// Mail was asked to open a draft.
    var succeeded: Bool { self == .handedToMail || self == .handedToMailBodyOnClipboard }
}

/// Opens a new, unsent draft in Mail («Compartir resumen»). TwinVault never
/// sends anything: the owner reviews, edits and presses Send in Mail.
@MainActor
protocol MailDraftOpening: AnyObject {
    func openDraft(_ draft: MailDraft) -> MailDraftOpenResult
    /// Called later if Mail reports that it could not open the draft.
    var onLateFailure: (@MainActor (String) -> Void)? { get set }
}

/// Apple Mail through the system's compose-email sharing service when Mail is
/// the default mail app (no length limit); otherwise a locally built
/// `mailto:` URL opened explicitly with Mail. A `mailto:` longer than
/// `SummaryShareComposer.maximumMailtoLength` carries only recipients and
/// subject, and the body goes to the clipboard; if that is still too long,
/// Mail is not opened and the whole draft goes to the clipboard. Nothing
/// goes over the network: Mail only shows the draft.
@MainActor
final class AppleMailDraftOpener: MailDraftOpening {
    static let mailBundleIdentifier = "com.apple.mail"
    var onLateFailure: (@MainActor (String) -> Void)?

    func openDraft(_ draft: MailDraft) -> MailDraftOpenResult {
        if mailIsDefaultMailApp,
           let service = NSSharingService(named: .composeEmail),
           service.canPerform(withItems: [draft.body]) {
            service.recipients = draft.recipients
            service.subject = draft.subject
            service.perform(withItems: [draft.body])
            return .handedToMail
        }
        return Self.handOffByMailto(
            draft,
            open: { openWithMail($0) },
            copy: { text in
                NSPasteboard.general.clearContents()
                return NSPasteboard.general.setString(text, forType: .string)
            }
        )
    }

    /// The `mailto:` path, with the system calls passed in. `open` returns
    /// false when Mail is not installed; the clipboard is then left alone.
    /// When no URL fits, Mail is not opened and the whole draft is copied.
    static func handOffByMailto(
        _ draft: MailDraft, open: (URL) -> Bool, copy: (String) -> Bool
    ) -> MailDraftOpenResult {
        guard let plan = SummaryShareComposer.mailtoPlan(for: draft) else {
            return copy(SummaryShareComposer.clipboardText(for: draft)) ? .draftOnClipboard : .failed
        }
        guard open(plan.url) else { return .failed }
        guard plan.bodyOnClipboard else { return .handedToMail }
        return copy(draft.body) ? .handedToMailBodyOnClipboard : .failed
    }

    private func openWithMail(_ url: URL) -> Bool {
        guard let mail = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.mailBundleIdentifier) else {
            return false
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: mail, configuration: configuration) { [weak self] _, error in
            guard let error else { return }
            let message = "Mail no pudo abrir el borrador: \(error.localizedDescription)"
            Task { @MainActor in self?.onLateFailure?(message) }
        }
        return true
    }

    /// The compose-email service uses the default mail app; it is used only
    /// when that app is Mail.
    private var mailIsDefaultMailApp: Bool {
        guard let probe = URL(string: "mailto:"),
              let handler = NSWorkspace.shared.urlForApplication(toOpen: probe) else { return false }
        return Bundle(url: handler)?.bundleIdentifier == Self.mailBundleIdentifier
    }
}
