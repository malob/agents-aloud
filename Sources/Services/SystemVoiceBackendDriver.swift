import Foundation

// Speaks with the system voice: `say` renders it and the app plays it.
//
// The voice is whatever the user picked under System Settings → Accessibility
// → Spoken Content, so there is nothing to choose here. Rate goes to `say`,
// which speaks faster without the artifacts of stretching finished audio.
@MainActor
final class SystemVoiceBackendDriver: SpeechBackendDriver {
    private let renderer: SystemVoiceRenderer
    private let playback: StreamedSpeechPlayback

    init(
        renderer: SystemVoiceRenderer? = nil,
        playback: StreamedSpeechPlayback? = nil
    ) {
        self.renderer = renderer ?? SystemVoiceRenderer()
        self.playback = playback ?? StreamedSpeechPlayback()
    }

    var availableVoices: [SpeechVoiceOption] { [] }

    func resolveVoiceIdentifier(_ identifier: String?) -> String? { identifier }

    func start(
        request: SpeechRequest,
        eventHandler: @escaping @MainActor @Sendable (SpeechDriverEvent) -> Void
    ) throws {
        try playback.start(
            request: request,
            stream: renderer.audio(for: request.text, wordsPerMinute: request.wordsPerMinute),
            sampleRate: SystemVoiceRenderer.sampleRate,
            eventHandler: eventHandler
        )
    }

    func prepare(wordsPerMinute: Int) { renderer.prepare(wordsPerMinute: wordsPerMinute) }
    func pause() { playback.pause() }
    func resume() { playback.resume() }
    func jump(by seconds: Double) { playback.jump(by: seconds) }
    func stop() { playback.stop() }
    func makePreviewDriver() -> any SpeechBackendDriver { SystemVoiceBackendDriver() }
}
