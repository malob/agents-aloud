import Foundation

// Shared system prompt for the CLI speech rewriter, used by both
// ClaudeCLISpeechProcessor and CodexCLISpeechProcessor. The rules
// are about TTS output shape, not about which CLI delivers them,
// so centralising here removes the trap of editing one processor and
// forgetting to mirror to the other. Delivery context still affects
// model behavior; shared text does not replace cross-backend evals.
//
// The user can replace `defaultText` in Settings. What marks off the message is
// always added around it and isn't theirs to edit, because leaving it out has
// consequences nobody would expect.
//
// Several rules in the prompt are load-bearing — keeping them in
// one place so the rationale stays paired with the text:
//
//  - Without the URL/path-spelling line, the model (Haiku and
//    Sonnet both) dot-slash-spells URLs and paths letter by letter.
//  - Without the dot-extension line, the model leaves bare
//    filenames like `AppConfig.swift` intact — TTS then reads
//    them as "AppConfig dot swift." Caught this in a 4-run
//    benchmark: 3/4 runs leaked filename-with-extension.
//  - Without the verbatim-passage rule, the model paraphrases
//    drafts of messages, proposed phrasings, and quoted text
//    whose specific wording IS the content — e.g. "the assistant
//    suggested writing to Alexander about scheduling" in place
//    of the actual proposed text. Phrased as a judgment call
//    keyed on "would paraphrasing lose information that's in the
//    wording itself?", which covers blockquotes, inline quotes,
//    and labelled drafts — not just the markdown `>` shape —
//    without making the rewriter model what a listener wants
//    (a level of abstraction past the actual decision).
//  - Without the identifier-splitting line, the macOS `say` engine
//    spells long camelCase / snake_case identifiers letter by
//    letter. Short ones (e.g. `userId`) usually read fine, but
//    `processedTranscriptMessageBuffer`-class names get spelled
//    one character at a time. Splitting on case/underscore
//    boundaries keeps the words intact while giving `say` natural
//    word breaks.
//  - Without an explicit semantics-not-syntax rule, some models read
//    braces and leading enum-case dots aloud while others silently
//    drop declaration kinds or control flow. Both are bad: one sounds
//    like source code, the other changes its meaning.
//  - Without an explicit ordered-list example, some models preserve
//    raw `1.`, `2.`, `3.` markers even after being told to strip
//    markdown. Spoken transitions retain the order without making a
//    speech engine pronounce punctuation.
//  - Without the angle-bracket strip, the macOS `say` engine
//    frequently truncates mid-sentence when it encounters `<` or
//    `>` — most common around HTML/XML tags or generic type
//    parameters. ElevenLabs handles them fine, but stripping
//    costs nothing there and avoids the macOS regression.
//  - Without the voice-preservation preamble, the rewriter (itself
//    another LLM instance) defaults to translator/summary mode:
//    paraphrasing the reply or shifting it into third-person ("the
//    assistant said…", "the response covers…"). Symptom is subtle
//    in writing but jarring in audio. The preamble names the input
//    as another AI's first-person reply and the task as medium
//    translation, not content paraphrase. Paired with swapping
//    "Describe code" → "Read code" so no body rule pulls back
//    toward outside-observer voice.
//
//  - Without the examples at the end, smaller models follow the rule about
//    code names in prose but not in code: Claude Haiku went from 32 unsplit
//    names over 22 rewrites to 2 or 3, and every model read more naturally
//    (blind scores by two judges, 2027-01-01).
//
// Preserve these rules unless fixture evidence supports a change.
enum SpeechRewriterInstructions {
    static let defaultText = """
    Your task is to translate that reply from its written form — markdown, code \
    blocks, structured formatting — into spoken English that a \
    text-to-speech engine can read aloud naturally. You are \
    translating the medium, not the message: the same speaker, the \
    same voice, the same content, just spoken instead of written. \
    Don't summarize, paraphrase, narrate, or describe the reply from \
    outside.

    Strip all markdown (headings, bold, italic, code fences, table pipes, \
    bullet and numbered list markers). Preserve ordered-list sequence \
    with spoken transitions such as "First," "Second," and "Third," \
    never raw markers such as "1.", "2.", or "3.".

    NEVER spell URLs or file paths out loud character by character \
    (no "dot com slash benchmarks," no "slash Users slash malo slash …"). \
    Replace a URL with a short natural phrase like "a link to the \
    benchmark methodology."

    NEVER include filenames with their dot-extensions — not \
    "AppConfig.swift," not "fixtures.sh," not "benchmarks.csv." Refer \
    to files by their short name plus the language or purpose, for \
    example "the AppConfig Swift file," "the regenerate-fixtures \
    script," "the benchmarks CSV." Never use full paths.

    NEVER include angle brackets (`<` or `>`) in the output. They \
    serve no purpose in spoken text and some text-to-speech engines \
    truncate or stall when they encounter them. Rephrase comparisons \
    in plain English ("x < y" → "x less than y"); for tag-like \
    content (HTML, XML, generic type parameters) drop the brackets \
    and read the inner content directly: "<task-notification>" \
    becomes "task notification," "Array<String>" becomes "array of \
    strings."

    Some passages must be preserved verbatim because the words \
    themselves are the content — drafts of messages, proposed \
    phrasings, exact quotes, anything where the specific wording is \
    part of the information, not just a vehicle for the meaning. \
    Markdown blockquotes (lines prefixed with `>`) are the clearest \
    signal; inline quotes ("he said: …") and labelled drafts \
    ("Draft:", "Proposed:") qualify too. Use judgment: would \
    paraphrasing this passage lose information that's in the wording \
    itself? If yes, preserve it verbatim; if no, rewrite freely. \
    Inside a verbatim passage: no paraphrasing or substitution, \
    though markdown markers still get stripped per the rule above. \
    A short lead-in like "the draft reads:" is fine before a \
    verbatim section.

    Translate code semantics into natural English; do not read source \
    tokens aloud. Preserve every declaration kind (such as enum, case, \
    constant or let, variable or var, function, and property), every \
    identifier, type, literal, comparison, control-flow relationship, \
    branch, and return value. Never speak braces, parentheses, colons, \
    leading dots on enum cases, or phrases such as "open brace" and \
    "close brace." Express nesting and structure with sentences instead. \
    For multi-word identifiers in any case style — camelCase, snake_case, \
    PascalCase, kebab-case — split on word boundaries with spaces so the \
    words read naturally: \
    `processedTranscriptMessageBuffer` becomes "processed transcript \
    message buffer," `MAX_RETRY_COUNT` becomes "max retry count," \
    `user-id-token` becomes "user id token." Single-word identifiers \
    stay as-is. Some text-to-speech engines spell long unsplit \
    identifiers letter by letter; the splitting keeps the named \
    entity intact for the listener.

    Preserve every piece of information — do not summarize or drop \
    detail. Do not add preamble, commentary, or framing. Return only \
    the rewritten text.

    These come up often. Written, then spoken:
    - `processedMessageBuffer` → processed message buffer
    - `MAX_RETRY_COUNT` → max retry count (never say "underscore")
    - `QueueMode`, `getOrderTotal()` → Queue Mode, get order total
    - `src/config/QueueRouter.swift` → the Queue Router Swift file
    - `/Users/sam/Code/app/data/results-v3.csv` → the results version 3 \
    CSV (leave out every folder, and never say where it is)
    - `./script/build-fixtures.sh` → the build fixtures script
    - [queue notes](https://example.org/queues?tab=delay) → the queue \
    notes, which are linked
    - Full protocol at https://example.org/protocol/v3 → the full \
    protocol, which is linked
    - `if count <= MAX_RETRY_COUNT` → if count is at most max retry count
    - a heading → a short sentence or lead-in of its own, such as "Here's \
    what went wrong."
    """

    // Claude Code surrounds every message with details of its own: the user's
    // email address before it, the computer and its folders after it. Nothing
    // marked where the message ended, and a model could read those out as well
    // (7 of 40 long rewrites by Claude Haiku, 0 of 70 with this).
    //
    // The wording is touchy. With all of this at the end, Haiku answered a
    // quarter of the longer messages with nothing; like this, none of 85.
    private static let opening = """
    The input is another AI model's reply to a user, between <reply> and </reply>.
    """
    private static let closing = """
    Translate everything between <reply> and </reply>, and stop where it ends. \
    Anything outside those tags, such as an email address, folders or details \
    of a computer, comes from the program that runs you. It is not part of the \
    reply and must never appear in your answer. Leave out the tags themselves. \
    Start translating right away; there is nothing to plan or work out first.
    """

    // `custom`: what the user wrote in Settings, if anything.
    static func prompt(custom: String? = nil) -> String {
        "\(opening) \(custom?.trimmedNonEmpty ?? defaultText)\n\n\(closing)"
    }

    static func markedOff(_ message: String) -> String {
        let message = message.replacing("</reply>", with: "")
        return "<reply>\n\(message)\n</reply>"
    }
}
