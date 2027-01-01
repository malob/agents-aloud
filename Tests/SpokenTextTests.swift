import Foundation
import Testing
@testable import AgentsAloud

struct SpokenTextTests {
    @Test(arguments: [
        ("**Done.** All `84` tests pass.", "Done. All 84 tests pass."),
        ("## What changed\n\nTwo things.", "What changed.\nTwo things."),
        ("- First\n- Second one.", "First.\nSecond one."),
        ("1. Stop it\n2. Start it\n\nThen wait.", "1. Stop it.\n2. Start it.\nThen wait."),
        ("See [the guide](https://example.com/a?b=c).", "See the guide."),
        ("Raw: https://example.com/a/b?c=d. Then more.", "Raw: a link to example.com. Then more."),
        ("![a chart](https://example.com/x.png)", "a chart."),
        ("Call `getOrderTotal()` with `MAX_RETRY_COUNT`.", "Call get order total with MAX retry count."),
        ("It's in `src/config/QueueRouter.swift` now.", "It's in Queue Router.swift now."),
        ("> Quoted *exactly* so", "Quoted exactly so."),
        ("It's in /Users/sam/Code/app/notes.md now, or ~/Documents/plan.md.", "It's in notes.md now, or plan.md."),
        ("Set `API_BASE_URL` and/or `DEBUG_LEVEL`.", "Set API base URL and/or debug level."),
        ("Works on iOS and macOS.", "Works on iOS and macOS."),
        ("If a < b and c >= 3", "If a less than b and c at least 3."),
        ("Before\n\n---\n\nAfter", "Before.\nAfter."),
        ("| Area | Size |\n|---|---|\n| Lost Lake | 38 MB |\n| North Ridge | 52 MB |", "Lost Lake: 38 MB.\nNorth Ridge: 52 MB."),
        ("| Queue | Delay | OK |\n|---|---|---|\n| Amber | 38ms | 68% |", "Amber, Delay 38ms, OK 68%."),
        ("Run:\n\n```bash\nnpm test\n```", "Run:\nnpm test."),
        ("```swift\nlet a = 1\n\nlet b = 2\n```\n\nDone", "Swift code, 2 lines.\nDone."),
        ("Just words, nothing else.", "Just words, nothing else."),
        ("", ""),
    ])
    func readsMarkdownAloud(written: String, spoken: String) {
        #expect(SpokenText.fromMarkdown(written) == spoken)
    }

    @Test(arguments: [
        ("# Benchmark comparison\n\nThe Small model is fast.", "Benchmark comparison\n\nThe Small model is fast."),
        ("> Hi Sam — Tuesday works.\n> Please reply.", "Hi Sam — Tuesday works.\nPlease reply."),
        ("- The loader falls back.\n- Two tests.", "The loader falls back.\nTwo tests."),
        ("GitHub runs JavaScript for McDonald.", "GitHub runs JavaScript for McDonald."),
        ("Update the QueueMode enum in AppConfig.", "Update the Queue Mode enum in App Config."),
        ("The node_modules folder is *smaller*.", "The node modules folder is smaller."),
        ("<reply>\nHello.\n</reply>", "Hello."),
        ("It costs 5 * 3 dollars, or 2 - 1.", "It costs 5 * 3 dollars, or 2 - 1."),
        ("Already fine, at 6 a.m. on Sunday.", "Already fine, at 6 a.m. on Sunday."),
    ])
    func tidiesWhatARewriteLeftIn(rewrite: String, spoken: String) {
        #expect(SpokenText.tidied(rewrite) == spoken)
    }
}
