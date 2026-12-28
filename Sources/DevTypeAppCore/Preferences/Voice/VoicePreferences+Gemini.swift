import AppKit
import ExpanderEngine

// MARK: - Gemini API key and cloud-audio consent

extension VoicePreferencesViewController {

    /// Fills `geminiConfigContainer`, which the engine card shows only while Gemini is selected.
    func configureGeminiConfiguration() {
        // Gemini API Configuration Box
        geminiConfigContainer.orientation = .vertical
        geminiConfigContainer.alignment = .leading
        geminiConfigContainer.spacing = 6
        geminiConfigContainer.translatesAutoresizingMaskIntoConstraints = false

        let initialCredential = geminiCredential
        let geminiLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.gemini.keyLabel"),
            style: .caption, weight: .medium,
            color: DevTypeTheme.textPrimary
        )

        geminiAPIKeyField.translatesAutoresizingMaskIntoConstraints = false
        geminiAPIKeyField.dtBindFont(style: .footnote)
        geminiAPIKeyField.placeholderString = loc.s(initialCredential.placeholderKey)
        geminiAPIKeyField.delegate = self
        geminiAPIKeyField.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
        geminiAPIKeyField.setAccessibilityLabel(loc.s("prefs.voice.gemini.keyLabel"))
        geminiAPIKeyField.setAccessibilityTitleUIElement(geminiLabel)

        let keyPill = PillBadgeView(
            text: loc.s(initialCredential.statusKey),
            tint: initialCredential.tint,
            showsDot: true
        )
        keyPill.translatesAutoresizingMaskIntoConstraints = false
        geminiKeyStatusPill = keyPill

        let saveBtn = CapsuleButton(
            title: loc.s("prefs.voice.gemini.saveValidate"),
            symbol: "key.fill",
            style: .primary,
            target: self,
            action: #selector(geminiKeySaveClicked)
        )
        geminiKeySaveButton = saveBtn

        let deleteBtn = CapsuleButton(
            title: loc.s("prefs.voice.gemini.delete"),
            symbol: "trash",
            style: .destructive,
            target: self,
            action: #selector(geminiKeyDeleteClicked)
        )
        geminiKeyDeleteButton = deleteBtn

        let geminiActionsRow = NSStackView(views: [geminiAPIKeyField, keyPill, saveBtn, deleteBtn])
        geminiActionsRow.orientation = .horizontal
        geminiActionsRow.spacing = 8
        geminiActionsRow.alignment = .centerY
        geminiActionsRow.translatesAutoresizingMaskIntoConstraints = false

        let geminiSubHint = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.gemini.hint"),
            style: .tiny,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )

        // On a row of its own: the key row is already as wide as the card.
        let saveAnywayButton = CapsuleButton(
            title: loc.s("prefs.voice.gemini.saveAnyway"),
            symbol: "key.fill",
            style: .secondary,
            target: self,
            action: #selector(geminiKeySaveAnywayClicked)
        )
        saveAnywayButton.isHidden = true
        geminiKeySaveAnywayButton = saveAnywayButton
        let getKeyButton = CapsuleButton(
            title: loc.s("prefs.voice.gemini.getKey"),
            symbol: "arrow.up.right.square",
            style: .secondary,
            target: self,
            action: #selector(geminiGetKeyClicked)
        )
        let actionBar = AdaptiveButtonBar(buttons: [saveAnywayButton, getKeyButton])
        geminiKeyActionBar = actionBar

        let cloudDisclosure = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.cloudDisclosure"),
            style: .micro,
            color: DevTypeTheme.statusOrange,
            wrapping: true
        )
        let cloudConsentRow = makeToggleRow(
            title: loc.s("prefs.voice.cloudConsent"),
            toggle: geminiCloudConsentSwitch,
            action: #selector(geminiCloudConsentChanged)
        )

        geminiConfigContainer.addArrangedSubview(geminiLabel)
        geminiConfigContainer.addArrangedSubview(geminiActionsRow)
        geminiConfigContainer.addArrangedSubview(actionBar)
        geminiConfigContainer.addArrangedSubview(geminiSubHint)
        geminiConfigContainer.addArrangedSubview(cloudDisclosure)
        geminiConfigContainer.addArrangedSubview(cloudConsentRow)
        actionBar.widthAnchor.constraint(equalTo: geminiConfigContainer.widthAnchor).isActive = true
        cloudDisclosure.widthAnchor.constraint(equalTo: geminiConfigContainer.widthAnchor).isActive = true
        cloudConsentRow.widthAnchor.constraint(equalTo: geminiConfigContainer.widthAnchor).isActive = true
        updateGeminiKeySaveAvailability()
    }

    @objc private func geminiCloudConsentChanged() {
        VoicePreferences.hasCloudAudioConsent = geminiCloudConsentSwitch.state == .on
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        reload()
    }

    @objc private func geminiKeySaveClicked() {
        let key = geminiAPIKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }

        withdrawUnverifiedGeminiKeyOffer()
        geminiKeyValidationTask?.cancel()
        let request = geminiKeyValidationLifecycle.begin()
        geminiKeySaveButton?.isEnabled = false
        geminiKeySaveButton?.title = loc.s("prefs.voice.gemini.validating")
        geminiKeyStatusPill?.update(
            text: loc.s("prefs.voice.gemini.validatingKey"),
            tint: DevTypeTheme.accent
        )

        let validate = setupEnvironment.validateGeminiKey
        geminiKeyValidationTask = Task { [weak self] in
            let result = await validate(key)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.geminiKeyValidationLifecycle.claim(
                          request,
                          draftMatches: self.geminiAPIKeyField.transientValue
                              .trimmingCharacters(in: .whitespacesAndNewlines) == key
                      ) else { return }
                self.geminiKeyValidationTask = nil
                defer { self.onLocalizationBlockingOperationDidEnd?() }

                self.finishGeminiKeyValidation(GeminiValidationDisplayState.resolve(result), key: key)
            }
        }
    }

    /// Only a verified key is stored without asking. After an inconclusive check the key stays in
    /// the field, and Save Anyway is the user's decision to keep it.
    private func finishGeminiKeyValidation(_ validation: GeminiValidationDisplayState, key: String) {
        if validation == .valid {
            storeGeminiKey(key, outcome: loc.s(validation.localizationKey), tint: DevTypeTheme.statusGreen)
        } else {
            if validation.allowsSavingUnverified {
                geminiUnverifiedKeyOffer = GeminiUnverifiedKeyOffer(draft: key)
            }
            presentGeminiKeyOutcome(
                loc.s("prefs.voice.gemini.notSaved", loc.s(validation.localizationKey)),
                tint: DevTypeTheme.statusOrange
            )
        }
        finishGeminiKeyValidationControls()
    }

    @objc private func geminiKeySaveAnywayClicked() {
        let key = geminiKeyDraft
        guard let offer = geminiUnverifiedKeyOffer, offer.covers(key) else {
            withdrawUnverifiedGeminiKeyOffer()
            return
        }
        // Withdrawn first: the reload inside must repaint the pill from the Keychain.
        withdrawUnverifiedGeminiKeyOffer()
        let didSave = storeGeminiKey(
            key,
            outcome: loc.s("prefs.voice.gemini.savedUnverified"),
            tint: DevTypeTheme.statusOrange
        )
        // A refused save leaves the key in the field, and the check behind the offer still stands.
        if !didSave { geminiUnverifiedKeyOffer = offer }
        updateGeminiKeySaveAvailability()
    }

    @objc private func geminiGetKeyClicked() {
        guard let url = URL(string: "https://aistudio.google.com/apikey") else { return }
        setupEnvironment.openURL(url)
    }

    @discardableResult
    private func storeGeminiKey(_ key: String, outcome: String, tint: NSColor) -> Bool {
        do {
            try setupEnvironment.saveGeminiKey(key)
        } catch {
            presentGeminiKeychainFailure(action: .save, error: error)
            return false
        }
        geminiAPIKeyField.stringValue = ""
        geminiAPIKeyField.placeholderString = loc.s("prefs.voice.gemini.placeholder.saved")
        reload()
        presentGeminiKeyOutcome(outcome, tint: tint)
        return true
    }

    private func presentGeminiKeyOutcome(_ text: String, tint: NSColor) {
        geminiKeyStatusPill?.update(text: text, tint: tint)
        statusAnnouncer.announce(text, deduplicate: false)
    }

    private var geminiKeyDraft: String {
        geminiAPIKeyField.transientValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Checking an empty field would do nothing, so the button says so.
    func updateGeminiKeySaveAvailability() {
        geminiKeySaveButton?.isEnabled = !geminiKeyValidationLifecycle.isActive && !geminiKeyDraft.isEmpty
        geminiKeySaveAnywayButton?.isHidden = geminiUnverifiedKeyOffer == nil
        geminiKeyActionBar?.invalidateLayout()
    }

    private func withdrawUnverifiedGeminiKeyOffer() {
        geminiUnverifiedKeyOffer = nil
        geminiKeySaveAnywayButton?.isHidden = true
        geminiKeyActionBar?.invalidateLayout()
    }

    @objc private func geminiKeyDeleteClicked() {
        // Delete is an explicit revocation and therefore wins over every older validation, even
        // when URLSession has already received a response and ignores task cancellation.
        invalidateGeminiKeyValidation(resetPresentation: true)
        do {
            try setupEnvironment.deleteGeminiKey()
            geminiAPIKeyField.stringValue = ""
            geminiAPIKeyField.placeholderString = loc.s("prefs.voice.gemini.placeholder.paste")
            reload()
        } catch {
            presentGeminiKeychainFailure(action: .delete, error: error)
        }
    }

    private func finishGeminiKeyValidationControls() {
        geminiKeySaveButton?.title = loc.s("prefs.voice.gemini.saveValidate")
        updateGeminiKeySaveAvailability()
    }

    func invalidateGeminiKeyValidation(resetPresentation: Bool) {
        let wasValidating = geminiKeyValidationLifecycle.isActive
        let hadOffer = geminiUnverifiedKeyOffer != nil
        withdrawUnverifiedGeminiKeyOffer()
        geminiKeyValidationTask?.cancel()
        geminiKeyValidationTask = nil
        geminiKeyValidationLifecycle.invalidate()
        if wasValidating {
            onLocalizationBlockingOperationDidEnd?()
        }
        guard resetPresentation, wasValidating || hadOffer else { return }
        finishGeminiKeyValidationControls()
        refreshGeminiCredentialPresentation(state: setupEnvironment.readGeminiKey())
    }

    func refreshGeminiCredentialPresentation(state: GeminiAPIKeyStore.ReadState) {
        geminiCredential = GeminiCredentialDisplayState.resolve(state)
        guard !geminiKeyValidationLifecycle.isActive else { return }
        // The pill explains why Save Anyway is on offer, so both stay until the offer goes.
        guard geminiUnverifiedKeyOffer == nil else { return }
        let credential = geminiCredential
        geminiKeyStatusPill?.update(
            text: loc.s(credential.statusKey),
            tint: credential.tint
        )
        if geminiAPIKeyField.stringValue.isEmpty {
            geminiAPIKeyField.placeholderString = loc.s(credential.placeholderKey)
        }
    }

    private enum GeminiKeychainAction { case save, delete }

    private func presentGeminiKeychainFailure(action: GeminiKeychainAction, error: Error) {
        let nsError = error as NSError
        let titleKey: String
        let messageKey: String
        let pillKey: String
        switch action {
        case .save:
            titleKey = "prefs.voice.keychain.saveFailed.title"
            messageKey = "prefs.voice.keychain.saveFailed.message"
            pillKey = "prefs.voice.keychain.saveFailed.pill"
        case .delete:
            titleKey = "prefs.voice.keychain.deleteFailed.title"
            messageKey = "prefs.voice.keychain.deleteFailed.message"
            pillKey = "prefs.voice.keychain.deleteFailed.pill"
        }
        DevTypeLog.voice.error(
            "[Voice] Gemini Keychain operation failed domain=\(nsError.domain, privacy: .public) code=\(nsError.code, privacy: .public)"
        )
        geminiKeyStatusPill?.update(text: loc.s(pillKey), tint: DevTypeTheme.statusOrange)
        DevTypeAlert.warn(title: loc.s(titleKey), message: loc.s(messageKey), window: view.window)
    }

}
