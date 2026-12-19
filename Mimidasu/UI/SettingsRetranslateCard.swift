import SwiftUI

/// RE-TRANSLATE settings card: which engine the transcript row's
/// re-translate button uses, as a custom dropdown. The collapsed control is
/// the selection card — the current option's title over its description —
/// and clicking it opens a popover of option cards. The session engine is
/// always offered; every other option lists only while it differs from the
/// live session engine — an Apple model hides while the live Apple session
/// runs that same model de facto, and a configured external hides while it
/// is the attached provider. The marker toggle controls the muted
/// "· via <engine>" provenance suffix on retried rows.
struct SettingsRetranslateCard: View {
    @Bindable private var model: AppModel
    @Bindable private var settings: TranslationSettings
    @State private var showsOptions = false

    /// One engine option in the dropdown.
    private struct Option: Identifiable {
        let engine: RetranslateEngine
        let title: String
        let subtitle: String
        var id: String {
            engine.rawValue
        }
    }

    init(model: AppModel, settings: TranslationSettings) {
        _model = Bindable(wrappedValue: model)
        _settings = Bindable(wrappedValue: settings)
    }

    /// The card's decision snapshot for the persisted target.
    private var plan: RetranslatePlan {
        model.retranslate.plan(surface: .live, target: settings.targetLanguage)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            KickerLabel("RE-TRANSLATE", color: Palette.label)
            selectionCard
            Text("Only providers with a configured API key appear here.")
                .font(.system(size: 10.5))
                .foregroundStyle(Palette.mutedText)
            settingsDivider()
            markerToggle
            settingsDivider()
            archiveConcurrencySection
        }
        .padding(16)
        .cardSurface(shadow: Palette.cardShadow)
    }

    /// The provenance marker switch, drawn with the accent checkbox style.
    private var markerToggle: some View {
        Toggle(isOn: $settings.showsRetranslateMarker) {
            Text("Show provider on re-translated lines")
                .font(.system(size: 12.5))
                .foregroundStyle(Palette.secondaryText)
        }
        .toggleStyle(AccentCheckboxStyle())
        .settingsLinkCursor()
    }

    /// Whole-session archive-run concurrency: segmented bound over the
    /// persisted levels, with the scope caption spelling out which runs
    /// it never touches.
    private var archiveConcurrencySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Archive bulk translation")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Palette.secondaryText)
            Picker(
                "Archive translation concurrency",
                selection: $settings.archiveConcurrencyLevel
            ) {
                ForEach(ArchiveConcurrencyLevel.allCases, id: \.self) { level in
                    Text("\(level.rawValue)")
                        .tag(level)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Archive translation concurrency")
            Text("Applies to whole-session archive runs only — not the per-row re-translate button or live sessions. "
                + "Apple, Google and DeepL runs always stay one at a time, as does \"1\". "
                + "Lowering takes effect immediately (new launches stop, airborne work still lands); raising applies next run.")
                .font(.system(size: 10.5))
                .foregroundStyle(Palette.mutedText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Selection card

    /// The collapsed control: the current option's title on top, its
    /// description underneath, and a chevron that flips while the popover is
    /// up.
    private var selectionCard: some View {
        Button {
            showsOptions = true
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(displayed.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Palette.primaryText)
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Palette.mutedText)
                        .rotationEffect(.degrees(showsOptions ? 180 : 0))
                        .animation(.easeOut(duration: 0.15), value: showsOptions)
                }
                Text(displayed.subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Palette.mutedText)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .cardSurface(
            radius: 11,
            fill: Palette.tileFill,
            stroke: showsOptions ? Palette.accent.opacity(0.55) : Palette.cardStroke
        )
        .hoverHighlight(
            RoundedRectangle(cornerRadius: 11, style: .continuous),
            tint: Palette.accent, opacity: 0.06
        )
        .settingsLinkCursor()
        .accessibilityLabel("Re-translate engine: \(displayed.title)")
        .popover(isPresented: $showsOptions, arrowEdge: .bottom) {
            optionsMenu
        }
    }

    /// The option the selection card renders: the plan's displayed engine,
    /// matched to its listed option. The session option is the defensive
    /// fallback — the plan always lists it.
    private var displayed: Option {
        let engine = plan.displayedEngine
        return options.first(where: { listed in listed.engine == engine }) ?? sessionOption
    }

    // MARK: - Options popover

    private var optionsMenu: some View {
        // Every configured provider can be listed; a content-sized popover
        // would run off smaller screens at full provider counts.
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(options) { option in
                    optionCard(option)
                }
            }
            .padding(10)
        }
        .frame(width: 300)
        .frame(maxHeight: 420)
    }

    /// One option card: title over description, checkmarked while it is the
    /// displayed option. The checkmark keys off the displayed engine (not
    /// the persisted value) so the row matching the collapsed card is always
    /// the highlighted one — they diverge when a filtered-out selection
    /// degrades to a different listed option. The inert-click guard stays on
    /// the persisted value: clicking the displayed-but-not-persisted row
    /// still writes (pinning the degrade, e.g. `.session`), while clicking
    /// the already-persisted row stays a no-op that cannot re-raise the
    /// disclosure.
    private func optionCard(_ option: Option) -> some View {
        let isDisplayed = option.engine == displayed.engine
        let isPersisted = option.engine == settings.retranslateEngine
        return Button {
            // The persisted row is inert: re-running the action would
            // re-raise the privacy disclosure sheet for a no-op pick.
            guard !isPersisted else { return }
            model.retranslate.selectRetranslateEngine(option.engine)
            showsOptions = false
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(option.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Palette.primaryText)
                    Spacer()
                    if isDisplayed {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(Palette.accent)
                    }
                }
                Text(option.subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Palette.mutedText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .cardSurface(
            radius: 10,
            fill: isDisplayed ? Palette.accent.opacity(0.08) : Palette.cardFill,
            stroke: isDisplayed ? Palette.accent.opacity(0.55) : Palette.cardStroke
        )
        .hoverHighlight(
            RoundedRectangle(cornerRadius: 10, style: .continuous),
            isEnabled: !isPersisted,
            tint: Palette.accent, opacity: 0.06
        )
        .settingsLinkCursor(isEnabled: !isPersisted)
        .accessibilityLabel("\(option.title). \(option.subtitle)")
        .accessibilityAddTraits(isDisplayed ? [.isSelected] : [])
    }

    // MARK: - Options

    private var options: [Option] {
        plan.options.compactMap { planOption in
            option(for: planOption)
        }
    }

    /// Maps one plan option to its dropdown card. The title and description
    /// helpers remain the single source of the card copy.
    private func option(for planOption: RetranslateOption) -> Option? {
        let engine = planOption.engine
        if let provider = engine.provider {
            return externalOption(for: provider)
        }
        switch engine {
        case .session:
            return sessionOption
        case .appleFast:
            return appleFastOption
        case .appleHighFidelity:
            return appleIntelligenceOption
        default:
            return nil
        }
    }

    private var sessionOption: Option {
        Option(
            engine: .session,
            title: RetranslateEngine.session.displayName,
            subtitle: "Same as active engine"
        )
    }

    private var appleFastOption: Option {
        Option(
            engine: .appleFast,
            title: RetranslateEngine.appleFast.displayName,
            subtitle: "Traditional machine translation — may need to download a language pack on first use"
        )
    }

    private var appleIntelligenceOption: Option {
        Option(
            engine: .appleHighFidelity,
            title: RetranslateEngine.appleHighFidelity.displayName,
            subtitle: "\(RetranslateEngine.appleHighFidelity.displayName) translation — high fidelity LLM based translation engine using Apple Foundation Model"
        )
    }

    private func externalOption(for provider: TranslationProvider) -> Option? {
        guard let engine = RetranslateEngine(provider: provider) else { return nil }
        // The title names the **engine**, like every other row in this list
        // (and like the archive engine picker): the DeepL subscription tier
        // is a provider fact, and an engine row must not wear it.
        return Option(
            engine: engine,
            title: engine.displayName,
            subtitle: "External — retranslates the sentence over the internet"
        )
    }
}
