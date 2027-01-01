import Foundation

// Plays one utterance at a time from a stream of PCM and reports it as
// SpeechDriverEvents. Both backends are a source of audio in front of this,
// so pausing, stopping and finishing behave the same whichever is speaking.
//
// `.didStart` fires as soon as playback is accepted rather than at the first
// sound, which gives the UI an immediate "speaking" state.
@MainActor
final class StreamedSpeechPlayback {
    // The request and its event handler move together: set while an utterance
    // is playing or paused, nil between utterances.
    private struct Active {
        let request: SpeechRequest
        let eventHandler: @MainActor @Sendable (SpeechDriverEvent) -> Void
    }

    private let player: StreamingAudioPlayer
    private var active: Active?

    init(player: StreamingAudioPlayer = StreamingAudioPlayer()) {
        self.player = player
    }

    func start(
        request: SpeechRequest,
        stream: AsyncThrowingStream<Data, Error>,
        sampleRate: Double,
        rate: Double = 1,
        eventHandler: @escaping @MainActor @Sendable (SpeechDriverEvent) -> Void
    ) throws {
        // SpeechController stops the previous utterance first, but two must
        // never overlap.
        player.stop()
        active = Active(request: request, eventHandler: eventHandler)

        do {
            try player.play(
                stream: stream,
                sampleRate: sampleRate,
                rate: rate,
                onFinish: { [weak self] in
                    self?.end(.didFinish(request.playbackID))
                },
                onError: { [weak self] error in
                    self?.end(.didFail(
                        request.playbackID,
                        description: error.localizedDescription,
                        affectsEveryMessage: error.preventsAllSpeech
                    ))
                }
            )
        } catch {
            active = nil
            throw error
        }

        eventHandler(.didStart(request.playbackID))
    }

    func pause() {
        guard let active else { return }
        player.pause()
        active.eventHandler(.didPause(active.request.playbackID))
    }

    func resume() {
        guard let active else { return }
        player.resume()
        active.eventHandler(.didResume(active.request.playbackID))
    }

    func jump(by seconds: Double) {
        player.jump(by: seconds)
    }

    func stop() {
        player.stop()
        active = nil
    }

    private func end(_ event: SpeechDriverEvent) {
        guard let active, active.request.playbackID == event.playbackID else { return }
        self.active = nil
        active.eventHandler(event)
    }
}
