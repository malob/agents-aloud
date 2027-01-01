import Foundation
import Observation
import OSLog

// One collection owns pending messages and their rewrite results. The
// projected queue puts manual requests first, then drains Live Speak one
// session at a time. Playback, rewrite selection, and UI positions share
// that projection; preparation never reserves a future playback slot.
// In-flight rewrites finish even when arrivals change what should play
// next. Their results stay attached to the original items until needed.
@MainActor
@Observable
final class SpeechController {
    struct PlaybackError: Identifiable, Equatable {
        let id = UUID()
        let message: String
    }

    private struct ActivePlayback {
        let request: SpeechRequest
        let backend: SpeechBackend
        // Kept whole so a failure can put it back in the queue, rewrite and all.
        let item: PendingSpeechItem

        var messageID: String { item.id }
        var sessionID: String { item.sessionID }
        var source: PendingSpeechItem.Source { item.source }
    }

    private enum PlaybackState {
        case idle
        case speaking(ActivePlayback)
        case paused(ActivePlayback)

        var activePlayback: ActivePlayback? {
            switch self {
            case .idle: return nil
            case let .speaking(active), let .paused(active): return active
            }
        }

        var isSpeaking: Bool {
            if case .speaking = self { return true }
            return false
        }

        var isPaused: Bool {
            if case .paused = self { return true }
            return false
        }
    }

    @ObservationIgnored private let logger = Logger(subsystem: "me.malob.agentsaloud", category: "Speech")
    @ObservationIgnored private var playbackErrorDismissTask: Task<Void, Never>?
    @ObservationIgnored private let systemVoiceDriver: any SpeechBackendDriver
    // Not @ObservationIgnored: the ElevenLabs driver is @Observable, and
    // `availableVoices` reads through this stored property. Keeping the
    // property observable lets SwiftUI propagate voice-list refreshes
    // (populated async after the API key is entered) to Settings' picker.
    let elevenLabsDriver: ElevenLabsBackendDriver

    // The rewriter that transforms source text into speech-ready text.
    // Injected so AppModel can swap it (off / Claude CLI / Apple
    // Intelligence) without the controller knowing which backend is
    // doing the rewriting.
    @ObservationIgnored private var speechTextProcessor: any SpeechTextProcessor

    // Providers for the per-playback voice and rate. Looked up fresh
    // at speak() time rather than baked into queue items, so the
    // queue is robust to both backend switches (each driver has its
    // own voice ID space) and rate changes between enqueue and play.
    // AppModel wires these to point at its own currentVoiceIdentifier
    // and preferredSpeechRate properties.
    @ObservationIgnored var voiceIdentifierProvider: @MainActor () -> String? = { nil }
    @ObservationIgnored var wordsPerMinuteProvider: @MainActor () -> Int = { 400 }

    // Resolves a sessionID to a short, spoken-friendly label for the
    // cross-session attribution cue ("From <label>."). Looked up at
    // speak() time so a renamed session announces its current name, and when
    // a message is queued, as the fallback once its session has closed.
    // AppModel wires this to its session list; nil ⇒ no cue (unknown
    // session, or caller didn't wire a provider).
    @ObservationIgnored var sessionLabelProvider: @MainActor (String) -> String? = { _ in nil }

    // Whether the FIRST utterance of a stream (no prior session
    // context) should still be attributed. Normally false — you don't
    // need "From X" before the only thing playing. AppModel wires this
    // to "more than one session has Live Speak on," so a cold start
    // with several live sources orients the listener instead of leaving
    // the first message anonymous.
    @ObservationIgnored var shouldAttributeFirstUtteranceProvider: @MainActor () -> Bool = { false }

    // Told why when a rewrite fails and its message will be read as written,
    // give or take the symbols. Only the first failure in a row is reported: a broken
    // rewriter fails on every message, and one notice says so.
    @ObservationIgnored var rewriteFailureHandler: @MainActor (String) -> Void = { _ in }
    @ObservationIgnored private var isRewriterFailing = false
    // Tells results of the current rewriter from those of one it replaced.
    @ObservationIgnored private var processorGeneration = 0

    // The session whose message was last sent to a driver. Drives the
    // attribution cue: a new item whose sessionID differs from this
    // gets a "From <label>." preamble. nil at the start of a stream
    // (launch, or after stop()) so the first utterance is never
    // prefixed — only genuine transitions are announced, which keeps
    // single-session listening completely cue-free.
    @ObservationIgnored private var lastPlayedSessionID: String?

    private var playbackState: PlaybackState = .idle
    // Preserve arrival order independently of the projected listening
    // order so the oldest remaining message decides the next session.
    private var pendingItems: [PendingSpeechItem] = []
    // Separate from attribution: manual playback/preview is a detour,
    // not a transfer of the automatic session's turn.
    private var autoSessionID: String?

    var queue: [PendingSpeechItem] {
        var result: [PendingSpeechItem] = []
        var sessionOrder: [String] = []
        var autoItems: [String: [PendingSpeechItem]] = [:]
        for item in pendingItems {
            if item.source == .manual {
                result.append(item)
            } else {
                if autoItems[item.sessionID] == nil {
                    sessionOrder.append(item.sessionID)
                }
                autoItems[item.sessionID, default: []].append(item)
            }
        }
        if let autoSessionID, let currentRun = autoItems.removeValue(forKey: autoSessionID) {
            result.append(contentsOf: currentRun)
        }
        for sessionID in sessionOrder {
            result.append(contentsOf: autoItems[sessionID] ?? [])
        }
        return result
    }

    // Rewrites in progress, by message. Usually one, which works through the
    // queue in listening order. A second joins it only when the message that
    // should play next would otherwise wait behind another one's rewrite, all
    // of it silence if nothing is playing. Each runs to completion: only Stop,
    // removing the message, or turning off its session's Live Speak cancels it.
    @ObservationIgnored private var rewriteTasks: [String: Task<Void, Never>] = [:]
    private static let maximumRewrites = 2

    // Asks for the voice to be kept ready again and again while anything is
    // queued, because a driver stops once nobody has asked for two minutes and
    // the next message can be further off than that: behind a long one, a
    // pause or a Hold.
    @ObservationIgnored private var voiceReadiness: Task<Void, Never>?
    private let voiceReadinessInterval: Duration

    // Gate on auto (Live Speak) promotion: "sessions can't interrupt
    // me while I work." Deliberately NOT a playback state — engaging
    // it never touches the current utterance, and pause / resume /
    // stop / skip keep their exact meaning while it's on. Folding it
    // into pause was considered and rejected: a manual Speak during a
    // hold would then make the transport button silently change
    // meaning mid-message (pausing "that message" but reverting to
    // "held" when it ended).
    //
    // Not persisted across launches on purpose. A hold expresses
    // "right now"; restoring it at launch would silently muzzle the
    // app with no event to make the state discoverable.
    var isHoldingAutoItems: Bool = false {
        didSet {
            guard oldValue != isHoldingAutoItems else { return }
            // Releasing flushes the backlog in full, in order. No
            // collapsing to newest-per-session: skip and stop already
            // give the user cheap ways to shed a backlog they don't
            // want, and replay is sometimes the point.
            onQueueChanged()
        }
    }

    // Set when playback failed in a way that would use up the queue: the
    // network or key is bad, two messages failed in a row, or it happened
    // while the user had speech paused. The failed message goes back to the
    // front and nothing plays until the user resumes, asks for a message, or
    // stops. A listener in another app can't see an error banner, so skipping
    // ahead would lose the whole backlog without a sound.
    private(set) var playbackSuspension: PlaybackSuspension?
    @ObservationIgnored private var consecutiveFailures = 0

    struct PlaybackSuspension: Equatable {
        let message: String
    }

    var backend: SpeechBackend = .systemVoice {
        didSet {
            guard oldValue != backend else { return }
            // Backend switch is NOT a reset. The currently-playing
            // utterance continues on the old driver until it finishes
            // naturally (activeDriver is captured from the stored
            // playback's backend, not from this var). The queue
            // persists — its items don't carry voice IDs, so each
            // one will pick up the current backend via the providers
            // when it's next to play.
        }
    }

    init(
        systemVoiceDriver: any SpeechBackendDriver = SystemVoiceBackendDriver(),
        elevenLabsDriver: ElevenLabsBackendDriver = ElevenLabsBackendDriver(
            client: ElevenLabsClient(apiKey: "")
        ),
        speechTextProcessor: any SpeechTextProcessor = PassthroughSpeechProcessor(),
        voiceReadinessInterval: Duration = .seconds(60)
    ) {
        self.systemVoiceDriver = systemVoiceDriver
        self.elevenLabsDriver = elevenLabsDriver
        self.speechTextProcessor = speechTextProcessor
        self.voiceReadinessInterval = voiceReadinessInterval
    }

    deinit {
        playbackErrorDismissTask?.cancel()
        rewriteTasks.values.forEach { $0.cancel() }
        voiceReadiness?.cancel()
    }

    // Called by AppModel when the user toggles the optimization mode in
    // Settings. Swapping mid-queue is OK — items already rewritten keep
    // their .ready text; items still .pending will be rewritten by the
    // new processor when their turn comes up.
    func setSpeechTextProcessor(_ processor: any SpeechTextProcessor) {
        speechTextProcessor = processor
        processorGeneration += 1
        isRewriterFailing = false
    }

    var isSpeaking: Bool { playbackState.isSpeaking }
    var isPaused: Bool { playbackState.isPaused }
    var canJump: Bool { playbackState.activePlayback != nil }
    var canResume: Bool { isPaused || (playbackSuspension != nil && !isSpeaking) }
    var currentMessageID: String? { playbackState.activePlayback?.messageID }
    // Session that owns the currently-active utterance (playing OR
    // paused), nil when idle. Lets the UI show which session is
    // speaking right now — distinct from liveReadSessionIDs (which
    // sessions WILL auto-read) and from lastPlayedSessionID (which
    // persists past the end of playback for the attribution cue).
    var currentSessionID: String? { playbackState.activePlayback?.sessionID }
    var currentItem: PendingSpeechItem? { playbackState.activePlayback?.item }

    // Everything the UI needs to render per-row status for a given
    // message. One enum instead of a grab-bag of booleans so the row
    // view just switches on it.
    enum MessageStatus: Equatable {
        case idle
        case speaking                        // currently playing
        case rewriting                       // may be preparing a later item
        case queued(position: Int)           // in queue, 0-indexed position

        var isInFlight: Bool {
            switch self {
            case .speaking, .rewriting, .queued: return true
            case .idle: return false
            }
        }
    }

    func status(for messageID: String) -> MessageStatus {
        if currentMessageID == messageID { return .speaking }
        let orderedItems = queue
        guard let index = orderedItems.firstIndex(where: { $0.id == messageID }) else {
            return .idle
        }
        if case .rewriting = orderedItems[index].rewriteState {
            return .rewriting
        }
        return .queued(position: index)
    }

    // Voice list is backend-scoped: SystemVoice exposes nothing (uses
    // the system-wide voice); ElevenLabs exposes the user's account
    // voices. Callers read this reactively (the Settings picker binds
    // to it), so whenever `backend` changes this returns the right
    // set automatically.
    var availableVoices: [SpeechVoiceOption] {
        driver(for: backend).availableVoices
    }

    var defaultVoiceIdentifier: String? {
        driver(for: backend).resolveVoiceIdentifier(nil)
    }

    var playbackError: PlaybackError?

    func resolveVoiceIdentifier(_ identifier: String?) -> String? {
        driver(for: backend).resolveVoiceIdentifier(identifier)
    }

    // MARK: - Queue mutation (external API)

    // User clicked Speak on a message. Manual insert rule: land right
    // after the last manual item in the queue (or right after the
    // playhead if there's no manual item yet), preserving FIFO order
    // of manual clicks and keeping auto (Live Speak) items behind all
    // manual items.
    //
    // A queued auto item can become a manual request without repeating
    // its rewrite. Already-manual or currently-playing items stay put.
    func insertManual(
        messageID: String,
        sourceText: String,
        sessionID: String
    ) {
        appendManual(messageID: messageID, sourceText: sourceText, sessionID: sessionID)
        clearPlaybackSuspension()
        onQueueChanged()
    }

    // Speak-from-Here batches a sequence of messages into the manual
    // slot contiguously. All are .manual so subsequent manual clicks
    // land after this whole block, not in the middle of it.
    func insertManualSequence(
        _ messages: [(messageID: String, sourceText: String, sessionID: String)]
    ) {
        guard !messages.isEmpty else { return }
        for message in messages {
            appendManual(
                messageID: message.messageID,
                sourceText: message.sourceText,
                sessionID: message.sessionID
            )
        }
        clearPlaybackSuspension()
        onQueueChanged()
    }

    // Keep original arrival order; the projection extends the current
    // session's run even when another session has older waiting items.
    func insertAuto(
        messageID: String,
        sourceText: String,
        sessionID: String
    ) {
        guard !isQueuedOrActive(messageID: messageID) else { return }

        let item = PendingSpeechItem(
            id: messageID,
            sourceText: sourceText,
            rewriteState: .pending,
            source: .auto,
            sessionID: sessionID,
            sessionLabel: sessionLabelProvider(sessionID)
        )
        pendingItems.append(item)
        onQueueChanged()
    }

    // MARK: - Settings voice preview

    // One-shot sample for the Settings window: plays immediately with the
    // current backend, voice and rate so tuning isn't blind. It stays out of
    // the queue, on a driver of its own: a message in progress waits for it
    // and carries on, or stays paused if it was.
    static let previewSampleText =
        "Here's how Agents Aloud sounds right now. Adjust the voice and speech rate until this is comfortable to listen to."

    private struct Preview {
        let driver: any SpeechBackendDriver
        let playbackID: UUID
        let interruptedMessage: Bool
    }

    private var preview: Preview?

    var isPreviewing: Bool { preview != nil }
    var isPausedForPreview: Bool { isPaused && preview?.interruptedMessage == true }

    func speakPreview() {
        guard preview == nil else { return }
        let interruptsMessage = isSpeaking
        activeDriver?.pause()

        let request = SpeechRequest(
            playbackID: UUID(),
            messageID: "settings-voice-preview",
            text: Self.previewSampleText,
            voiceIdentifier: voiceIdentifierProvider(),
            wordsPerMinute: wordsPerMinuteProvider()
        )
        let driver = currentDriver.makePreviewDriver()
        preview = Preview(driver: driver, playbackID: request.playbackID, interruptedMessage: interruptsMessage)
        do {
            try driver.start(request: request) { [weak self] event in
                self?.handlePreviewEvent(event)
            }
        } catch {
            showPlaybackError(error.localizedDescription)
            stopPreview()
        }
    }

    func stopPreview() {
        guard let preview else { return }
        discardPreview()
        if preview.interruptedMessage, isPaused { activeDriver?.resume() }
        onQueueChanged()
    }

    private func discardPreview() {
        preview?.driver.stop()
        preview = nil
    }

    private func handlePreviewEvent(_ event: SpeechDriverEvent) {
        guard event.playbackID == preview?.playbackID else { return }
        switch event {
        case .didPause, .didResume:
            break
        case .didFinish:
            stopPreview()
        case let .didFail(_, description, _):
            showPlaybackError(description)
            stopPreview()
        }
    }

    // MARK: - Playback controls

    func pause() {
        activeDriver?.pause()
    }

    func resume() {
        discardPreview()
        if let activeDriver {
            activeDriver.resume()
        } else if playbackSuspension != nil {
            clearPlaybackSuspension()
            onQueueChanged()
        }
    }

    // Back or forward within the current message. Going past its end moves on
    // to the next one, like skipping it.
    func jump(by seconds: Double) {
        activeDriver?.jump(by: seconds)
    }

    // Full stop: kill current audio, drop the queue, cancel any
    // in-flight rewrite. User's "stop everything" intent.
    func stop() {
        discardPreview()
        activeDriver?.stop()
        playbackState = .idle
        // End the attribution stream: the next message is a fresh
        // start, not a transition from whatever was last heard.
        lastPlayedSessionID = nil
        clearPlaybackSuspension()
        clearQueueAndRewrites()
    }

    // Per-item cancel. Removes a single message from the speech
    // pipeline without affecting anything else:
    //
    //  - If `messageID` is currently playing: stop that utterance,
    //    promote the next ready item in the queue (if any). Other
    //    queued items are untouched — this is "skip," not "stop."
    //  - If `messageID` is being rewritten: cancel that rewrite, remove
    //    the message from the queue, and start on the next pending item.
    //  - If `messageID` is otherwise in the queue: just remove it.
    //  - If `messageID` is nowhere in the pipeline: no-op.
    //
    // Used by the per-row pill's hover-to-cancel affordance.
    func cancel(messageID: String) {
        if currentMessageID == messageID {
            activeDriver?.stop()
            playbackState = .idle
            onQueueChanged()
            return
        }
        guard let index = pendingItems.firstIndex(where: { $0.id == messageID }) else {
            return
        }
        cancelRewrite(of: messageID)
        pendingItems.remove(at: index)
        onQueueChanged()
    }

    // Drop queued AUTO items belonging to a specific session but
    // preserve everything else (manual items, auto items from other
    // sessions, the current utterance). Used by "Stop Live Speak"
    // for one session; manual intent survives toggling automatic speech off.
    func drainAutoQueue(for sessionID: String) {
        let drained = pendingItems.filter { $0.source == .auto && $0.sessionID == sessionID }
        for item in drained { cancelRewrite(of: item.id) }
        pendingItems.removeAll(where: drained.contains)
        onQueueChanged()
    }

    func dismissPlaybackError() {
        playbackErrorDismissTask?.cancel()
        playbackErrorDismissTask = nil
        playbackError = nil
    }

    // MARK: - Internal queue mechanics

    private func isQueuedOrActive(messageID: String) -> Bool {
        if playbackState.activePlayback?.messageID == messageID { return true }
        return pendingItems.contains(where: { $0.id == messageID })
    }

    private func appendManual(messageID: String, sourceText: String, sessionID: String) {
        guard currentMessageID != messageID else { return }
        if let index = pendingItems.firstIndex(where: { $0.id == messageID }) {
            guard pendingItems[index].source == .auto else { return }
            // A sequence may overlap Live Speak's backlog. Claim those
            // items in the requested sequence order instead of skipping
            // them and leaving holes to be played later as automatic work.
            let existing = pendingItems.remove(at: index)
            pendingItems.append(PendingSpeechItem(
                id: existing.id,
                sourceText: existing.sourceText,
                rewriteState: existing.rewriteState,
                source: .manual,
                sessionID: existing.sessionID,
                sessionLabel: existing.sessionLabel
            ))
        } else {
            pendingItems.append(PendingSpeechItem(
                id: messageID,
                sourceText: sourceText,
                rewriteState: .pending,
                source: .manual,
                sessionID: sessionID,
                sessionLabel: sessionLabelProvider(sessionID)
            ))
        }
    }

    private func updateAutoSession() {
        // Even with no remaining A items, an A utterance still playing
        // (or paused) lets new A arrivals extend its run. Preparing B in
        // the meantime must not reserve B's turn.
        if let active = playbackState.activePlayback, active.source == .auto {
            autoSessionID = active.sessionID
            return
        }
        if let autoSessionID,
           pendingItems.contains(where: { $0.source == .auto && $0.sessionID == autoSessionID }) {
            return
        }
        autoSessionID = nil
        // Manual playback and Hold may suspend a run, but don't select
        // the next one speculatively. Once selected, the session keeps
        // its turn even if its first message is still being rewritten.
        guard playbackState.activePlayback == nil,
              !isHoldingAutoItems,
              !pendingItems.contains(where: { $0.source == .manual }) else { return }
        autoSessionID = pendingItems.first(where: { $0.source == .auto })?.sessionID
    }

    // Reconcile the session at every mutation/completion before either
    // consumer selects work; both use the same projected queue.
    private func onQueueChanged() {
        // With nothing left to protect, the next arrival gets a fresh try.
        if pendingItems.isEmpty { clearPlaybackSuspension() }
        updateAutoSession()
        startRewritesIfNeeded()
        promoteNextIfReady()
        keepVoiceReady()
    }

    // The next message takes seconds to rewrite, or is waiting for this one to
    // end: time in which the voice can get ready.
    private func keepVoiceReady() {
        voiceReadiness?.cancel()
        voiceReadiness = nil
        guard !pendingItems.isEmpty else { return }
        currentDriver.prepare(wordsPerMinute: wordsPerMinuteProvider())
        voiceReadiness = Task { [weak self, voiceReadinessInterval] in
            try? await Task.sleep(for: voiceReadinessInterval)
            guard !Task.isCancelled else { return }
            self?.keepVoiceReady()
        }
    }

    private func cancelRewrite(of messageID: String) {
        rewriteTasks.removeValue(forKey: messageID)?.cancel()
    }

    private func startRewritesIfNeeded() {
        // Use listening priority, including manual requests and the
        // current session's newest arrivals. With none left to prepare,
        // work ahead into other sessions (also while Hold is engaged).
        if rewriteTasks.isEmpty, let item = queue.first(where: { $0.rewriteState == .pending }) {
            startRewrite(of: item)
        }
        if rewriteTasks.count < Self.maximumRewrites, let item = nextToPlay, item.rewriteState == .pending {
            startRewrite(of: item)
        }
    }

    private func startRewrite(of item: PendingSpeechItem) {
        guard let index = pendingItems.firstIndex(where: { $0.id == item.id }) else { return }
        pendingItems[index].rewriteState = .rewriting

        // Snapshot processor locally so the Task closes over the
        // current instance even if setSpeechTextProcessor swaps it
        // mid-rewrite (the in-flight call continues with the old one).
        let processor = speechTextProcessor
        let generation = processorGeneration
        rewriteTasks[item.id] = Task { [weak self] in
            let rewrite = await processor.rewrite(text: item.sourceText)
            // The same message may have been queued again since.
            guard !Task.isCancelled else { return }
            self?.handleRewriteResult(messageID: item.id, rewrite: rewrite, generation: generation)
        }
    }

    private func handleRewriteResult(messageID: String, rewrite: SpeechRewrite, generation: Int) {
        rewriteTasks[messageID] = nil

        if let idx = pendingItems.firstIndex(where: { $0.id == messageID }) {
            pendingItems[idx].rewriteState = .ready(rewrite.text)
        }

        // Once the user has replaced a rewriter, how its last messages went is
        // no news, and must not pass for a failure or success of the new one.
        if generation == processorGeneration {
            if let failure = rewrite.failure, !isRewriterFailing {
                rewriteFailureHandler(failure)
            }
            isRewriterFailing = rewrite.failure != nil
        }

        onQueueChanged()
    }

    // Pending/rewriting items still belong to the run: wait for the
    // selected item rather than letting another session's ready text
    // jump it. Manual requests play through Hold; automatic items don't.
    private func promoteNextIfReady() {
        guard playbackState.activePlayback == nil, preview == nil else { return }
        guard let item = nextToPlay,
              case let .ready(text) = item.rewriteState,
              let index = pendingItems.firstIndex(where: { $0.id == item.id }) else { return }

        pendingItems.remove(at: index)
        speak(text: text, item: item)
    }

    private var nextToPlay: PendingSpeechItem? { queue.first { !isGated($0) } }

    private func isGated(_ item: PendingSpeechItem) -> Bool {
        playbackSuspension != nil || (isHoldingAutoItems && item.source == .auto)
    }

    private func clearPlaybackSuspension() {
        playbackSuspension = nil
        consecutiveFailures = 0
    }

    // One bad message is skipped so the rest can play. Anything that looks
    // like it would repeat stops the queue instead; resuming starts the count
    // again, so a message that keeps failing on its own gets skipped then.
    private func handlePlaybackFailure(
        of item: PendingSpeechItem,
        description: String,
        affectsEveryMessage: Bool,
        whilePaused: Bool
    ) {
        logger.error(
            "Playback failed for \(item.id, privacy: .public): \(description, privacy: .public)"
        )
        showPlaybackError(description)
        playbackState = .idle
        consecutiveFailures += 1
        if affectsEveryMessage || whilePaused || consecutiveFailures > 1 {
            pendingItems.insert(item, at: 0)
            playbackSuspension = PlaybackSuspension(message: description)
        }
        onQueueChanged()
    }

    // Build a SpeechRequest from a PendingSpeechItem's ready state and
    // start the driver. Voice + rate are looked up via the providers
    // at this moment — NOT captured at insert time — so mid-queue
    // backend switches and rate changes take effect for the next
    // item without needing to invalidate the queue.
    private func speak(text: String, item: PendingSpeechItem) {
        // messageID stays the real ID (event routing, Now Playing,
        // dedup all key on it); only the spoken text carries the cue.
        let request = SpeechRequest(
            playbackID: UUID(),
            messageID: item.id,
            text: attributedText(text, for: item),
            voiceIdentifier: voiceIdentifierProvider(),
            wordsPerMinute: wordsPerMinuteProvider()
        )
        let driver = currentDriver
        let activePlayback = ActivePlayback(
            request: request,
            backend: backend,
            item: item
        )

        do {
            try driver.start(
                request: request,
                eventHandler: handleDriverEvent(_:)
            )
            // Advance the attribution frontier only once playback has
            // actually started — a failed start never reached the ear,
            // so the next item should still transition from the prior
            // session, not this one.
            lastPlayedSessionID = item.sessionID
            playbackState = .speaking(activePlayback)
        } catch {
            handlePlaybackFailure(
                of: item,
                description: error.localizedDescription,
                affectsEveryMessage: error.preventsAllSpeech,
                whilePaused: false
            )
        }
    }

    // Prepend "From <label>." when this item comes from a different
    // session than the last thing spoken, so a listener can follow a
    // queue that interleaves sessions. No cue on the first utterance
    // of a stream (lastPlayedSessionID == nil) or within one session.
    private func attributedText(_ text: String, for item: PendingSpeechItem) -> String {
        guard shouldAttribute(item) else { return text }
        guard let label = (sessionLabelProvider(item.sessionID) ?? item.sessionLabel)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !label.isEmpty else {
            return text
        }
        return "From \(label). \(text)"
    }

    private func shouldAttribute(_ item: PendingSpeechItem) -> Bool {
        guard let previous = lastPlayedSessionID else {
            // No prior context (stream start, or just after stop()).
            // Only orient the listener when the source is genuinely
            // ambiguous — more than one session can auto-speak.
            return shouldAttributeFirstUtteranceProvider()
        }
        return previous != item.sessionID
    }

    private var currentDriver: any SpeechBackendDriver {
        driver(for: backend)
    }

    private var activeDriver: (any SpeechBackendDriver)? {
        guard let activePlayback = playbackState.activePlayback else {
            return nil
        }

        return driver(for: activePlayback.backend)
    }

    private func driver(for backend: SpeechBackend) -> any SpeechBackendDriver {
        switch backend {
        case .systemVoice:
            return systemVoiceDriver
        case .elevenLabs:
            return elevenLabsDriver
        }
    }

    private func clearQueueAndRewrites() {
        pendingItems.removeAll()
        autoSessionID = nil
        rewriteTasks.values.forEach { $0.cancel() }
        rewriteTasks.removeAll()
    }

    private func showPlaybackError(_ message: String) {
        let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedMessage.isEmpty else {
            return
        }

        playbackErrorDismissTask?.cancel()
        let playbackError = PlaybackError(message: trimmedMessage)
        self.playbackError = playbackError
        playbackErrorDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, self.playbackError?.id == playbackError.id else {
                return
            }

            self.playbackError = nil
        }
    }

    private func handleDriverEvent(_ event: SpeechDriverEvent) {
        guard let activePlayback = playbackState.activePlayback,
              activePlayback.request.playbackID == event.playbackID else {
            return
        }

        switch event {
        case .didResume:
            playbackState = .speaking(activePlayback)
        case .didPause:
            playbackState = .paused(activePlayback)
        case .didFinish:
            consecutiveFailures = 0
            playbackState = .idle
            onQueueChanged()
        case let .didFail(_, description, affectsEveryMessage):
            handlePlaybackFailure(
                of: activePlayback.item,
                description: description,
                affectsEveryMessage: affectsEveryMessage,
                whilePaused: isPaused
            )
        }
    }
}
