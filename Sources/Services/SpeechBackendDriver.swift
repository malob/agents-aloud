import Foundation

struct SpeechRequest: Equatable {
    let playbackID: UUID
    let messageID: String
    let text: String
    let voiceIdentifier: String?
    // Rate is expressed in words per minute. SystemVoice passes it
    // straight to `say -r`; ElevenLabs maps it onto its 0.7-1.2 speed
    // multiplier. This is the natural unit for the surviving backends
    // — AVSpeech's normalized 0.2-0.6 was the awkward outlier and went
    // away with that backend.
    let wordsPerMinute: Int
}

enum SpeechDriverEvent: Equatable {
    case didPause(UUID)
    case didResume(UUID)
    case didFinish(UUID)
    // `affectsEveryMessage`: the cause is the setup (network, key, voice), so
    // the next message would fail the same way.
    case didFail(UUID, description: String, affectsEveryMessage: Bool = false)

    var playbackID: UUID {
        switch self {
        case let .didPause(playbackID),
             let .didResume(playbackID),
             let .didFinish(playbackID),
             let .didFail(playbackID, _, _):
            return playbackID
        }
    }
}

// Adopted by errors that can tell a broken setup from one bad message.
protocol SpeechPlaybackFailure: Error {
    var affectsEveryMessage: Bool { get }
}

extension Error {
    var preventsAllSpeech: Bool {
        if self is URLError { return true }
        return (self as? any SpeechPlaybackFailure)?.affectsEveryMessage ?? false
    }
}

extension SpeechBackendDriver {
    func prepare(wordsPerMinute: Int) {}
}

@MainActor
protocol SpeechBackendDriver: AnyObject {
    var availableVoices: [SpeechVoiceOption] { get }

    func resolveVoiceIdentifier(_ identifier: String?) -> String?
    func start(
        request: SpeechRequest,
        eventHandler: @escaping @MainActor @Sendable (SpeechDriverEvent) -> Void
    ) throws
    // A message is on its way, so get whatever takes time to start going.
    // May be called often, and isn't a promise that `start` follows.
    func prepare(wordsPerMinute: Int)
    func pause()
    func resume()
    // Within the current message, backward if negative.
    func jump(by seconds: Double)
    func stop()
    // A separate one for trying out the voice, so a message in progress keeps
    // its place.
    func makePreviewDriver() -> any SpeechBackendDriver
}
