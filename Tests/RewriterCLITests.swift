import Foundation
import Testing
@testable import AgentsAloud

struct RewriterCLITests {
    // Slowest measured rewrites with the default models, 2026-12-31. The time
    // limit has to leave them room without making a stalled short message wait
    // as long as a working long one.
    @Test(arguments: [
        (characters: 250, seconds: 4.1),
        (characters: 2_000, seconds: 10.2),
        (characters: 4_000, seconds: 19.0),
        (characters: 7_900, seconds: 32.5),
        (characters: 13_800, seconds: 33.3),
    ])
    func timeLimitLeavesRoomForMeasuredRewrites(characters: Int, seconds: Double) {
        let limit = RewriterCLI.timeLimit(characterCount: characters, effort: "low")
        #expect(limit > seconds * 1.7)
        #expect(limit < 100)
    }

    @Test
    func shortMessagesAreGivenUpSoon() {
        #expect(RewriterCLI.timeLimit(characterCount: 300, effort: "medium") < 12)
    }

    // Chosen in Settings by someone who accepts the wait.
    @Test(arguments: ["high", "xhigh", "max", nil])
    func slowerEffortsKeepTheFullMinute(effort: String?) {
        #expect(RewriterCLI.timeLimit(characterCount: 300, effort: effort) == 60)
    }

    @Test
    func longReasonsAreCutAtAWord() throws {
        #expect(RewriterCLI.shortReason("  Usage limit reached.\nResets at 3.") == "Usage limit reached.")
        #expect(RewriterCLI.shortReason(" \n ") == nil)

        let short = try #require(RewriterCLI.shortReason(String(repeating: "overloaded ", count: 40)))
        #expect(short.count <= 121)
        #expect(short.hasSuffix("overloaded…"))
    }
}
