import SwiftUI

// Standard macOS toolbar-tabbed Settings. Three panes grouped by what
// they govern: what you hear (Speech), what gets spoken (Rewriter),
// how the app behaves (General). Replaced a single ~3-screenful
// scrolling Form — each pane now fits without scrolling.
//
// Each tab sets an explicit frame: a grouped Form has no intrinsic
// height, so without one the Settings window picks an arbitrary squat
// size and scrolls anyway. Heights are empirical (checked visually per
// tab state) and conditional where a pane's section count changes with
// a picker selection.
struct SettingsView: View {
    @Bindable var model: AppModel

    var body: some View {
        TabView {
            GeneralSettingsTab(model: model)
                .tabItem { Label("General", systemImage: "gearshape") }

            SpeechSettingsTab(model: model)
                .tabItem { Label("Speech", systemImage: "speaker.wave.2.fill") }

            RewriterSettingsTab(model: model)
                .tabItem { Label("Rewriter", systemImage: "wand.and.stars") }
        }
    }
}

private struct SpeechSettingsTab: View {
    @Bindable var model: AppModel
    @State private var apiKeyDraft: String = ""
    @FocusState private var apiKeyFocused: Bool

    var body: some View {
        Form {
            Section("Speech Engine") {
                Picker("Engine", selection: $model.preferredSpeechBackend) {
                    ForEach(SpeechBackend.allCases) { backend in
                        Text(backend.displayName)
                            .tag(backend)
                    }
                }

                Text(model.preferredSpeechBackend.detailText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if model.preferredSpeechBackend == .elevenLabs {
                elevenLabsAPIKeySection

                // Voice picker is only meaningful for ElevenLabs —
                // SystemVoice routes through the voice the user picked
                // in System Settings.
                Section("Voice") {
                    elevenLabsVoicePicker
                }
            }

            speechRateSection

            Section("Playback") {
                Picker("Back and forward buttons", selection: $model.jumpSeconds) {
                    ForEach(AppModel.jumpSecondsOptions, id: \.self) { seconds in
                        Text("\(seconds) seconds").tag(seconds)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(
            width: 520,
            height: model.preferredSpeechBackend == .elevenLabs ? 720 : 480
        )
        .onAppear {
            apiKeyDraft = model.elevenLabsAPIKey ?? ""
        }
    }

    private var elevenLabsAPIKeySection: some View {
        Section("API Key") {
            SecureField("ElevenLabs API Key", text: $apiKeyDraft, prompt: Text("sk_…"))
                .textFieldStyle(.roundedBorder)
                .focused($apiKeyFocused)
                .onSubmit { saveAPIKey() }
                .onChange(of: apiKeyFocused) { _, focused in
                    if !focused {
                        saveAPIKey()
                    }
                }

            keyValidationStatus

            Text("Stored in the macOS Keychain. Press Return or click away to save.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // The voice-list fetch doubles as key validation, so this row is
    // the field's live "did it work" answer.
    @ViewBuilder
    private var keyValidationStatus: some View {
        switch model.elevenLabsKeyValidation {
        case .notConfigured:
            EmptyView()
        case .checking:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking key…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case let .valid(voiceCount):
            Label(
                "Key verified — \(voiceCount) voice\(voiceCount == 1 ? "" : "s") loaded.",
                systemImage: "checkmark.circle.fill"
            )
            .font(.caption)
            .foregroundStyle(.green)
        case let .failed(message):
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
            Button("Try Again") {
                model.reloadElevenLabsVoices()
            }
            .font(.caption)
        }
    }

    @ViewBuilder
    private var elevenLabsVoicePicker: some View {
        let voices = model.speechController.availableVoices
        if voices.isEmpty {
            Text(model.elevenLabsAPIKey?.isEmpty == false
                 ? "Voices couldn’t be loaded — check your API key or your network connection."
                 : "Enter an API key above to load your ElevenLabs voices.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            Picker("Voice", selection: $model.preferredElevenLabsVoiceID) {
                ForEach(voices) { voice in
                    Text(voice.name)
                        .tag(Optional(voice.id))
                }
            }

            Text("Voices come from your ElevenLabs account. Create or clone more at elevenlabs.io.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var speechRateSection: some View {
        Section("Speech Rate") {
            // Bound to an Int slider — wpm is the unit the surviving
            // backends share (SystemVoice passes it to `say -r`;
            // ElevenLabs maps it onto its 0.7-1.2 speed). step:25
            // makes the slider feel snappy on macOS where the trackpad
            // gives a fairly fine value resolution otherwise.
            Slider(
                value: Binding(
                    get: { Double(model.preferredWordsPerMinute) },
                    set: { model.preferredWordsPerMinute = Int($0.rounded()) }
                ),
                in: Double(AppModel.minimumWordsPerMinute)...Double(AppModel.maximumWordsPerMinute),
                step: 25
            ) {
                Text("Speech Rate")
            } minimumValueLabel: {
                Text("Slower")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } maximumValueLabel: {
                Text("Faster")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Text("\(model.preferredWordsPerMinute) words / min")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if model.preferredWordsPerMinute != AppModel.defaultWordsPerMinute {
                    Button("Reset to Default") {
                        model.preferredWordsPerMinute = AppModel.defaultWordsPerMinute
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }

            previewButton

            if model.preferredSpeechBackend == .elevenLabs {
                Text("ElevenLabs speech is generated at its natural pace and time-stretched on your Mac, so the full range applies.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var previewButton: some View {
        Button(model.speechController.isPreviewing ? "Stop Preview" : "Preview Voice") {
            if model.speechController.isPreviewing {
                model.speechController.stopPreview()
            } else {
                model.speechController.speakPreview()
            }
        }
        .help("Speak a short sample with the current engine, voice, and rate. The rewriter is skipped.")
    }

    private func saveAPIKey() {
        let trimmed = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let newValue: String? = trimmed.isEmpty ? nil : trimmed
        guard newValue != model.elevenLabsAPIKey else {
            return
        }

        model.elevenLabsAPIKey = newValue
    }
}

private struct RewriterSettingsTab: View {
    @Bindable var model: AppModel
    // Nil until the search is done, which can take a moment the first time.
    @State private var isCommandMissing: Bool?
    @State private var isEditingInstructions = false

    var body: some View {
        Form {
            Section("Speech Text Optimization") {
                Picker("Rewriter", selection: $model.speechTextOptimizationMode) {
                    ForEach(SpeechTextOptimization.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Text(model.speechTextOptimizationMode.detailText)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                // Surface availability problems as a second-line hint
                // beneath the picker so users who've selected an unavailable
                // backend understand why playback isn't getting rewritten.
                if let unavailabilityMessage {
                    Label(unavailabilityMessage, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            if model.speechTextOptimizationMode == .claudeCLI {
                claudeCLISection
            }

            if model.speechTextOptimizationMode == .codexCLI {
                codexCLISection
            }

            if model.speechTextOptimizationMode != .off {
                Section {
                    LabeledContent("Instructions") {
                        HStack {
                            Text(model.customRewriterInstructions == nil ? "Default" : "Customized")
                            Button("Edit…") { isEditingInstructions = true }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: tabHeight)
        .sheet(isPresented: $isEditingInstructions) {
            RewriterInstructionsEditor(model: model)
        }
        .task(id: model.speechTextOptimizationMode) {
            isCommandMissing = nil
            guard let command = model.speechTextOptimizationMode.command else { return }
            isCommandMissing = await CommandSearchPath.shared.locate(command) == nil
        }
    }

    private var tabHeight: CGFloat {
        switch model.speechTextOptimizationMode {
        case .off: return 240
        case .claudeCLI: return 490
        case .codexCLI: return 640
        }
    }

    @ViewBuilder
    private var claudeCLISection: some View {
        Section("Claude CLI") {
            Picker("Model", selection: $model.claudeCLIModel) {
                ForEach(ClaudeCLIModel.allCases) { claudeModel in
                    Text(claudeModel.displayName).tag(claudeModel)
                }
            }

            Text(model.claudeCLIModel.detailText)
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("Effort", selection: $model.claudeCLIEffort) {
                ForEach(ClaudeCLIEffort.allCases) { effort in
                    Text(effort.displayName).tag(effort)
                }
            }

            Text(model.claudeCLIEffort.detailText)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var codexCLISection: some View {
        Section("Codex CLI") {
            Picker("Model", selection: $model.codexCLIModel) {
                ForEach(CodexCLIModel.allCases) { codexModel in
                    Text(codexModel.displayName).tag(codexModel)
                }
            }

            Text(model.codexCLIModel.detailText)
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("Effort", selection: $model.codexCLIEffort) {
                ForEach(CodexCLIEffort.allCases) { effort in
                    Text(effort.displayName).tag(effort)
                }
            }

            Text(model.codexCLIEffort.detailText)
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("Verbosity", selection: $model.codexCLIVerbosity) {
                ForEach(CodexCLIVerbosity.allCases) { verbosity in
                    Text(verbosity.displayName).tag(verbosity)
                }
            }

            Text(model.codexCLIVerbosity.detailText)
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("Fast mode", isOn: $model.codexCLIFastModeEnabled)

            Text("Asks for priority processing, which uses more of your ChatGPT credits. In our last comparison it saved well under a second per message on GPT-6 Luna.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var unavailabilityMessage: String? {
        guard isCommandMissing == true, let command = model.speechTextOptimizationMode.command else { return nil }
        let website = command == "claude" ? "claude.ai/code" : "developers.openai.com/codex"
        return "The \(command) command wasn’t found in the usual places or on your login shell’s PATH. Install it from \(website), or reopen Agents Aloud if you just changed your PATH. Until then, messages are spoken as written."
    }
}

private struct RewriterInstructionsEditor: View {
    let model: AppModel
    @State private var text: String
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel) {
        self.model = model
        _text = State(initialValue: model.rewriterInstructions)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rewriter Instructions")
                .font(.headline)

            Text("What the model is told to do with each message. Used for both Claude and Codex. Agents Aloud always adds a part of its own that marks where the message starts and ends.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextEditor(text: $text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(.background.secondary, in: .rect(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.separator) }
                .accessibilityLabel("Instructions")

            HStack {
                Button("Restore Default") { text = SpeechRewriterInstructions.defaultText }
                    .disabled(text == SpeechRewriterInstructions.defaultText)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    model.rewriterInstructions = text
                    dismiss()
                }
                // Return alone belongs to the text.
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(text.trimmedNonEmpty == nil)
            }
        }
        .padding(20)
        .frame(width: 620, height: 560)
    }
}

private struct GeneralSettingsTab: View {
    @Bindable var model: AppModel

    var body: some View {
        Form {
            Section("Live Speak") {
                Toggle("Automatically Live Speak new sessions", isOn: $model.autoLiveSpeakNewSessions)
                Text("When a session newly appears in the sidebar, Live Speak turns on for it and a small notice appears on screen with the option to turn it back off. Sessions already running when the app launches are unaffected.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Transcript Display") {
                Toggle("Show only messages meant for you", isOn: $model.showOnlyFinalAssistantMessages)
                Text("When on, the transcript and Live Speak include replies, questions, and full answers given along the way, and leave out short notes about work in progress. When off, they include everything the agent writes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 340)
    }
}
