import SwiftUI

/// Which window presents a held cloud-disclosure intent: the main
/// window and the archive window each present only the bulk-run intents
/// their own rows raised; Settings presents the provider-switch and
/// re-translate intents. The slot is shared, so the filter is what keeps
/// one window's sheet from rising in another.
enum CloudDisclosurePresenter {
    case mainWindow
    case archiveWindow
    case settings

    /// Whether this presenter owns `pending`.
    func presents(_ pending: PendingCloudDisclosure) -> Bool {
        switch pending {
        case .providerSwitch, .retranslateEngine:
            self == .settings
        case let .archiveTranslation(_, _, _, archivePresenter):
            (self == .mainWindow && archivePresenter == .mainWindow)
                || (self == .archiveWindow && archivePresenter == .archiveWindow)
        }
    }
}

/// The cloud-disclosure sheet for one window: the filtered binding over
/// the shared held intent, the sheet itself, and the sentence-count
/// lookup. Writing nil — the sheet's dismissal — declines the held
/// slot; decline is idempotent, so a dismissal after an explicit
/// Decline changes nothing. Confirming applies the presented intent,
/// not whatever the slot holds by then.
struct CloudDisclosureSheetModifier: ViewModifier {
    let model: AppModel
    let presenter: CloudDisclosurePresenter

    func body(content: Content) -> some View {
        content.sheet(item: disclosureBinding) { disclosure in
            CloudDisclosureSheet(
                intent: disclosure,
                sentenceCount: model.cloudDisclosureSentenceCount(disclosure),
                onConfirm: { model.translationSession.confirmDisclosure(disclosure) },
                onDecline: { model.translationSession.declineDisclosure() }
            )
        }
    }

    private var disclosureBinding: Binding<PendingCloudDisclosure?> {
        Binding(
            get: {
                guard let pending = model.translationSession.providerAwaitingDisclosure,
                      presenter.presents(pending)
                else { return nil }
                return pending
            },
            set: { newValue in
                if newValue == nil {
                    model.translationSession.declineDisclosure()
                }
            }
        )
    }
}

extension View {
    /// Attaches the cloud-disclosure sheet for `presenter`'s window.
    func cloudDisclosureSheet(
        _ model: AppModel, presenter: CloudDisclosurePresenter
    ) -> some View {
        modifier(CloudDisclosureSheetModifier(model: model, presenter: presenter))
    }
}

/// The settings sheets' shared scaffold: kicker, bold title, body copy,
/// and a trailing actions row on the window surface. The two sheets
/// that wear it supply only their words and their buttons.
struct SettingsNoticeSheet<Actions: View>: View {
    let kicker: String
    let title: String
    let bodyText: String
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            KickerLabel(kicker, color: Palette.label)
            Text(title)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(Palette.primaryText)
            Text(bodyText)
                .font(.system(size: 12))
                .foregroundStyle(Palette.secondaryText)
            HStack {
                Spacer()
                actions()
            }
        }
        .padding(24)
        .frame(width: 360)
        .background(Palette.window)
    }
}

/// Confirmation shown whenever a cloud translation provider is about to
/// become active — as the live session engine (provider switch) or as the
/// re-translate engine (held intent on the translation session):
/// states plainly what will be sent to the chosen provider over the
/// internet, so the app's local-processing claim stays accurate about its
/// behavior. The copy is intent-aware — a re-translate intent sends only
/// explicitly retried lines and leaves the live engine alone, and saying
/// "sentences will be sent" would read as a provider switch. There is no
/// persisted acknowledgment — the sheet is raised on every selection of an
/// external provider, either kind.
struct CloudDisclosureSheet: View {
    let intent: PendingCloudDisclosure
    /// The sentences an archive bulk run would send — the intent's count
    /// line. Nil for the settings intents (the copy carries no count).
    var sentenceCount: Int?
    let onConfirm: () -> Void
    let onDecline: () -> Void

    private var provider: TranslationProvider {
        intent.provider
    }

    var body: some View {
        SettingsNoticeSheet(kicker: "PRIVACY", title: title, bodyText: bodyText) {
            HStack(spacing: 10) {
                SettingsPill(label: "Cancel") {
                    onDecline()
                }
                SettingsPill(label: confirmLabel, prominent: true) {
                    onConfirm()
                }
            }
        }
    }

    private var title: String {
        switch intent {
        case .providerSwitch:
            "Translate with \(provider.displayName)?"
        case .retranslateEngine:
            "Retry translations with \(provider.displayName)?"
        case .archiveTranslation:
            "Send text to \(provider.displayName)?"
        }
    }

    private var bodyText: String {
        switch intent {
        case .providerSwitch:
            "Sentences transcribed from your Mac's audio will be sent to "
                + "\(provider.displayName) over the internet to be translated. "
        case .retranslateEngine:
            "Lines you explicitly re-translate will be sent to "
                + "\(provider.displayName) over the internet to be translated. "
                + "The live translation engine is unchanged. "
        case .archiveTranslation:
            if let sentenceCount {
                ArchivedSessionSummary.sentenceCountText(sentenceCount)
                    + " will be sent from your Mac to "
                    + "\(provider.displayName) for translation."
            } else {
                "Sentences will be sent from your Mac to \(provider.displayName) "
                    + "for translation."
            }
        }
    }

    private var confirmLabel: String {
        switch intent {
        case .providerSwitch, .retranslateEngine:
            "Use \(provider.shortName)"
        case .archiveTranslation:
            "Continue"
        }
    }
}
