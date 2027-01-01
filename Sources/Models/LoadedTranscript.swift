import Foundation

// What a storage service returns for one session: the messages to show, plus
// how far through the conversation it has read.
struct LoadedTranscript: Sendable {
    let messages: [TranscriptMessage]
    // Counts assistant messages the filter left out as well. Live Speak treats
    // anything newer as an arrival, so without the hidden ones, turning the
    // filter off would read them all out as if they had just been written.
    let newestAssistantTimestamp: Date?
}

extension Sequence where Element == TranscriptMessage {
    var newestAssistantTimestamp: Date? {
        lazy.filter(\.isAssistant).map(\.timestamp).max()
    }
}
