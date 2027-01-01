import Foundation

// Walks a JSONL file from its end, handing over one complete line at a time,
// newest first. Memory stays at one chunk plus the longest single line however
// large the file is, which is what Codex rollouts need: they run to many
// gigabytes, most of it tool output and compaction records between messages.
enum BackwardLineReader {
    static let defaultChunkSize = 8 * 1024 * 1024

    // `body` receives the line without its newline (a slice of the chunk, so
    // copy it to keep it), plus how many bytes from
    // the end of the file its start lies; return false to stop. Bytes after the
    // last newline are a record still being written and are skipped.
    //
    // `floor` must be the start of a line; nothing before it is read.
    //
    // Returns the offset just past the last complete line, the point an
    // incremental read can resume from.
    @discardableResult
    static func forEachLine(
        of url: URL,
        downTo floor: Int = 0,
        chunkSize: Int = defaultChunkSize,
        _ body: (_ line: Data, _ distanceFromEnd: Int) throws -> Bool
    ) throws -> Int {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = Int(try handle.seekToEnd())

        var endOffset: Int?
        // Pieces of a line whose start hasn't been reached yet, last piece first.
        var pending: [Data] = []
        var position = fileSize

        while position > floor {
            let start = max(floor, position - chunkSize)
            let wantsMore = try autoreleasepool { () -> Bool in
                try handle.seek(toOffset: UInt64(start))
                guard let chunk = try handle.read(upToCount: position - start),
                      chunk.count == position - start else {
                    return false
                }

                var lineEnd = chunk.count
                for newline in newlineOffsets(in: chunk).reversed() {
                    if endOffset == nil {
                        endOffset = start + newline + 1
                    } else {
                        var line = chunk[(newline + 1)..<lineEnd]
                        for piece in pending.reversed() { line.append(piece) }
                        pending.removeAll()
                        let distance = fileSize - (start + newline + 1)
                        if !line.isEmpty, try !body(line, distance) { return false }
                    }
                    lineEnd = newline
                }
                if endOffset != nil, lineEnd > 0 {
                    pending.append(Data(chunk[..<lineEnd]))
                }
                return true
            }
            guard wantsMore else { return endOffset ?? floor }
            position = start
        }

        if !pending.isEmpty {
            var line = Data()
            for piece in pending.reversed() { line.append(piece) }
            _ = try body(line, fileSize - floor)
        }
        return endOffset ?? floor
    }

    // memchr rather than a Swift loop: this crosses hundreds of megabytes, and
    // an unoptimized byte loop makes debug builds crawl.
    private static func newlineOffsets(in chunk: Data) -> [Int] {
        chunk.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return [] }
            var offsets: [Int] = []
            var searchStart = 0
            while searchStart < raw.count,
                  let hit = memchr(base + searchStart, 0x0A, raw.count - searchStart) {
                let offset = base.distance(to: UnsafeRawPointer(hit))
                offsets.append(offset)
                searchStart = offset + 1
            }
            return offsets
        }
    }
}
