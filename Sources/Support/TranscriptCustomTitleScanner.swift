import Foundation

// Per-transcript progress of the deep title scan. Owned by
// ClaudeStorageService (one entry per transcript path), threaded back
// into the next scan so each summarize pass only reads bytes appended
// since the last one.
struct CustomTitleScanState: Sendable, Equatable {
    // Absolute offset just past the last complete line scanned. Always
    // newline-snapped: a partial line mid-append is left unconsumed and
    // rescanned on the next pass, so a title record written in several
    // syscalls is picked up exactly when it becomes decodable.
    var scannedThrough: UInt64 = 0
    // Last <=128 bytes ending at `scannedThrough`. A mismatch on resume
    // means the already-scanned prefix was rewritten (rewind / edit /
    // session fork) and the scan restarts from zero — same guard, and
    // same accepted gap, as the transcript cache's tail signature: a
    // rewrite that preserves both the total size ordering and those
    // exact boundary bytes goes undetected until relaunch.
    var prefixSignature: Data = Data()
    // Distinct custom-title strings observed, in file order of first
    // appearance. Bounded by the number of renames plus one auto title.
    var seenCustomTitles: Set<String> = []
    // Strings that ai-title records have carried — i.e. titles KNOWN to
    // be machine-generated. Used to discount them when they reappear as
    // custom-title records after a cross-version resume.
    var knownAutoTitles: Set<String> = []
    // Whether any validated ai-title record exists in the file. This is
    // the format discriminator: pre-2.1.222 CLIs always emit ai-title
    // records; 2.1.222+ never does.
    var sawAiTitleRecord: Bool = false
    // The two candidate winners, maintained under both rules; which one
    // `latestCustomTitle` returns depends on the detected format.
    var firstOccurrenceWinner: String?
    var lastUnpoisonedCustomTitle: String?

    // The resolved user-intended title (nil = no custom title found).
    //
    // Old/mixed format (ai-title records present): the last custom-title
    // whose string no ai-title record has carried. Pre-2.1.222 processes
    // re-affirm the CURRENT rename, so plain last-wins is correct there
    // — including rename cycles (A → B → back to A) — and discounting
    // known-auto strings additionally survives the cross-version resume
    // where a 2.1.222 process re-affirms the stale pre-rename auto
    // title as custom-title records.
    //
    // New format (no ai-title records anywhere): the distinct title
    // whose FIRST occurrence is latest. Auto re-affirms start at
    // session birth, so a later-introduced rename always outranks them;
    // recency is unsound because stale auto re-affirms keep landing
    // after the rename.
    var latestCustomTitle: String? {
        sawAiTitleRecord ? lastUnpoisonedCustomTitle : firstOccurrenceWinner
    }
}

// Finds the user-intended `custom-title` ANYWHERE in a transcript
// JSONL without JSON-parsing the whole file.
//
// Why the sidebar's head+tail summarize window isn't enough: a rename
// lands as ONE record while the session process keeps appending its
// own stale title records around it — so the rename drifts arbitrarily
// deep past the 32 KB tail while stale titles keep landing in it, and
// any window-based read shows the auto title over the user's explicit
// rename. Two observed shapes of that failure:
//   - CLI ≤2.1.219: a dormant-session desktop rename writes one
//     custom-title record; the resumed process re-affirms stale
//     `ai-title` records after it.
//   - CLI 2.1.222+: `ai-title` records are gone entirely — the
//     AUTO-generated title is itself written as a `custom-title`
//     record, re-affirmed roughly every turn, byte-identical in shape
//     to a real rename (the desktop app's own store tracks
//     `titleSource: user|auto`, but the JSONL discards it). A rename
//     appears once and the stale auto re-affirms continue after it,
//     so "last custom-title wins" resolves to the WRONG title.
//
// Both `custom-title` and `ai-title` records are scanned; resolution is
// format-conditional (see CustomTitleScanState.latestCustomTitle).
// Known accepted misses, both requiring the JSONL's discarded
// titleSource to resolve: on a NEW-format file, renaming back to any
// previously-introduced string (the re-introduction is byte-identical
// to a stale auto re-affirm), and a rename that exactly equals a
// string some ai-title record carried (discounted as auto; the window
// fallback usually still shows the right string, since the re-affirmed
// tail carries it).
//
// The scan is a raw byte search for the quoted type names, not a
// per-line JSON decode — full-file JSON parsing is exactly what the
// summarize window exists to avoid (see the cold-start
// allocator-contention note in ClaudeStorageService). The quoted
// patterns cannot collide with message CONTENT: any occurrence inside
// a JSON string value has its quotes escaped (`\"custom-title\"`) and
// so differs as bytes. Each hit is still validated by decoding just
// its containing line, so junk never becomes a title. I/O errors
// anywhere in a pass throw — the caller keeps the previous state and
// retries the same region next refresh; only decode failures are
// skipped silently.
enum TranscriptCustomTitleScanner {
    private static let customTitlePattern = Data("\"custom-title\"".utf8)
    private static let aiTitlePattern = Data("\"ai-title\"".utf8)
    private static let chunkSize = 4 * 1024 * 1024
    private static let signatureLength = 128
    // Boundary searches when extracting a hit's containing line give up
    // past this distance — a real title record is ~150 bytes.
    private static let lineBoundarySearchLimit = 1 << 20
    private static let newline: UInt8 = 0x0A

    static func scan(
        url: URL,
        resumingFrom previous: CustomTitleScanState?
    ) throws -> CustomTitleScanState {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()

        var state = previous ?? CustomTitleScanState()
        if state.scannedThrough > fileSize || !prefixMatches(state, in: handle) {
            state = CustomTitleScanState()
        }
        guard fileSize > state.scannedThrough else {
            return state
        }

        var hitOffsets: [UInt64] = []
        var lastNewlineOffset: UInt64?
        // Trailing longest-pattern-minus-one bytes of the previous
        // chunk, re-searched with the next one so a pattern straddling
        // a chunk boundary is still found. No double-count is possible:
        // the carry is shorter than either pattern, so no full match
        // fits inside it.
        let carryLength = customTitlePattern.count - 1
        var carry = Data()
        var position = state.scannedThrough
        try handle.seek(toOffset: position)
        while position < fileSize {
            let wanted = Int(min(UInt64(chunkSize), fileSize - position))
            guard let chunk = try handle.read(upToCount: wanted), !chunk.isEmpty else {
                break
            }
            let combined = carry + chunk
            let combinedStart = position - UInt64(carry.count)
            for pattern in [customTitlePattern, aiTitlePattern] {
                var searchStart = combined.startIndex
                while let match = combined.range(of: pattern, in: searchStart..<combined.endIndex) {
                    hitOffsets.append(combinedStart + UInt64(match.lowerBound - combined.startIndex))
                    searchStart = combined.index(after: match.lowerBound)
                }
            }
            // Newlines are tracked in `chunk` only — ones in the carry
            // were counted on the previous iteration.
            if let newlineIndex = chunk.lastIndex(of: newline) {
                lastNewlineOffset = position + UInt64(newlineIndex)
            }
            position += UInt64(chunk.count)
            carry = Data(combined.suffix(carryLength))
        }

        // Validate in file order (the two patterns' hits interleave, so
        // sort) and fold each record into the state. Re-validating an
        // occurrence in the unconsumed partial-line region on a later
        // pass is harmless — set inserts are idempotent and the
        // "last" trackers just re-land on the same value. Cold-scan
        // cost on a heavily re-affirmed transcript is hundreds of
        // small pread+decode calls, all page-cached; measured well
        // under the summarize read itself.
        for offset in hitOffsets.sorted() {
            guard let record = try validatedRecord(at: offset, in: handle, fileSize: fileSize) else {
                continue
            }
            switch record {
            case let .aiTitle(title):
                state.sawAiTitleRecord = true
                if let title {
                    state.knownAutoTitles.insert(title)
                }
            case let .customTitle(title):
                if state.seenCustomTitles.insert(title).inserted {
                    state.firstOccurrenceWinner = title
                }
                if !state.knownAutoTitles.contains(title) {
                    state.lastUnpoisonedCustomTitle = title
                }
            }
        }

        if let lastNewlineOffset {
            state.scannedThrough = lastNewlineOffset + 1
            state.prefixSignature = try signature(endingAt: state.scannedThrough, in: handle)
        }
        return state
    }

    private static func prefixMatches(_ state: CustomTitleScanState, in handle: FileHandle) -> Bool {
        guard state.scannedThrough > 0 else {
            return true
        }
        guard !state.prefixSignature.isEmpty,
              let bytes = try? read(
                  handle,
                  from: state.scannedThrough - UInt64(state.prefixSignature.count),
                  count: state.prefixSignature.count
              ) else {
            return false
        }
        return bytes == state.prefixSignature
    }

    private struct TitleRecord: Decodable {
        let type: String?
        let customTitle: String?
        let aiTitle: String?
    }

    private enum ValidatedRecord {
        case customTitle(String)     // always non-empty
        case aiTitle(String?)        // record confirmed; title may be empty
    }

    // nil = the bytes at this offset are not a real title record (junk
    // hit, partial line, or oversized line) — skip silently. I/O errors
    // propagate so the pass fails as a whole and the checkpoint never
    // advances past an unread record.
    private static func validatedRecord(
        at occurrence: UInt64,
        in handle: FileHandle,
        fileSize: UInt64
    ) throws -> ValidatedRecord? {
        guard let line = try lineContaining(offset: occurrence, in: handle, fileSize: fileSize),
              let record = try? JSONDecoder().decode(TitleRecord.self, from: line) else {
            return nil
        }
        switch record.type {
        case "custom-title":
            guard let title = normalized(record.customTitle) else { return nil }
            return .customTitle(title)
        case "ai-title":
            return .aiTitle(normalized(record.aiTitle))
        default:
            return nil
        }
    }

    private static func normalized(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func lineContaining(
        offset: UInt64,
        in handle: FileHandle,
        fileSize: UInt64
    ) throws -> Data? {
        // Backward for the line start: expanding windows, because the
        // nearest preceding newline is normally a handful of bytes back
        // (`type` is the record's first key).
        var window = 4096
        var lineStart: UInt64
        while true {
            let start = offset >= UInt64(window) ? offset - UInt64(window) : 0
            let data = try read(handle, from: start, count: Int(offset - start))
            if let newlineIndex = data.lastIndex(of: newline) {
                lineStart = start + UInt64(newlineIndex) + 1
                break
            }
            if start == 0 {
                lineStart = 0
                break
            }
            guard window < lineBoundarySearchLimit else {
                return nil
            }
            window *= 2
        }

        // Forward for the line end (or EOF for an unterminated final line).
        var lineEnd = fileSize
        var cursor = offset
        while cursor < fileSize {
            let count = Int(min(UInt64(4096), fileSize - cursor))
            let data = try read(handle, from: cursor, count: count)
            if data.isEmpty {
                break
            }
            if let newlineIndex = data.firstIndex(of: newline) {
                lineEnd = cursor + UInt64(newlineIndex)
                break
            }
            cursor += UInt64(data.count)
            guard cursor - offset < UInt64(lineBoundarySearchLimit) else {
                return nil
            }
        }

        guard lineEnd > lineStart, lineEnd - lineStart < UInt64(lineBoundarySearchLimit) else {
            return nil
        }
        return try read(handle, from: lineStart, count: Int(lineEnd - lineStart))
    }

    private static func signature(endingAt end: UInt64, in handle: FileHandle) throws -> Data {
        let start = end >= UInt64(signatureLength) ? end - UInt64(signatureLength) : 0
        return try read(handle, from: start, count: Int(end - start))
    }

    private static func read(_ handle: FileHandle, from offset: UInt64, count: Int) throws -> Data {
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: count) ?? Data()
    }
}
