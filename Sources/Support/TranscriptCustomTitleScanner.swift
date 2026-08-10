import Foundation

// Per-transcript progress of the deep custom-title scan. Owned by
// ClaudeStorageService (one entry per transcript path), threaded back
// into the next scan so each summarize pass only reads bytes appended
// since the last one.
struct CustomTitleScanState: Sendable, Equatable {
    // Absolute offset just past the last complete line scanned. Always
    // newline-snapped: a partial line mid-append is left unconsumed and
    // rescanned on the next pass, so a custom-title record written in
    // several syscalls is picked up exactly when it becomes decodable.
    var scannedThrough: UInt64 = 0
    // Last <=128 bytes ending at `scannedThrough`. A mismatch on resume
    // means the already-scanned prefix was rewritten (rewind / edit /
    // session fork) and the scan restarts from zero — same guard as the
    // transcript cache's tail signature.
    var prefixSignature: Data = Data()
    // The distinct title whose FIRST occurrence is latest in the file
    // — NOT the last record's title. See the ordering rule in the
    // scanner's header comment.
    var latestCustomTitle: String?
    // Distinct title strings already observed, in support of the
    // first-occurrence rule across incremental scans. Bounded by the
    // number of times the session was renamed (plus one auto title).
    var seenTitles: Set<String> = []
}

// Finds the user-intended `custom-title` ANYWHERE in a transcript
// JSONL without JSON-parsing the whole file.
//
// Why the sidebar's head+tail summarize window isn't enough: a rename
// lands as ONE record while the session process keeps appending its
// own stale title records around it — so the rename drifts arbitrarily
// deep past the 32 KB tail while stale titles keep landing in it, and
// any window- or recency-based read shows the auto title over the
// user's explicit rename. Two observed shapes of that failure:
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
// Ordering rule: the winner is the distinct title whose FIRST
// occurrence is latest in the file. The auto title's re-affirmations
// begin at the session's start, so its first occurrence predates any
// rename; a rename introduces a string not seen before. Renaming
// again introduces a newer-first-occurrence string and wins. For
// pre-2.1.222 transcripts (where every custom-title record was a
// rename, re-affirmed) this collapses to exactly the old last-wins
// behavior: re-affirmations never move a title's first occurrence,
// and a newer rename's first occurrence is later than the old one's.
// Known accepted miss: deliberately renaming BACK to the exact auto
// title string loses to the intermediate rename.
//
// The scan is a raw byte search for `"custom-title"`, not a per-line
// JSON decode — full-file JSON parsing is exactly what the summarize
// window exists to avoid (see the cold-start allocator-contention note
// in ClaudeStorageService). The quoted pattern cannot collide with
// message CONTENT: any occurrence inside a JSON string value has its
// quotes escaped (`\"custom-title\"`) and so differs as bytes. Each hit
// is still validated by decoding just its containing line, so a decode
// failure or a non-custom-title record is skipped, never trusted.
enum TranscriptCustomTitleScanner {
    private static let pattern = Data("\"custom-title\"".utf8)
    private static let chunkSize = 4 * 1024 * 1024
    private static let signatureLength = 128
    // Boundary searches when extracting a hit's containing line give up
    // past this distance — a real custom-title record is ~150 bytes.
    private static let lineBoundarySearchLimit = 1 << 20
    private static let newline: UInt8 = 0x0A

    // Never throws: on any I/O error the previous state is returned
    // unchanged, so the next refresh simply retries the same region.
    static func scan(url: URL, resumingFrom previous: CustomTitleScanState?) -> CustomTitleScanState {
        (try? scanOrThrow(url: url, resumingFrom: previous)) ?? previous ?? CustomTitleScanState()
    }

    private static func scanOrThrow(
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

        var occurrenceOffsets: [UInt64] = []
        var lastNewlineOffset: UInt64?
        // Trailing pattern-length-minus-one bytes of the previous chunk,
        // re-searched with the next one so a pattern straddling a chunk
        // boundary is still found. No double-count is possible: the
        // carry is shorter than the pattern, so no full match fits
        // inside it.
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
            var searchStart = combined.startIndex
            while let match = combined.range(of: pattern, in: searchStart..<combined.endIndex) {
                occurrenceOffsets.append(combinedStart + UInt64(match.lowerBound - combined.startIndex))
                searchStart = combined.index(after: match.lowerBound)
            }
            // Newlines are tracked in `chunk` only — ones in the carry
            // were counted on the previous iteration.
            if let newlineIndex = chunk.lastIndex(of: newline) {
                lastNewlineOffset = position + UInt64(newlineIndex)
            }
            position += UInt64(chunk.count)
            carry = Data(combined.suffix(pattern.count - 1))
        }

        // Validate in file order and apply the first-occurrence rule:
        // only a title string not seen before becomes the new winner.
        // Re-validating an occurrence in the unconsumed partial-line
        // region on a later pass is harmless — its title is already in
        // seenTitles. Cold-scan cost on a heavily re-affirmed
        // transcript is hundreds of small pread+decode calls, all
        // page-cached; measured well under the summarize read itself.
        for offset in occurrenceOffsets {
            guard let title = validatedTitle(at: offset, in: handle, fileSize: fileSize) else {
                continue
            }
            if state.seenTitles.insert(title).inserted {
                state.latestCustomTitle = title
            }
        }

        if let lastNewlineOffset {
            state.scannedThrough = lastNewlineOffset + 1
            state.prefixSignature = signature(endingAt: state.scannedThrough, in: handle)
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

    private struct CustomTitleRecord: Decodable {
        let type: String?
        let customTitle: String?
    }

    private static func validatedTitle(
        at occurrence: UInt64,
        in handle: FileHandle,
        fileSize: UInt64
    ) -> String? {
        guard let line = try? lineContaining(offset: occurrence, in: handle, fileSize: fileSize),
              let record = try? JSONDecoder().decode(CustomTitleRecord.self, from: line),
              record.type == "custom-title" else {
            return nil
        }
        let title = record.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? nil : title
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

    private static func signature(endingAt end: UInt64, in handle: FileHandle) -> Data {
        let start = end >= UInt64(signatureLength) ? end - UInt64(signatureLength) : 0
        return (try? read(handle, from: start, count: Int(end - start))) ?? Data()
    }

    private static func read(_ handle: FileHandle, from offset: UInt64, count: Int) throws -> Data {
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: count) ?? Data()
    }
}
