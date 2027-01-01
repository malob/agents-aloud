import Foundation

// Plays one utterance at a time from a stream of PCM and reports it as
// SpeechDriverEvents. Both backends are a source of audio in front of this,
// so pausing, stopping and finishing behave the same whichever is speaking.
@MainActor
final class StreamedSpeechPlayback {
    // The request and its event handler move together: set while an utterance
    // is playing or paused, nil between utterances.
    private struct Active {
        let request: SpeechRequest
        let eventHandler: @MainActor @Sendable (SpeechDriverEvent) -> Void
    }

    // Made for the first utterance. Creating one talks to the audio system on
    // the main thread, and each backend has a playback whether it's used or not.
    private var player: StreamingAudioPlayer?
    private var active: Active?

    init(player: StreamingAudioPlayer? = nil) {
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
        let player = self.player ?? StreamingAudioPlayer()
        self.player = player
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
    }

    func pause() {
        guard let active else { return }
        player?.pause()
        active.eventHandler(.didPause(active.request.playbackID))
    }

    func resume() {
        guard let active else { return }
        player?.resume()
        active.eventHandler(.didResume(active.request.playbackID))
    }

    func jump(by seconds: Double) {
        player?.jump(by: seconds)
    }

    func stop() {
        player?.stop()
        active = nil
    }

    private func end(_ event: SpeechDriverEvent) {
        guard let active, active.request.playbackID == event.playbackID else { return }
        self.active = nil
        active.eventHandler(event)
    }
}
