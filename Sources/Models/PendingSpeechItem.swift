import Foundation

// One message retains its rewrite state/result as scheduling priority
// changes. SpeechController projects the listening order from these
// items; becoming ready never independently assigns a playback slot.
struct PendingSpeechItem: Identifiable, Equatable {
    enum RewriteState: Equatable {
        case pending         // not started yet
        case rewriting       // SpeechTextProcessor.process in flight
        case ready(String)   // rewritten text ready for the driver
    }

    // Manual items retain click order ahead of automatic session runs.
    enum Source: Equatable {
        case manual  // user clicked Speak or Speak-from-Here
        case auto    // Live Speak auto-enqueued on transcript arrival
    }

    let id: String               // messageID — also the dedup key
    let sourceText: String       // raw text before rewriting
    var rewriteState: RewriteState
    let source: Source
    let sessionID: String
    // The session's name when the message was queued. Its session can close
    // and leave the sidebar long before its turn to speak comes.
    var sessionLabel: String?
    // Voice and rate are deliberately NOT stored here. They're
    // looked up fresh at speak() time from the current backend +
    // user preferences. That decoupling is what lets the queue
    // survive a backend switch: an item enqueued while AVSpeech was
    // active uses ElevenLabs' voice if the user switches before it
    // plays, instead of carrying a now-meaningless AVSpeech voice ID.

    var isRewriting: Bool {
        if case .rewriting = rewriteState { return true }
        return false
    }

    var readyText: String? {
        if case let .ready(text) = rewriteState { return text }
        return nil
    }
}
