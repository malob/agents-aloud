import Foundation
import Observation
import OSLog

// Presents the floating "Live Speak on" notice when a session is
// auto-enabled. A protocol seam so AppModel stays AppKit-free and
// tests can spy on presentations. The onTurnOff closure is the undo:
// it disables Live Speak for exactly the session the toast named.
@MainActor
protocol LiveSpeakToastPresenting: AnyObject {
    func presentAutoEnabledToast(
        for session: SessionSummary,
        onTurnOff: @escaping @MainActor () -> Void
    )

    // Messages are being read as written because the rewriter is failing.
    func presentRewriteFailureToast(reason: String)

    // The persistent "speech is suspended and messages are stacking
    // up" chip. Unlike the auto-enabled toast this doesn't self-
    // dismiss — its whole job is to still be there ten minutes later
    // when you've forgotten you paused. nil hides it. Actions are
    // passed per-call so the presenter keeps holding no reference
    // back to the model.
    func updateSuspendedSpeech(
        _ state: SuspendedSpeechState?,
        onResume: @escaping @MainActor () -> Void,
        onClear: @escaping @MainActor () -> Void
    )
}

// What the suspended-speech chip renders. Equatable so the presenter
// can skip rebuilding its panel when nothing user-visible changed.
struct SuspendedSpeechState: Equatable {
    enum Reason: Equatable {
        case paused
        case holding
        case failed(message: String)
    }

    let reason: Reason
    let waiting: Int
}

@MainActor
@Observable
final class AppModel {
    private static let preferredSpeechBackendKey = "preferredSpeechBackend"
    private static let preferredWordsPerMinuteKey = "preferredWordsPerMinute"
    private static let jumpSecondsKey = "jumpSeconds"
    private static let preferredElevenLabsVoiceIDKey = "preferredElevenLabsVoiceID"
    private static let speechTextOptimizationEnabledKey = "speechTextOptimizationEnabled"
    private static let speechTextOptimizationModeKey = "speechTextOptimizationMode"
    private static let customRewriterInstructionsKey = "customRewriterInstructions"
    private static let claudeCLIModelKey = "claudeCLIModel"
    private static let claudeCLIEffortKey = "claudeCLIEffort"
    private static let codexCLIModelKey = "codexCLIModel"
    private static let codexCLIEffortKey = "codexCLIEffort"
    private static let codexCLIVerbosityKey = "codexCLIVerbosity"
    private static let codexCLIFastModeEnabledKey = "codexCLIFastModeEnabled"
    private static let showOnlyFinalAssistantMessagesKey = "showOnlyFinalAssistantMessages"
    private static let autoLiveSpeakNewSessionsKey = "autoLiveSpeakNewSessions"
    static let defaultKeychainService = "me.malob.agentsaloud"
    static let elevenLabsAPIKeyAccount = "elevenlabs_api_key"
    // Default rate when the user hasn't picked one. Matches what the
    // app shipped with when SystemVoice was hardcoded — anyone who
    // updates from that build keeps the same audible cadence.
    static let defaultWordsPerMinute = 400
    // Slider bounds. 100 is intelligible-but-deliberate; 500 is `say`'s
    // upper "still understandable" range — past that it's a chipmunk.
    static let minimumWordsPerMinute = 100
    static let maximumWordsPerMinute = 500
    // Sidebar recency windows. There is deliberately NO floor padding
    // anymore: a sparse (even empty) sidebar that reflects reality
    // beats one padded with stale relics — the app is a companion for
    // conversations the user is actively having. Codex, which has no
    // live-process signal (researched 2026-06: the field universally
    // falls back to recency, and the app-server protocol only covers
    // threads a client itself owns), gets a tight 1-hour window as the
    // honest approximation of "live". The 24-hour window survives only
    // for the Claude walk fallback (claude versions without a
    // live-session registry).
    private static let claudeFallbackLookback: TimeInterval = 24 * 60 * 60
    private static let codexLookback: TimeInterval = 60 * 60

    private let storageService: ClaudeStorageService
    private let codexStorageService: CodexStorageService
    private let logger = Logger(subsystem: "me.malob.agentsaloud", category: "AppModel")
    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let keychain: KeychainStorage
    @ObservationIgnored private var elevenLabsVoiceRefreshTask: Task<Void, Never>?
    // The text-rewrite processor. Held here only to forward to
    // SpeechController on init / setting change — AppModel itself
    // doesn't call process() directly anymore; the rewriter lives
    // inside SpeechController's queue pipeline.
    @ObservationIgnored private var speechTextProcessor: any SpeechTextProcessor

    var sessionsState: SessionsState = .loading([])

    // Sidebar filter chip state. `nil` ⇒ show All; non-nil scopes
    // the visible session list to a single source. Persisted in
    // memory only — defaults to All on each launch (no UserDefaults
    // round-trip; the recency-based "what am I working on" mental
    // model means a sticky filter would be more confusing than
    // helpful across launches).
    var sidebarSourceFilter: TranscriptSource? = nil

    // The visible session list, after applying the sidebar filter.
    // Sidebar binds to this, not to sessionsState.sessions, so
    // toggling the filter chip is a pure-view change.
    var visibleSessions: [SessionSummary] {
        guard let filter = sidebarSourceFilter else { return sessions }
        return sessions.filter { $0.source == filter }
    }
    var selectedSessionID: SessionSummary.ID? {
        didSet {
            guard oldValue != selectedSessionID else {
                return
            }

            PerfLog.mark("AppModel.selectedSessionID change id=\(selectedSessionID ?? "nil")")
            // Selecting a session is what "seeing" it means — the
            // unseen-activity badge clears here, immediately. The
            // PRIOR frontier is captured first as the new-messages
            // marker: everything that arrived after it is "new" for
            // this visit, and the marker stays frozen until the next
            // selection change (Slack-model line: it marks where you
            // left off, it doesn't chase arrivals or scrolling).
            if let id = selectedSessionID,
               let summary = sessions.first(where: { $0.id == id }) {
                newMessagesMarkerDate = lastSeenModifiedAtBySession[id]
                lastSeenModifiedAtBySession[id] = summary.activityTimestamp ?? .distantPast
            } else {
                newMessagesMarkerDate = nil
            }
            selectionRefreshTask?.cancel()
            selectedTranscriptRefreshTask?.cancel()
            // Playback continues across session navigation. The queue
            // is cross-session by design: items enqueued from session
            // A's context stay in flight even when the user navigates
            // to B to work on something else. Stop is now reserved
            // for the explicit toolbar Stop button.
            updateSelectedTranscriptObservation()
            // Live Speak is independent of selection. If the user
            // navigates away from the Live-Speak-enabled session, the
            // live-read watcher takes over monitoring its file; if
            // they navigate to it, the selected watcher handles both
            // roles and the live-read watcher idles.
            reconcileLiveReadWatchers()

            guard let id = selectedSessionID else {
                transcriptState = .none
                return
            }

            let cached = cachedTranscriptMessages(for: id)
            PerfLog.mark("AppModel.selectedSessionID setLoading cached=\(cached.count)")
            transcriptState = .loading(sessionID: id, messages: cached)

            selectionRefreshTask = Task { [weak self] in
                guard let self else {
                    return
                }

                await refreshTranscript(for: id, showLoadingState: true)
            }
        }
    }
    var transcriptState: TranscriptState = .none
    var errorMessage: String?
    // Sessions with Live Speak enabled. Multiple may be active at once:
    // each one's new assistant messages auto-enqueue, and the
    // SpeechController's "From <session>." cue keeps an interleaved
    // stream legible. Enabling is additive (no transfer-of-ownership);
    // each session is toggled independently against the selection.
    var liveReadSessionIDs: Set<SessionSummary.ID> = [] {
        didSet {
            guard oldValue != liveReadSessionIDs else { return }
            reconcileLiveReadWatchers()
        }
    }

    // Auto-start Live Speak for sessions that newly appear in the
    // sidebar. Off by default — an app that starts speaking unbidden
    // is a startling first-run experience; users who live with Live
    // Speak on flip this once in Settings.
    var autoLiveSpeakNewSessions: Bool {
        didSet {
            guard oldValue != autoLiveSpeakNewSessions else { return }
            userDefaults.set(autoLiveSpeakNewSessions, forKey: Self.autoLiveSpeakNewSessionsKey)
        }
    }

    // Wired by the App at launch; nil in tests that don't care about
    // toasts. Strong: the presenter holds no reference back to the
    // model (each toast's onTurnOff captures self weakly).
    //
    // didSet pushes the chip immediately: this property is
    // @ObservationIgnored, so assigning it can't wake the observation
    // loop, and a presenter attached after a suspension had already
    // begun would otherwise show nothing until the next queue change.
    @ObservationIgnored var toastPresenter: (any LiveSpeakToastPresenting)? {
        didSet { pushSuspendedSpeechState() }
    }

    // Non-nil only when speech is stuck AND something is stacking up
    // behind it. A forgotten pause with an empty queue is deliberately
    // invisible — there's nothing waiting to be missed, so the chip
    // would be pure noise; it appears the moment a session produces
    // something.
    var suspendedSpeechState: SuspendedSpeechState? {
        // All of these are read unconditionally before the guard: these
        // reads are exactly what withObservationTracking subscribes
        // to, so short-circuiting one would silently stop the chip
        // updating when that property changes.
        let waiting = speechController.queue.count
        let isPaused = speechController.isPaused
        let isPausedForPreview = speechController.isPausedForPreview
        let isHolding = speechController.isHoldingAutoItems
        let suspension = speechController.playbackSuspension

        guard waiting > 0 else { return nil }
        if let suspension {
            return SuspendedSpeechState(reason: .failed(message: suspension.message), waiting: waiting)
        }
        if isPaused, !isPausedForPreview { return SuspendedSpeechState(reason: .paused, waiting: waiting) }
        if isHolding { return SuspendedSpeechState(reason: .holding, waiting: waiting) }
        return nil
    }

    // The chip's Resume means one thing regardless of why speech
    // stopped: make it go again. Clearing the hold without also
    // resuming a paused utterance (or vice versa) would leave the chip
    // on screen having apparently done nothing.
    func resumeSuspendedSpeech() {
        speechController.isHoldingAutoItems = false
        if speechController.canResume {
            speechController.resume()
        }
    }

    // Mirrors NowPlayingCoordinator's observation pattern. The chip is
    // an AppKit panel, not a SwiftUI view, so there's no body to
    // re-evaluate — state has to be pushed at it.
    private func trackSuspendedSpeech() {
        withObservationTracking { [weak self] in
            self?.pushSuspendedSpeechState()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.trackSuspendedSpeech()
            }
        }
    }

    private func pushSuspendedSpeechState() {
        // Read BEFORE the optional chain, not as an argument to it.
        // The presenter is nil at init (the App wires it a beat
        // later), and `presenter?.update(suspendedSpeechState)` never
        // evaluates its argument in that case — so the very first
        // withObservationTracking pass registered no reads at all and
        // the chip stayed dead for the whole session.
        let state = suspendedSpeechState
        toastPresenter?.updateSuspendedSpeech(
            state,
            onResume: { [weak self] in self?.resumeSuspendedSpeech() },
            onClear: { [weak self] in self?.stopPlayback() }
        )
    }

    // True while the speech controller has anything in its queue — a
    // rewrite in progress, or ready items waiting for playback.
    // Drives the toolbar Stop button's enabled state so users can
    // cancel even before audio starts emitting.
    var isPreparingPlayback: Bool {
        !speechController.queue.isEmpty
    }
    var preferredSpeechBackend: SpeechBackend {
        didSet {
            guard oldValue != preferredSpeechBackend else {
                return
            }

            userDefaults.set(preferredSpeechBackend.rawValue, forKey: Self.preferredSpeechBackendKey)
            speechController.backend = preferredSpeechBackend
            // Per-backend voice selection happens via `currentVoiceIdentifier`,
            // which dispatches on the active backend. SystemVoice has no
            // app-level voice ID; ElevenLabs has its own pref.
        }
    }
    var preferredWordsPerMinute: Int {
        didSet {
            guard oldValue != preferredWordsPerMinute else {
                return
            }
            userDefaults.set(preferredWordsPerMinute, forKey: Self.preferredWordsPerMinuteKey)
        }
    }

    // How far the back and forward buttons move within a message. Limited to
    // lengths that have a numbered SF Symbol.
    static let jumpSecondsOptions = [5, 10, 15, 30]
    static let defaultJumpSeconds = 5
    var jumpSeconds: Int {
        didSet {
            guard oldValue != jumpSeconds else { return }
            userDefaults.set(jumpSeconds, forKey: Self.jumpSecondsKey)
        }
    }

    // ElevenLabs API key. Stored in the Keychain (not UserDefaults) since
    // it's a credential. Setting it rebuilds the driver's client with the
    // new key and kicks off a voice-list refresh so the Settings picker
    // can populate.
    var elevenLabsAPIKey: String? {
        didSet {
            guard oldValue != elevenLabsAPIKey else {
                return
            }

            do {
                try keychain.set(elevenLabsAPIKey, for: Self.elevenLabsAPIKeyAccount)
            } catch {
                logger.error("Failed to persist ElevenLabs API key: \(error.localizedDescription, privacy: .public)")
                errorMessage = "Couldn't save ElevenLabs API key to Keychain: \(error.localizedDescription). It will work for this session but you'll need to re-enter it next launch."
            }
            applyElevenLabsAPIKey()
        }
    }

    // Settings feedback for the API key field: whether the stored key
    // has been proven to work. The voice-list fetch doubles as the
    // validation probe — a key that lists voices is a key that can
    // synthesize speech.
    enum ElevenLabsKeyValidation: Equatable {
        case notConfigured
        case checking
        case valid(voiceCount: Int)
        case failed(String)
    }

    private(set) var elevenLabsKeyValidation: ElevenLabsKeyValidation = .notConfigured

    func reloadElevenLabsVoices() {
        applyElevenLabsAPIKey()
    }

    // The settings row wants one readable line, not the raw API body
    // that ClientError.errorDescription carries for the error banner
    // (a 401 there includes the whole JSON error payload). Network
    // errors pass through — URLError descriptions are already human.
    private static func keyValidationFailureMessage(for error: Error) -> String {
        guard case let ElevenLabsClient.ClientError.http(status, _) = error else {
            return error.localizedDescription
        }
        switch status {
        case 401:
            return "ElevenLabs rejected this key. Check it in your ElevenLabs dashboard."
        case 403:
            return "This key is missing a required permission."
        default:
            return "ElevenLabs request failed (HTTP \(status))."
        }
    }

    var preferredElevenLabsVoiceID: String? {
        didSet {
            guard oldValue != preferredElevenLabsVoiceID else {
                return
            }

            if let preferredElevenLabsVoiceID {
                userDefaults.set(preferredElevenLabsVoiceID, forKey: Self.preferredElevenLabsVoiceIDKey)
            } else {
                userDefaults.removeObject(forKey: Self.preferredElevenLabsVoiceIDKey)
            }
        }
    }

    // Which backend (if any) rewrites assistant message text for speech
    // before handing it to the TTS engine. Off by default — opt-in so
    // users can decide whether the added latency per message is worth
    // the improved listening experience.
    var speechTextOptimizationMode: SpeechTextOptimization {
        didSet {
            guard oldValue != speechTextOptimizationMode else {
                return
            }
            userDefaults.set(speechTextOptimizationMode.rawValue, forKey: Self.speechTextOptimizationModeKey)
            applySpeechTextProcessor()
        }
    }

    // Which Claude model the CLI rewriter calls. Only meaningful when
    // speechTextOptimizationMode == .claudeCLI. Swapping it re-builds
    // the processor so subsequent rewrites use the new model; items
    // already mid-rewrite continue with their original model.
    var claudeCLIModel: ClaudeCLIModel {
        didSet {
            guard oldValue != claudeCLIModel else { return }
            userDefaults.set(claudeCLIModel.rawValue, forKey: Self.claudeCLIModelKey)
            claudeCLIEffort = claudeCLIModel.recommendedEffort
            if speechTextOptimizationMode == .claudeCLI {
                applySpeechTextProcessor()
            }
        }
    }

    // --effort level passed to the Claude CLI. Choosing a model sets the one
    // that suits it. Same re-build-on-change semantics as claudeCLIModel.
    var claudeCLIEffort: ClaudeCLIEffort {
        didSet {
            guard oldValue != claudeCLIEffort else { return }
            userDefaults.set(claudeCLIEffort.rawValue, forKey: Self.claudeCLIEffortKey)
            if speechTextOptimizationMode == .claudeCLI {
                applySpeechTextProcessor()
            }
        }
    }

    // Codex CLI prefs. Same re-build-on-change semantics as the
    // Claude prefs above — only re-apply when the active rewriter is
    // actually the Codex one, so toggling Codex prefs while Claude
    // is selected doesn't churn the in-flight processor.
    var codexCLIModel: CodexCLIModel {
        didSet {
            guard oldValue != codexCLIModel else { return }
            userDefaults.set(codexCLIModel.rawValue, forKey: Self.codexCLIModelKey)
            codexCLIEffort = codexCLIModel.recommendedEffort
            if speechTextOptimizationMode == .codexCLI {
                applySpeechTextProcessor()
            }
        }
    }

    var codexCLIEffort: CodexCLIEffort {
        didSet {
            guard oldValue != codexCLIEffort else { return }
            userDefaults.set(codexCLIEffort.rawValue, forKey: Self.codexCLIEffortKey)
            if speechTextOptimizationMode == .codexCLI {
                applySpeechTextProcessor()
            }
        }
    }

    var codexCLIVerbosity: CodexCLIVerbosity {
        didSet {
            guard oldValue != codexCLIVerbosity else { return }
            userDefaults.set(codexCLIVerbosity.rawValue, forKey: Self.codexCLIVerbosityKey)
            if speechTextOptimizationMode == .codexCLI {
                applySpeechTextProcessor()
            }
        }
    }

    var codexCLIFastModeEnabled: Bool {
        didSet {
            guard oldValue != codexCLIFastModeEnabled else { return }
            userDefaults.set(codexCLIFastModeEnabled, forKey: Self.codexCLIFastModeEnabledKey)
            if speechTextOptimizationMode == .codexCLI {
                applySpeechTextProcessor()
            }
        }
    }

    // What the rewriter is told to do, if the user has changed it. nil follows
    // the built-in text, later improvements included.
    private(set) var customRewriterInstructions: String? {
        didSet {
            guard oldValue != customRewriterInstructions else { return }
            userDefaults.set(customRewriterInstructions, forKey: Self.customRewriterInstructionsKey)
            applySpeechTextProcessor()
        }
    }

    var rewriterInstructions: String {
        get { customRewriterInstructions ?? SpeechRewriterInstructions.defaultText }
        set {
            let text = newValue.trimmedNonEmpty
            customRewriterInstructions = text == SpeechRewriterInstructions.defaultText.trimmed ? nil : text
        }
    }

    // Hides narration of work in progress, leaving what the agent has to tell
    // the user: replies that end a turn, questions, and full answers given
    // along the way. Each parser decides which is which. Default FALSE: the
    // full stream (cap TranscriptDisplayLimits.messageCapIncludingIntermediates
    // = 50) is what people expect on first run. When on, the cap shrinks to
    // messageCapFinalOnly = 10, since each row says more.
    var showOnlyFinalAssistantMessages: Bool {
        didSet {
            guard oldValue != showOnlyFinalAssistantMessages else { return }
            userDefaults.set(showOnlyFinalAssistantMessages, forKey: Self.showOnlyFinalAssistantMessagesKey)
            // The cache key in both storage services tracks
            // filterToFinalOnly, so the next loadTranscript call will
            // re-tail-load with the new mode rather than returning
            // stale cached results. The selected session refreshes so the
            // user sees the change. Live Speak sessions refresh too, because
            // a load already running for the old setting is discarded when it
            // lands, and whatever it found would otherwise wait for the
            // file's next change.
            for id in liveReadSessionIDs.union([selectedSessionID].compactMap(\.self)) {
                Task { [weak self] in
                    await self?.refreshTranscript(for: id, showLoadingState: false)
                }
            }
        }
    }

    // Per-message expansion state for the collapse/expand affordance on
    // long transcript rows. Defaults to collapsed; the user toggles via
    // the "Show more/less" button. Lives here — not as @State in the
    // row — so LazyVStack recycling a row out and back as the user
    // scrolls doesn't reset its expansion.
    var expandedMessageIDs: Set<TranscriptMessage.ID> = []

    func isMessageExpanded(_ id: TranscriptMessage.ID) -> Bool {
        expandedMessageIDs.contains(id)
    }

    func toggleMessageExpanded(_ id: TranscriptMessage.ID) {
        if expandedMessageIDs.contains(id) {
            expandedMessageIDs.remove(id)
        } else {
            expandedMessageIDs.insert(id)
        }
    }

    let speechController: SpeechController

    @ObservationIgnored private var sessionRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var selectionRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var selectedTranscriptRefreshTask: Task<Void, Never>?
    @ObservationIgnored private let selectedTranscriptWatcher: any TranscriptFileWatching
    // One file watcher per Live Speak session that ISN'T the currently
    // selected one — Live Speak can stay on sessions A and B while the
    // user navigates to C, and each watcher keeps its file monitored
    // for new assistant messages to auto-enqueue. The selected session
    // is covered by selectedTranscriptWatcher, so it never appears
    // here. Watchers are vended by liveReadWatcherFactory so tests can
    // inject fakes.
    @ObservationIgnored private let liveReadWatcherFactory: () -> any TranscriptFileWatching
    @ObservationIgnored private var liveReadWatchers: [SessionSummary.ID: any TranscriptFileWatching] = [:]
    // Per-session debounce tasks for live-read refreshes. Keyed by
    // session so two chatty live sessions emitting within the debounce
    // window can't cancel each other's pending refresh (a single shared
    // task would drop one session's new message until its file next
    // changed).
    @ObservationIgnored private var liveReadRefreshTasks: [SessionSummary.ID: Task<Void, Never>] = [:]
    @ObservationIgnored private var transcriptMessagesBySession: [SessionSummary.ID: [TranscriptMessage]] = [:]
    // Owned strong so it lives for the app's lifetime. Holds a weak
    // back-reference to AppModel and observes speech-controller
    // state via Observation tracking.
    @ObservationIgnored private var nowPlayingCoordinator: NowPlayingCoordinator?
    @ObservationIgnored private var knownAssistantMessageIDsBySession: [SessionSummary.ID: Set<TranscriptMessage.ID>] = [:]
    // Newest assistant timestamp ever observed per session — Live
    // Speak's temporal frontier. The known-IDs set above only holds
    // the previous WINDOW's messages, and the rolling window can slide
    // BACKWARD (rewind rewrites, escape's aborted-prompt removal, the
    // intermediates filter toggle) — older messages then scroll into
    // the window looking "new" by set membership and got replayed
    // aloud (observed live 2026-08-12: escaping during the thinking
    // phase dropped the aborted prompt, slid the 50-message window
    // back by one, and spoke a message from hours earlier). Arrivals
    // must beat BOTH tests: unknown ID and newer than this frontier.
    // Messages the narration filter hides count too, so turning it off
    // doesn't make them arrivals.
    @ObservationIgnored private var assistantTimestampFrontierBySession: [SessionSummary.ID: Date] = [:]
    // Per-session "what mtime had this session when the user last had
    // it on screen" — drives the sidebar's unseen-activity badge.
    // In-memory only: at launch everything baselines as seen, matching
    // "show me what changed since I opened the app." NOT
    // @ObservationIgnored: hasUnseenActivity(_:) reads through this in
    // SidebarView rows, and badge changes must trigger re-render.
    private var lastSeenModifiedAtBySession: [SessionSummary.ID: Date] = [:]
    // Live-session registry (~/.claude/sessions) + a watcher on its
    // directory so launches/exits of claude processes appear in the
    // sidebar immediately instead of on the next 5s poll. Status
    // flips (busy/idle) rewrite files in place, which directory-level
    // vnode events don't see — the poll covers those.
    @ObservationIgnored private let liveSessionRegistry: ClaudeSessionRegistry
    @ObservationIgnored private let registryWatcher: any TranscriptFileWatching
    @ObservationIgnored private var registryRefreshTask: Task<Void, Never>?

    init(
        storageService: ClaudeStorageService = ClaudeStorageService(),
        codexStorageService: CodexStorageService = CodexStorageService(),
        speechController: SpeechController = SpeechController(),
        userDefaults: UserDefaults = .standard,
        selectedTranscriptWatcher: any TranscriptFileWatching = TranscriptFileWatcher(),
        // Vends a watcher for each non-selected Live Speak session.
        // Default makes a fresh real watcher per session; tests pass a
        // closure returning their fake so they can drive emitChange().
        liveReadWatcherFactory: @escaping () -> any TranscriptFileWatching = { TranscriptFileWatcher() },
        // Live-session registry (~/.claude/sessions). Tests MUST point
        // this at a sandboxed (usually nonexistent) directory or the
        // sidebar will reflect the dev machine's actually-running
        // claude processes instead of the test fixtures.
        liveSessionRegistry: ClaudeSessionRegistry = ClaudeSessionRegistry(),
        registryWatcher: any TranscriptFileWatching = TranscriptFileWatcher(),
        keychain: KeychainStorage = KeychainStorage(service: AppModel.defaultKeychainService),
        // Tests can inject an explicit processor to control latency /
        // behavior. nil = derive from the persisted setting at init
        // (passthrough when the rewriter setting is off).
        speechTextProcessor: (any SpeechTextProcessor)? = nil
    ) {
        self.storageService = storageService
        self.codexStorageService = codexStorageService
        self.speechController = speechController
        self.userDefaults = userDefaults
        self.selectedTranscriptWatcher = selectedTranscriptWatcher
        self.liveReadWatcherFactory = liveReadWatcherFactory
        self.liveSessionRegistry = liveSessionRegistry
        self.registryWatcher = registryWatcher
        self.keychain = keychain
        let explicitProcessor = speechTextProcessor
        self.speechTextProcessor = explicitProcessor ?? PassthroughSpeechProcessor()

        if let storedValue = userDefaults.string(forKey: Self.preferredSpeechBackendKey),
           let backend = SpeechBackend(rawValue: storedValue) {
            preferredSpeechBackend = backend
        } else {
            // System Voice is the new default. Users who previously had
            // AVSpeech ("av_speech") in UserDefaults won't match the
            // SpeechBackend(rawValue:) lookup above and will fall here
            // — implicit one-way migration to System Voice, which is
            // the closest behavioral analog now that AVSpeech is gone.
            preferredSpeechBackend = .systemVoice
        }

        // wpm pref. Stored as an Int. UserDefaults returns 0 for missing
        // keys, which we treat as "use the default."
        let storedWPM = userDefaults.integer(forKey: Self.preferredWordsPerMinuteKey)
        preferredWordsPerMinute = storedWPM > 0 ? storedWPM : Self.defaultWordsPerMinute

        let storedJump = userDefaults.integer(forKey: Self.jumpSecondsKey)
        jumpSeconds = Self.jumpSecondsOptions.contains(storedJump) ? storedJump : Self.defaultJumpSeconds

        // showOnlyFinalAssistantMessages pref. Default false (show the
        // full stream; the final-answers-only view is opt-in) — which is
        // exactly what UserDefaults.bool returns for a missing key, so a
        // plain read yields the right default with no presence check.
        showOnlyFinalAssistantMessages = userDefaults.bool(forKey: Self.showOnlyFinalAssistantMessagesKey)

        // autoLiveSpeakNewSessions pref. Same default-false-as-missing
        // shape as the toggle above.
        autoLiveSpeakNewSessions = userDefaults.bool(forKey: Self.autoLiveSpeakNewSessionsKey)

        // ElevenLabs prefs. Log-then-swallow keychain read failures so init
        // still succeeds (e.g. sandboxed test run, user denied ACL). Without
        // the log, a user whose key silently "disappears" across launches
        // has no trace to debug from.
        let storedKey: String?
        do {
            storedKey = try keychain.get(Self.elevenLabsAPIKeyAccount)
        } catch {
            logger.error(
                "Failed to load ElevenLabs API key from Keychain: \(error.localizedDescription, privacy: .public)"
            )
            storedKey = nil
        }
        elevenLabsAPIKey = storedKey
        preferredElevenLabsVoiceID = userDefaults.string(forKey: Self.preferredElevenLabsVoiceIDKey)

        // Read the enum setting; fall back to the legacy Bool key for
        // users upgrading from the pre-enum build. Users who had the
        // retired `.foundationModel` value selected migrate to `.off`
        // (that backend never produced useful output and has been
        // removed).
        if let modeRaw = userDefaults.string(forKey: Self.speechTextOptimizationModeKey),
           let mode = SpeechTextOptimization(rawValue: modeRaw) {
            speechTextOptimizationMode = mode
        } else if userDefaults.bool(forKey: Self.speechTextOptimizationEnabledKey) {
            speechTextOptimizationMode = .claudeCLI
        } else {
            speechTextOptimizationMode = .off
        }

        // Unknown values, such as a model since removed, give the default.
        let claudeModel = userDefaults.string(forKey: Self.claudeCLIModelKey)
            .flatMap(ClaudeCLIModel.init(rawValue:)) ?? .defaultValue
        claudeCLIModel = claudeModel
        claudeCLIEffort = userDefaults.string(forKey: Self.claudeCLIEffortKey)
            .flatMap(ClaudeCLIEffort.init(rawValue:)) ?? claudeModel.recommendedEffort

        // Codex CLI prefs. A retired model fails every rewrite, so a saved
        // preference for one is replaced for good.
        let codexModelRaw = userDefaults.string(forKey: Self.codexCLIModelKey)
        let codexModel = codexModelRaw.flatMap(CodexCLIModel.init(rawValue:)) ?? .defaultValue
        codexCLIModel = codexModel
        if let codexModelRaw, CodexCLIModel.retiredRawValues.contains(codexModelRaw) {
            userDefaults.set(CodexCLIModel.defaultValue.rawValue, forKey: Self.codexCLIModelKey)
        }

        codexCLIEffort = userDefaults.string(forKey: Self.codexCLIEffortKey)
            .flatMap(CodexCLIEffort.init(rawValue:)) ?? codexModel.recommendedEffort

        if let verbosityRaw = userDefaults.string(forKey: Self.codexCLIVerbosityKey),
           let verbosity = CodexCLIVerbosity(rawValue: verbosityRaw) {
            codexCLIVerbosity = verbosity
        } else {
            codexCLIVerbosity = .defaultValue
        }

        codexCLIFastModeEnabled = userDefaults.bool(forKey: Self.codexCLIFastModeEnabledKey)
        customRewriterInstructions = userDefaults.string(forKey: Self.customRewriterInstructionsKey)

        speechController.backend = preferredSpeechBackend

        applyElevenLabsAPIKey()
        // Only derive from the setting if the caller didn't inject one
        // explicitly. Tests need their injected processor to survive init.
        if explicitProcessor == nil {
            applySpeechTextProcessor()
        } else {
            // Forward the injected processor into the controller too so
            // its rewriter uses the test-supplied implementation.
            speechController.setSpeechTextProcessor(self.speechTextProcessor)
        }

        // Wire the SpeechController's voice + rate providers to read
        // our current preferences. Evaluated at speak() time, not at
        // enqueue time — keeps the queue cross-backend-safe.
        speechController.voiceIdentifierProvider = { [weak self] in
            self?.currentVoiceIdentifier
        }
        speechController.wordsPerMinuteProvider = { [weak self] in
            self?.preferredWordsPerMinute ?? Self.defaultWordsPerMinute
        }
        // Spoken label for the cross-session attribution cue. Matches
        // the sidebar's primary identifier (session.summary), falling
        // back to the project name when a session has no title yet.
        speechController.sessionLabelProvider = { [weak self] sessionID in
            self?.attributionLabel(for: sessionID)
        }
        // Attribute the first utterance of a stream only when more than
        // one session can auto-speak — otherwise a cold start with
        // several live sources would leave the first message anonymous.
        speechController.shouldAttributeFirstUtteranceProvider = { [weak self] in
            guard let self else { return false }
            return self.sessions.count { self.liveReadSessionIDs.contains($0.id) } > 1
        }

        speechController.rewriteFailureHandler = { [weak self] reason in
            self?.toastPresenter?.presentRewriteFailureToast(reason: reason)
        }

        // Bridge speech-controller state into the macOS Now Playing
        // system (Control Center, menu-bar Now Playing widget, AirPods
        // gestures, media keys). Held weak-in / strong-out: the
        // coordinator keeps a weak ref to `self` and we retain it.
        nowPlayingCoordinator = NowPlayingCoordinator(model: self)

        trackSuspendedSpeech()
    }

    // Swap the speech text processor based on the user's selected mode.
    // Called from init and on setting change. Each processor handles
    // its own availability gating — if the underlying capability is
    // unavailable (Apple Intelligence disabled, claude CLI not found,
    // etc.), it falls back to passthrough internally without user
    // intervention.
    private func applySpeechTextProcessor() {
        let instructions = SpeechRewriterInstructions.prompt(custom: customRewriterInstructions)
        let rewriter: (any SpeechTextProcessor)? = switch speechTextOptimizationMode {
        case .off:
            nil
        case .claudeCLI:
            ClaudeCLISpeechProcessor(
                instructions: instructions,
                model: claudeCLIModel.cliArgument,
                effort: claudeCLIEffort.cliArgument
            )
        case .codexCLI:
            CodexCLISpeechProcessor(
                instructions: instructions,
                model: codexCLIModel.cliArgument,
                effort: codexCLIEffort.cliArgument,
                verbosity: codexCLIVerbosity.cliArgument,
                useFastTier: codexCLIFastModeEnabled
            )
        }
        speechTextProcessor = MessageRewriter(rewriter: rewriter)
        // Forward the selection into SpeechController so its rewriter
        // pipeline uses the right backend for subsequent inserts.
        speechController.setSpeechTextProcessor(speechTextProcessor)
    }

    // Swap the ElevenLabs driver's client to one configured with the
    // current API key (if any) and kick off a voice-list refresh.
    private func applyElevenLabsAPIKey() {
        elevenLabsVoiceRefreshTask?.cancel()

        guard let key = elevenLabsAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else {
            // No key: leave the driver with an empty-key client so any
            // attempt to use it fails fast with an auth error surfaced
            // through the existing playback-error banner.
            speechController.elevenLabsDriver.replaceClient(ElevenLabsClient(apiKey: ""))
            elevenLabsKeyValidation = .notConfigured
            return
        }

        speechController.elevenLabsDriver.replaceClient(ElevenLabsClient(apiKey: key))
        elevenLabsKeyValidation = .checking
        elevenLabsVoiceRefreshTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await speechController.elevenLabsDriver.refreshVoices()
                elevenLabsKeyValidation = .valid(
                    voiceCount: speechController.elevenLabsDriver.availableVoices.count
                )
            } catch is CancellationError {
                // Replaced by a newer refresh, which owns the state now.
            } catch {
                elevenLabsKeyValidation = .failed(Self.keyValidationFailureMessage(for: error))
                // Only banner the error if ElevenLabs is actually the
                // active backend — otherwise a stale key reload in the
                // background shouldn't blast the user with a toast.
                if preferredSpeechBackend == .elevenLabs {
                    errorMessage = "Couldn't load ElevenLabs voices: \(error.localizedDescription)"
                }
            }
        }
    }

    // SystemVoice ignores app-level voice identifiers entirely — it
    // routes through the system-wide voice the user picked in System
    // Settings → Accessibility → Spoken Content. ElevenLabs has its
    // own per-account voice list with disjoint IDs; route through the
    // driver's resolver so a nil / unknown pref falls back to the
    // first loaded voice (otherwise a first-time ElevenLabs user with
    // a valid key but no voice picked would hit "No voice selected"
    // on play).
    var currentVoiceIdentifier: String? {
        switch preferredSpeechBackend {
        case .systemVoice:
            return nil
        case .elevenLabs:
            return speechController.resolveVoiceIdentifier(preferredElevenLabsVoiceID)
        }
    }

    var selectedSession: SessionSummary? {
        sessions.first { $0.id == selectedSessionID }
    }

    var sessions: [SessionSummary] {
        sessionsState.sessions
    }

    var transcriptMessages: [TranscriptMessage] {
        transcriptState.messages
    }

    var isLoading: Bool {
        sessionsState.isLoading
    }

    var isLoadingTranscript: Bool {
        guard let selectedSessionID else {
            return false
        }

        return transcriptState.isLoading(for: selectedSessionID)
    }

    deinit {
        sessionRefreshTask?.cancel()
        selectionRefreshTask?.cancel()
        selectedTranscriptRefreshTask?.cancel()
        liveReadRefreshTasks.values.forEach { $0.cancel() }
        elevenLabsVoiceRefreshTask?.cancel()
        registryRefreshTask?.cancel()
    }

    func start() async {
        guard sessionRefreshTask == nil else {
            return
        }

        sessionsState = .loading(sessionsState.sessions)
        await refreshSessions()

        // 5s poll is a backstop for session additions/removals (new
        // sessions appearing on disk, deletions, renames). The per-file
        // watcher in updateSelectedTranscriptObservation handles real-time
        // updates to the selected transcript; this loop only needs to be
        // fast enough that a newly-created session shows up quickly in
        // the sidebar.
        sessionRefreshTask = Task { [weak self] in
            guard let self else {
                return
            }

            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                await self.refreshSessions()
            }
        }

        // Watch the live-session registry directory so a claude
        // process starting or exiting updates the sidebar immediately.
        // Failures are log-only: the registry is an optional signal
        // (older CLI versions don't maintain one) and the 5s poll
        // keeps working without it.
        registryWatcher.startWatching(
            fileURL: liveSessionRegistry.directory,
            onChange: { [weak self] in
                self?.scheduleRegistryRefresh()
            },
            onFailure: { [weak self] error in
                self?.logger.info(
                    "Live-session registry watcher unavailable: \(error.localizedDescription, privacy: .public)"
                )
            }
        )
    }

    private func scheduleRegistryRefresh() {
        registryRefreshTask?.cancel()
        registryRefreshTask = Task { [weak self] in
            guard let self else { return }
            // Brief debounce: a session launch touches the directory
            // more than once (create + first heartbeat).
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            await refreshSessions()
        }
    }

    // Toggle Live Speak for the currently-selected session. Sessions
    // are independent — enabling one never disables another:
    //
    //  - Enable: add selectedSessionID to the live set. Seed its
    //    known-assistant set from what the user can SEE so only
    //    messages that arrive AFTER this toggle auto-enqueue. But if
    //    the session's first cold load is still in flight (nothing
    //    visible yet), DON'T seed: an explicit empty set means
    //    "everything in the next refresh is new," and the load would
    //    land with up to a window of history that all gets spoken.
    //    Left unseeded, the refresh-commit path initializes the
    //    known-set from the loaded transcript without enqueueing (its
    //    previousIDs is nil), and a genuinely empty session still
    //    speaks its first reply — the empty load commits an empty
    //    known-set, making the next arrival new relative to it.
    //  - Disable: remove it from the live set and drain its auto items
    //    from the queue so "stop reading me new messages" actually
    //    stops. Manual items and other sessions' items are unaffected.
    func setLiveReadEnabled(_ isEnabled: Bool) {
        guard let selectedSessionID else { return }

        if isEnabled {
            guard !liveReadSessionIDs.contains(selectedSessionID) else { return }
            if transcriptState.isLoading(for: selectedSessionID) {
                // Rows already on screen are from the last visit. Going by
                // those would make everything since then new.
                knownAssistantMessageIDsBySession[selectedSessionID] = nil
            } else {
                let assistantMessages = transcriptMessages.filter(\.isAssistant)
                knownAssistantMessageIDsBySession[selectedSessionID] = Set(
                    assistantMessages.map(\.id)
                )
                // Seed the temporal frontier too; absent (empty session)
                // it stays unset and the first reply is newer than
                // .distantPast, so it still speaks.
                // An earlier load may already have moved it past messages the
                // filter hides, so it only ever moves forward.
                if let newest = assistantMessages.newestAssistantTimestamp {
                    assistantTimestampFrontierBySession[selectedSessionID] = max(
                        newest,
                        assistantTimestampFrontierBySession[selectedSessionID] ?? newest
                    )
                }
            }
            sessionsTurnedOffByUser.remove(selectedSessionID)
            liveReadSessionIDs.insert(selectedSessionID)
        } else {
            disableLiveRead(for: selectedSessionID)
        }
    }

    // Disable Live Speak for a specific session and drain its queued
    // auto items so "stop reading me new messages" actually stops.
    // Session-ID-based (unlike the selection-coupled toggle above)
    // because the toast's Turn Off targets a session the user may
    // never have selected.
    // Drains even when the session is already gone from the live set: it may
    // have closed with messages still queued.
    func disableLiveRead(for sessionID: SessionSummary.ID) {
        sessionsTurnedOffByUser.insert(sessionID)
        if liveReadSessionIDs.contains(sessionID) {
            liveReadSessionIDs.remove(sessionID)
        }
        speechController.drainAutoQueue(for: sessionID)
    }

    func playMessage(_ message: TranscriptMessage) {
        speechController.insertManual(
            messageID: message.id,
            sourceText: message.text,
            sessionID: message.sessionID
        )
    }

    // If `message` is a user prompt, start at the next assistant;
    // otherwise start at `message`. Enqueues every following assistant
    // message as a contiguous manual block (stays together even if
    // Live Speak had items queued behind it when this fires).
    func playMessagesFromHere(_ message: TranscriptMessage) {
        let messages = transcriptState.messages
        guard let startIndex = messages.firstIndex(where: { $0.id == message.id }) else { return }
        let fromHere = messages[startIndex...].filter(\.isAssistant)
        guard !fromHere.isEmpty else { return }

        speechController.insertManualSequence(
            fromHere.map { m in
                (
                    messageID: m.id,
                    sourceText: m.text,
                    sessionID: m.sessionID
                )
            }
        )
    }

    func jumpBack() {
        speechController.jump(by: -Double(jumpSeconds))
    }

    func jumpForward() {
        speechController.jump(by: Double(jumpSeconds))
    }

    // User-initiated "stop everything" — active playback + queue +
    // in-flight rewrite all go away. Views call this instead of
    // reaching into speechController.stop() directly so cancellation
    // semantics stay centralised here.
    func stopPlayback() {
        speechController.stop()
    }

    func dismissErrorMessage() {
        errorMessage = nil
    }

    // Where you left off in the currently-selected session: the
    // unseen-activity frontier captured at the moment of selection.
    // Set only in selectedSessionID.didSet, so it's frozen for the
    // duration of a visit.
    private(set) var newMessagesMarkerDate: Date?

    // The first visible message that arrived after the user's previous
    // visit to the selected session — where the transcript view draws
    // its "new messages" line. nil when nothing visible is newer than
    // the marker (e.g. only tool chatter advanced the file), or when
    // there's no older message above it to make a boundary worth
    // drawing (a line above an all-new transcript says nothing).
    var firstNewMessageID: TranscriptMessage.ID? {
        guard let marker = newMessagesMarkerDate else { return nil }
        let messages = transcriptMessages
        guard let index = messages.firstIndex(where: { $0.timestamp > marker }),
              index > 0 else {
            return nil
        }
        return messages[index].id
    }

    // Whether `session` has VISIBLE activity the user hasn't had on
    // screen. Keyed on activityTimestamp, not the file's mtime:
    // Claude Code appends bookkeeping records that render nothing
    // (away_summary recaps, turn_duration), and flagging those as
    // unread put a dot on an idle session with nothing new to show.
    // Still coarser than "a new assistant message" — tool chatter and
    // the user's own prompt typed in a terminal both count, which is
    // right for "something changed since you looked." The selected
    // session is never unseen: its updates render live in the
    // transcript view.
    func hasUnseenActivity(_ session: SessionSummary) -> Bool {
        guard session.id != selectedSessionID else { return false }
        guard let lastSeen = lastSeenModifiedAtBySession[session.id] else { return false }
        return (session.activityTimestamp ?? .distantPast) > lastSeen
    }

    // Internal (not private) so tests can drive a sidebar refresh
    // directly instead of waiting out the 5s poll tick.
    //
    // One refresh runs at a time, in a task of its own. A request that lands
    // mid-refresh gets a second pass rather than cancelling the first, which
    // would throw away what it had loaded.
    func refreshSessions() async {
        if let sessionsRefreshInFlight {
            sessionsRefreshRequestedAgain = true
            await sessionsRefreshInFlight.value
            return
        }

        let refresh = Task { [weak self] in
            guard let self else { return }
            repeat {
                sessionsRefreshRequestedAgain = false
                await performSessionsRefresh()
            } while sessionsRefreshRequestedAgain
            sessionsRefreshInFlight = nil
        }
        sessionsRefreshInFlight = refresh
        await refresh.value
    }

    @ObservationIgnored private var sessionsRefreshInFlight: Task<Void, Never>?
    @ObservationIgnored private var sessionsRefreshRequestedAgain = false

    private func performSessionsRefresh() async {
        let passStartedAt = Date()
        let existingSessions = sessionsState.sessions

        // The Claude side is live-only: the sidebar shows conversations
        // the user is actively having, sourced from the live-session
        // registry (running claude processes), not a recency window of
        // transcript files. The walk is the fallback for claude
        // versions that don't maintain a registry (loadLiveSessions()
        // returns nil only when the directory doesn't exist).
        let liveSessions = liveSessionRegistry.loadLiveSessions()

        // Load both sources in parallel; each enforces its own window
        // (minimumCount: 0 = no padding past it), so the merge below
        // is a pure sort. A single-source failure stays log-only while
        // the other source still produces sessions — a populated
        // sidebar beats a banner on every poll tick. It becomes
        // user-facing only when the sidebar would otherwise be empty,
        // with nothing on screen to explain why.
        async let claudeTask: [SessionSummary] = {
            if let liveSessions {
                return try await storageService.loadSessions(live: liveSessions)
            }
            return try await storageService.loadSessions(
                since: Date().addingTimeInterval(-Self.claudeFallbackLookback),
                minimumCount: 0
            )
        }()
        async let codexTask = codexStorageService.loadSessions(
            since: Date().addingTimeInterval(-Self.codexLookback),
            minimumCount: 0
        )

        var aggregated: [SessionSummary] = []
        var failures: [(source: TranscriptSource, error: Error)] = []

        // A source that fails to load keeps the sessions it last had. Treating
        // failure as "no sessions" would purge their Live Speak and read state
        // below, and the next successful pass would then see every one of them
        // as a newcomer and auto-enable Live Speak on it.
        do {
            aggregated.append(contentsOf: try await claudeTask)
        } catch {
            failures.append((.claude, error))
            let liveIDs = liveSessions.map { Set($0.map(\.sessionID)) }
            aggregated.append(contentsOf: existingSessions.filter {
                $0.source == .claude && (liveIDs?.contains($0.id) ?? true)
            })
            logger.error("Claude storage load failed: \(error.localizedDescription, privacy: .public)")
        }

        do {
            aggregated.append(contentsOf: try await codexTask)
        } catch {
            failures.append((.codex, error))
            aggregated.append(contentsOf: existingSessions.filter { $0.source == .codex })
            logger.error("Codex storage load failed: \(error.localizedDescription, privacy: .public)")
        }

        if aggregated.isEmpty, !failures.isEmpty {
            let message = sessionLoadErrorMessage(failures: failures)
            sessionsState = .failed(existingSessions, message: message)
            // Said once: this runs every few seconds, and a dismissed banner
            // should stay dismissed.
            if message != reportedLoadError {
                errorMessage = message
                reportedLoadError = message
            }
            return
        }
        if let reportedLoadError {
            if errorMessage == reportedLoadError { errorMessage = nil }
            self.reportedLoadError = nil
        }

        // Merge sort by last VISIBLE activity descending — gives the
        // unified "what am I working on right now" view. Sorting on the
        // file's mtime instead let a bookkeeping append (away_summary
        // recap, turn_duration) jump an idle session to the top with
        // nothing new in it. Each source already enforced its own
        // window (and live Claude sessions are windowless by
        // construction: an open-but-idle session is still a
        // conversation the user is having), so no filtering or
        // padding happens here.
        let loadedSessions = aggregated.sorted {
            ($0.activityTimestamp ?? .distantPast) > ($1.activityTimestamp ?? .distantPast)
        }

        if sessionsState != .loaded(loadedSessions) {
            sessionsState = .loaded(loadedSessions)
        }

        // Sessions entering the sidebar for the first time, captured
        // BEFORE the seen-state loop below baselines them. Feeds the
        // auto-Live-Speak hook after the bookkeeping settles.
        let newcomers = loadedSessions.filter { lastSeenModifiedAtBySession[$0.id] == nil }

        // Seen-state bookkeeping for the unseen-activity badge: the
        // selected session stays continuously seen (its updates render
        // live in the transcript view), and a session entering the
        // sidebar for the first time baselines as seen — at launch
        // nothing is "new", and a session the user just started in a
        // terminal contains only what they themselves just typed.
        for session in loadedSessions {
            if session.id == selectedSessionID || lastSeenModifiedAtBySession[session.id] == nil {
                lastSeenModifiedAtBySession[session.id] = session.activityTimestamp ?? .distantPast
            }
        }

        let currentSessionIDs = Set(loadedSessions.map(\.id))
        forgetWhatIsStale(about: existingSessions.filter { !currentSessionIDs.contains($0.id) })

        // After sessionsState is committed: reconcileLiveReadWatchers
        // reads `sessions`, so newcomers must already be in it.
        autoEnableLiveSpeak(for: newcomers)
        previousRefreshStartedAt = passStartedAt

        // Every pass, not only the selected branch: live-read watchers
        // that died on ENOENT (transcript not written yet) removed
        // themselves from the pool, and this is what re-creates them
        // on the poll cadence until the file exists.
        reconcileLiveReadWatchers()

        if let selectedSessionID, loadedSessions.contains(where: { $0.id == selectedSessionID }) {
            updateSelectedTranscriptObservation()
            return
        }

        // didSet on selectedSessionID handles transcriptState + watcher cleanup.
        selectedSessionID = nil
    }

    // First successful sidebar refresh baselines rather than enables:
    // sessions already running when the app launches aren't "new".
    // Deliberately NOT flipped on the all-sources-failed early return
    // — a transient first-load failure shouldn't make everything look
    // like a newcomer on the recovery tick, but it also shouldn't
    // burn the baseline.
    @ObservationIgnored private var hasBaselinedSessionList = false
    @ObservationIgnored private var previousRefreshStartedAt = Date()
    // Live Speak was on and the user turned it off, so auto Live Speak leaves
    // the session alone from then on.
    @ObservationIgnored private var sessionsTurnedOffByUser: Set<SessionSummary.ID> = []
    @ObservationIgnored private var reportedLoadError: String?

    // A session leaves the sidebar when Claude quits or a Codex conversation
    // has been idle for an hour, and often comes back. Whether it is read aloud
    // is the user's choice and outlives that; so does the place reached in it,
    // without which its next reply would count as history.
    //
    // A Codex conversation that returns is the same one, so it isn't new to
    // auto Live Speak. A Claude session that returns was started again.
    private func forgetWhatIsStale(about departed: [SessionSummary]) {
        for session in departed {
            transcriptMessagesBySession[session.id] = nil
            if !liveReadSessionIDs.contains(session.id) {
                knownAssistantMessageIDsBySession[session.id] = nil
                assistantTimestampFrontierBySession[session.id] = nil
            }
            if session.source == .claude {
                lastSeenModifiedAtBySession[session.id] = nil
            }
        }
    }

    // Auto-start Live Speak for sessions that just entered the sidebar
    // (setting-gated), and surface the undo toast for each.
    //
    // A newcomer may already have replied: a Codex conversation is only
    // noticed on the next poll, and a quick answer can beat the first load of
    // any transcript. So everything since the previous refresh, which didn't
    // see the session, is new. Anything older is history that a resume or fork
    // brought along, and stays quiet.
    private func autoEnableLiveSpeak(for newcomers: [SessionSummary]) {
        guard hasBaselinedSessionList else {
            hasBaselinedSessionList = true
            return
        }
        guard autoLiveSpeakNewSessions else { return }

        let toEnable = newcomers.filter {
            !liveReadSessionIDs.contains($0.id) && !sessionsTurnedOffByUser.contains($0.id)
        }
        guard !toEnable.isEmpty else { return }

        for session in toEnable {
            knownAssistantMessageIDsBySession[session.id] = []
            assistantTimestampFrontierBySession[session.id] = previousRefreshStartedAt
        }
        liveReadSessionIDs.formUnion(toEnable.map(\.id))
        for session in toEnable {
            logger.info("Auto-enabled Live Speak for new session \(session.id, privacy: .public)")
            toastPresenter?.presentAutoEnabledToast(for: session) { [weak self] in
                self?.disableLiveRead(for: session.id)
            }
        }
    }

    // Refresh a session's transcript state. Live Speak eligibility is
    // determined from `liveReadSessionIDs` at commit time, not from a
    // schedule-time hint — this avoids a race where a non-live refresh
    // scheduled just before `setLiveReadEnabled` would advance the
    // known-assistant set past messages that should have been
    // auto-enqueued, silently swallowing the first Live Speak message.
    private func refreshTranscript(
        for sessionID: SessionSummary.ID,
        showLoadingState: Bool = false
    ) async {
        let start = CFAbsoluteTimeGetCurrent()
        PerfLog.mark("AppModel.refreshTranscript start session=\(sessionID)")
        defer {
            let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000
            PerfLog.mark("AppModel.refreshTranscript end \(String(format: "%.1f", elapsed))ms")
        }

        guard let session = sessions.first(where: { $0.id == sessionID }) else {
            return
        }

        let existingMessages = transcriptState.messages(for: sessionID)

        if showLoadingState, selectedSessionID == sessionID {
            transcriptState = .loading(sessionID: sessionID, messages: existingMessages)
        }

        do {
            // Route to the correct backend based on the session's
            // source. Each backend's parser knows the on-disk schema
            // for its own CLI.
            let filterToFinalOnly = showOnlyFinalAssistantMessages
            let loaded: LoadedTranscript
            switch session.source {
            case .claude:
                loaded = try await storageService.loadTranscript(
                    for: session,
                    filterToFinalOnly: filterToFinalOnly
                )
            case .codex:
                loaded = try await codexStorageService.loadTranscript(
                    for: session,
                    filterToFinalOnly: filterToFinalOnly
                )
            }
            let loadedTranscript = loaded.messages
            PerfLog.mark("AppModel.refreshTranscript loaded count=\(loadedTranscript.count)")
            // The setting's didSet has already started a load that replaces
            // one made for its old value.
            guard !Task.isCancelled, filterToFinalOnly == showOnlyFinalAssistantMessages else {
                return
            }

            transcriptMessagesBySession[sessionID] = loadedTranscript
            // Read presence explicitly (not `?? []`) so we can distinguish
            // "seeded with zero assistant messages" (Live Speak enabled on
            // a fresh session — the first reply should be spoken) from
            // "never seeded" (Live Speak not enabled — don't replay any
            // history). The old `!previousIDs.isEmpty` guard conflated the
            // two and made Live Speak miss the first response in empty
            // sessions.
            let previousIDs: Set<TranscriptMessage.ID>? = knownAssistantMessageIDsBySession[sessionID]
            let assistantMessages = loadedTranscript.filter(\.isAssistant)
            let latestAssistantIDs = Set(assistantMessages.map(\.id))

            if selectedSessionID == sessionID {
                let alreadyCurrent: Bool
                if case let .loaded(currentSessionID, currentMessages) = transcriptState,
                   currentSessionID == sessionID,
                   currentMessages.count == loadedTranscript.count,
                   currentMessages.first?.id == loadedTranscript.first?.id,
                   currentMessages.last?.id == loadedTranscript.last?.id {
                    alreadyCurrent = true
                } else {
                    alreadyCurrent = false
                }

                // Committing content to the screen is what makes it
                // SEEN — pin the frontier here, not just on the 5s
                // sessions poll, or leaving within the poll gap would
                // leave a stale "new" line/badge for messages the user
                // already watched arrive. Pinning to now() is safe:
                // commit time upper-bounds the timestamp of everything
                // just rendered, and neither message timestamps nor
                // mtimes are ever in the future.
                lastSeenModifiedAtBySession[sessionID] = Date()

                if !alreadyCurrent {
                    PerfLog.mark("AppModel.refreshTranscript commit count=\(loadedTranscript.count)")
                    transcriptState = .loaded(sessionID: sessionID, messages: loadedTranscript)
                } else {
                    PerfLog.mark("AppModel.refreshTranscript skip (already current)")
                }
            }

            // Decide Live Speak eligibility from the CURRENT state at
            // commit. If Live Speak was enabled between schedule and
            // commit (race), we still want to enqueue the new messages
            // we found — otherwise the unconditional known-set update
            // below would mark them seen forever and the first auto-
            // spoken message would be silently dropped.
            //
            // Two tests, both required. Set membership alone is not
            // "new": the rolling window can slide BACKWARD (rewind
            // rewrites the prefix; escape drops the aborted prompt;
            // the narration filter toggle widens the window), and
            // messages scrolling in from the past would replay. The
            // frontier is strictly `>`: a same-instant message in the
            // same commit batch passes (the frontier only advances
            // below, after filtering), and one arriving a LATER commit
            // with the exact frontier timestamp is dropped — accepted;
            // real arrivals are seconds apart.
            let frontier = assistantTimestampFrontierBySession[sessionID] ?? .distantPast
            if liveReadSessionIDs.contains(sessionID), let previousIDs {
                let newAssistantMessages = assistantMessages.filter {
                    !previousIDs.contains($0.id) && $0.timestamp > frontier
                }
                for message in newAssistantMessages {
                    guard liveReadSessionIDs.contains(sessionID) else { break }
                    speechController.insertAuto(
                        messageID: message.id,
                        sourceText: message.text,
                        sessionID: sessionID
                    )
                }
            }

            knownAssistantMessageIDsBySession[sessionID] = latestAssistantIDs
            // Advance the frontier past everything just observed —
            // including messages that were only seeded, or that the filter
            // left out — and never move it backward (a backfilled window's max can
            // be older than what we've already seen).
            if let newestObserved = loaded.newestAssistantTimestamp, newestObserved > frontier {
                assistantTimestampFrontierBySession[sessionID] = newestObserved
            }
        } catch is CancellationError {
            return
        } catch {
            if selectedSessionID == sessionID {
                // A live session can be selected before its JSONL exists
                // (started, no message sent yet). With nothing to
                // preserve and no file on disk, that's an empty session,
                // not a failure — show it as empty so it doesn't look
                // broken. A file that vanished AFTER we had content
                // (existingMessages non-empty) still falls through to
                // .failed, keeping the last-known messages and the error
                // on screen.
                if existingMessages.isEmpty,
                   !FileManager.default.fileExists(atPath: session.transcriptURL.path) {
                    transcriptState = .loaded(sessionID: sessionID, messages: [])
                } else {
                    transcriptState = .failed(
                        sessionID: sessionID,
                        messages: existingMessages,
                        message: transcriptLoadErrorMessage(for: error)
                    )
                }
            }
            logger.error("Failed to refresh transcript \(sessionID, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private func updateSelectedTranscriptObservation() {
        guard let selectedSession else {
            selectedTranscriptWatcher.stop()
            return
        }

        let sessionID = selectedSession.id
        let transcriptURL = selectedSession.transcriptURL

        selectedTranscriptWatcher.startWatching(
            fileURL: transcriptURL,
            onChange: { [weak self] in
                guard let self, self.selectedSessionID == sessionID else {
                    return
                }

                self.scheduleSelectedTranscriptRefresh(for: sessionID)
            },
            onFailure: { [weak self] error in
                guard let self, self.selectedSessionID == sessionID else {
                    return
                }

                // A live session can be selected before its JSONL
                // exists (started, no message sent yet). The watcher
                // reports ENOENT after its rename-race retries — not an
                // error to surface: the 5s sessions poll re-arms this
                // watcher once the file appears. Stay quiet so a
                // brand-new session reads as empty, not broken.
                if case let .openFailed(_, errorNumber) = error, errorNumber == ENOENT {
                    self.logger.debug("Transcript not present yet for \(transcriptURL.path, privacy: .public); will re-arm when it appears")
                    return
                }

                let message = self.watcherErrorMessage(error)
                self.logger.error("Transcript watcher error for \(transcriptURL.path, privacy: .public): \(message, privacy: .public)")
                self.errorMessage = message
            }
        )
    }

    // Keep the live-read watcher pool in sync with liveReadSessionIDs +
    // selectedSessionID. A session gets its own watcher only when Live
    // Speak is on for it AND it isn't the currently-viewed session — the
    // selected session is already covered by selectedTranscriptWatcher,
    // so doubling up would duplicate file-event work. Watchers for
    // sessions no longer eligible (toggled off, navigated to, or gone
    // from the sidebar) are torn down.
    //
    // Called from the didSet on both liveReadSessionIDs and
    // selectedSessionID, plus from refreshSessions when the sessions
    // list changes (a live-read session may have been renamed/deleted).
    private func reconcileLiveReadWatchers() {
        // Sessions that should have a dedicated watcher: live-read,
        // present in the sidebar, and not the selected one.
        let desired: Set<SessionSummary.ID> = Set(
            liveReadSessionIDs.filter { id in
                id != selectedSessionID && sessions.contains(where: { $0.id == id })
            }
        )

        // Tear down watchers no longer desired. Snapshot the obsolete
        // keys first so we don't mutate the dictionary while iterating.
        let obsolete = liveReadWatchers.keys.filter { !desired.contains($0) }
        for sessionID in obsolete {
            liveReadWatchers[sessionID]?.stop()
            liveReadWatchers.removeValue(forKey: sessionID)
            liveReadRefreshTasks[sessionID]?.cancel()
            liveReadRefreshTasks.removeValue(forKey: sessionID)
        }

        // Stand up watchers for newly-desired sessions.
        for sessionID in desired where liveReadWatchers[sessionID] == nil {
            guard let session = sessions.first(where: { $0.id == sessionID }) else { continue }
            let transcriptURL = session.transcriptURL
            let watcher = liveReadWatcherFactory()
            // Before starting it, which can fail on the spot.
            liveReadWatchers[sessionID] = watcher
            watcher.startWatching(
                fileURL: transcriptURL,
                onChange: { [weak self] in
                    guard let self, self.liveReadSessionIDs.contains(sessionID) else { return }
                    self.scheduleLiveReadTranscriptRefresh(for: sessionID)
                },
                onFailure: { [weak self] error in
                    guard let self else { return }
                    // A failed watcher is dead. Dropping it lets the next
                    // refreshSessions pass set up another, so nothing that
                    // passes (no more file handles, no permission yet) ends
                    // Live Speak for good.
                    self.liveReadWatchers.removeValue(forKey: sessionID)?.stop()
                    // Expected for a brand-new session, whose JSONL appears
                    // with the first prompt: the watcher's own retries only
                    // cover a file being replaced.
                    if case let .openFailed(_, errorNumber) = error, errorNumber == ENOENT {
                        self.liveReadRefreshTasks.removeValue(forKey: sessionID)?.cancel()
                        self.logger.debug(
                            "Transcript not present yet for \(transcriptURL.path, privacy: .public); live-read watcher re-arms on next refresh"
                        )
                        return
                    }
                    self.logger.error(
                        "Live-read watcher error for \(transcriptURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
                    )
                }
            )
            // Catch up any messages that arrived between a previous
            // watcher stopping and this one starting. Idempotent —
            // knownAssistantMessageIDsBySession filters already-seen IDs.
            scheduleLiveReadTranscriptRefresh(for: sessionID)
        }
    }

    private func scheduleLiveReadTranscriptRefresh(for sessionID: SessionSummary.ID) {
        liveReadRefreshTasks[sessionID]?.cancel()
        liveReadRefreshTasks[sessionID] = Task { [weak self] in
            guard let self else { return }
            // Same 150ms debounce as the selected-transcript path —
            // coalesce bursty appends from streaming assistant output.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            await refreshTranscript(for: sessionID)
        }
    }

    private func scheduleSelectedTranscriptRefresh(for sessionID: SessionSummary.ID) {
        selectedTranscriptRefreshTask?.cancel()
        selectedTranscriptRefreshTask = Task { [weak self] in
            guard let self else {
                return
            }

            // Debounce rapid file-system events while Claude is still
            // appending to the transcript. 150ms balances responsiveness
            // for users watching live-read against the coalescing of
            // bursts of appends during streaming assistant output
            // (otherwise every token write would trigger a full parse).
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else {
                return
            }

            await refreshTranscript(for: sessionID)
        }
    }

    private func cachedTranscriptMessages(for sessionID: SessionSummary.ID) -> [TranscriptMessage] {
        transcriptMessagesBySession[sessionID] ?? []
    }

    // Lookup helper so subsystems like NowPlayingCoordinator can
    // surface the text + session for whatever message the speech
    // engine is currently playing. Cross-session because the queue
    // can span sessions (manual clicks from any session land in the
    // same queue alongside Live Speak arrivals).
    // Short spoken label for a session, used by the SpeechController's
    // cross-session attribution cue. `summary` is the sidebar's primary
    // title (the `/name`, derived title, or "New session"); fall back to
    // the project name only when it's blank. Returns nil for an unknown
    // session so the controller simply omits the cue.
    private func attributionLabel(for sessionID: SessionSummary.ID) -> String? {
        guard let session = sessions.first(where: { $0.id == sessionID }) else {
            return nil
        }
        let title = session.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? session.projectName : title
    }

    // What the system's Now Playing display shows for the current utterance.
    // Built from the queued item, not the transcript, so a message outlives
    // its session closing mid-sentence.
    struct SpokenMessage: Equatable {
        let text: String
        let sessionTitle: String?
        let projectPath: String?
    }

    var currentSpokenMessage: SpokenMessage? {
        guard let item = speechController.currentItem else { return nil }
        let session = sessions.first { $0.id == item.sessionID }
        return SpokenMessage(
            text: item.sourceText,
            sessionTitle: session?.summary ?? item.sessionLabel,
            projectPath: session?.projectPath
        )
    }

    private func watcherErrorMessage(_ error: TranscriptFileWatcherError) -> String {
        switch error {
        case let .openFailed(_, errorNumber) where errorNumber == EACCES || errorNumber == EPERM:
            return "Unable to watch transcript for live updates: permission denied. Check Claude transcript access permissions."
        case let .openFailed(_, errorNumber) where errorNumber == EMFILE:
            return "Unable to watch transcript for live updates: too many open files. Try restarting the app."
        case let .openFailed(fileName, errorNumber):
            let systemMessage = String(cString: strerror(errorNumber))
            return "Unable to watch transcript for live updates: \(fileName) (\(systemMessage))"
        }
    }

    private func transcriptLoadErrorMessage(for error: Error) -> String {
        "Unable to load transcript: \(error.localizedDescription)"
    }

    private func sessionLoadErrorMessage(
        failures: [(source: TranscriptSource, error: Error)]
    ) -> String {
        let details = failures
            .map { "\($0.source.displayName): \($0.error.localizedDescription)" }
            .joined(separator: "; ")
        return "Unable to load sessions — \(details)"
    }
}
