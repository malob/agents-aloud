# Speech rewriter optimization checkpoint

The App Server work is paused by product decision (2026-08-30). Keep the
completed exec-JSON optimization; App Server is a retained experiment, not
pending production wiring. Models, instructions and long messages were revisited
on 2027-01-01.

## Which model (2027-01-01)

Fifteen made-up messages with the instructions below. Two models that didn't
know who wrote what scored each rewrite for keeping every fact and for how it
would sound. Times are medians in seconds for short, medium (300 to 900
characters) and long (up to 2,000) messages. Costs are per 100 messages at API
prices; with a subscription they show how fast each one uses up the plan.

| Model | Short | Medium | Long | Cost | Faithful | Listening |
|---|---|---|---|---|---|---|
| Claude Sonnet 5.6 | 1.1 | 1.9 | 4.1 | $0.44 | 9.6 | 8.7 |
| Claude Haiku 5.5 | 0.9 | 1.5 | 2 to 10 | $0.03 | 9.3 | 8.1 |
| GPT-6.1 Terra, Fast | 2.4 | 3.0 | 4.1 | $0.41 | 9.3 | 8.2 |
| GPT-6.2 Sol, Fast | 2.7 | 4.5 | 6.9 | $0.46 | 9.4 | 8.7 |
| GPT-6 Luna, Fast | 2.6 | 3.8 | 6.1 | $0.05 | 9.0 | 8.0 |

- **Effort:** low. Medium was no better for any of them and slower for some.
- **Haiku** thinks for about five seconds before rewriting a technical message,
  at low and medium effort and with `CLAUDE_CODE_DISABLE_THINKING=1`. Sonnet and
  Opus don't.
- **Sol** isn't offered: slower than Terra for about the same result.

## The instructions

- Examples of code names, paths and links at the end of the instructions. They
  helped every model. Without them Luna scored 8.8 and 7.4.
- The message goes between `<reply>` tags. Claude Code adds the user's email
  address and details of the computer to every message, and without tags Haiku
  read those out in 7 of 40 long rewrites. With them, 0 of 70.
- People can replace the instructions in Settings. The sentences about the tags
  are added around whatever they write.
- The order matters more than it looks. Moving the first mention of the tags to
  the end made Haiku return nothing for a quarter of the longer messages. Rerun
  the comparison after any change, however small.

## Long messages

`MessageRewriter` splits anything over 2,500 characters between paragraphs and
rewrites up to four parts at once. In seconds:

| Message | Sonnet, whole | In parts | Luna, whole | In parts |
|---|---|---|---|---|
| 8,100 characters | 14.8 | 5.1 | 25 | 8.9 |
| 13,800 characters | 27.9 | 11.0 | not run | 18.5 |

A model can drop a whole part without a sign of it (Haiku did, once). Counting
only letters and digits, 534 good rewrites came to between 0.99 and 2.25 times
the original, and one with a dropped section to 0.38. So a part below 0.7 or
well above 2 isn't used. Code doesn't count as left out, since describing it in
a few words is right. With instructions of the user's own there is no such check, since they may
ask for a summary. Whatever isn't rewritten goes through `SpokenText`, which
drops symbols and addresses without a model. So does everything when the
rewriter is off.

## What is active

- The Codex option in Settings uses `CodexCLISpeechProcessor`. It starts a new
  `codex exec --json` process for each eligible message; there is no persistent
  Codex process in the shipping path.
- New preferences default to GPT-6 Luna, low reasoning, low verbosity, and
  Standard service tier. Preferences for models that are gone (Spark, GPT-5.5,
  GPT-5.6 Luna and Terra) migrate to the default and the migration is persisted.
- The 2026-12-31 comparison behind that default ran both models over the eight
  fixtures twice at the shipping settings. GPT-6 Luna completed 16 of 16 at a
  4.5 s median. GPT-5.6 Luna completed 13; three calls hit the 60 s timeout and
  three more came within a few seconds of it, and it stalled the same way in
  Fast mode. The lexical checks flagged GPT-6 Luna slightly more often, but on
  reading, the flagged passages kept their facts and differed in phrasing.
  Rerun it with `CodexCLISpeechEvalTests/emitModelComparison`.
- A failed rewrite is reported: the source text is spoken, tidied, and a
  floating notice gives the reason, once per run of failures. A part that isn't
  used because of its length is only logged.
- Fast mode is a persisted, explicit opt-in in Settings > Rewriter. It sends
  `--service-tier fast`; Standard omits it. Recheck the current
  provider's availability and credit rate before changing the UI's cost copy.
- The shared speech rubric remains a prompt argument; source text arrives on
  stdin. It preserves voice, quotes, code semantics and ordered steps while
  removing speech-hostile Markdown, paths and URL spelling. The rubric also
  serves the Claude rewriter, so edits require cross-backend consideration.
- `CodexExecJSONStream` incrementally parses fragmented JSONL, selects the
  latest completed agent message, and releases it only on successful
  `turn.completed`. A complete agent item by itself is not sufficient: the
  turn can still fail. These events are documented in
  [Codex non-interactive mode](https://learn.chatgpt.com/docs/non-interactive-mode).
- The rewriter has no working tools: the features that run commands, read
  files, start sub-agents, run hooks, or reach connected accounts are disabled
  by name (checked against codex-cli 0.180.0 on 2026-12-31 by pointing it at a
  local fake provider and listing what it offered). Startup didn't get slower:
  the median of six runs to the first request went from about 340 ms to 300 ms.
- A background reaper owns the remaining process lifetime. Cancellation,
  timeout, malformed output, and failed turns all speak the source text. The
  shipping path writes no message text to disk: `--output-last-message` is left
  to the benchmark's output-file mode, because a quit or crash mid-rewrite left
  that file behind.
- Children stop when the app goes away, including in a crash (`OrphanGuard`).
  Measured without it, both CLIs ran on until the model answered.
- TTS starts only after a complete rewrite. JSON transport does not mean
  progressive TTS.

- A rewrite that isn't going to arrive is given up early, because the source
  text can always be spoken instead. Measured with no connection, both CLIs
  were still retrying after 62 seconds, for every message. Now:
  - Claude gets one retry (`CLAUDE_CODE_MAX_RETRIES=1`) and fails in about 1 s.
  - Codex has no such setting, so its `error` events decide: waiting for the
    network or an error status from the service ends the rewrite at the first
    one, a dropped stream at the second. Both fail in about 3.4 s, most of it
    Codex's own retries before it reports anything. Matching is on the message
    text of codex-cli 0.180.0; if that changes, the second event still ends it.
  - Everything else is caught by `RewriterCLI.timeLimit`, 10 s plus 6 s per
    1,000 characters. It follows length because a flat limit short enough to
    help would fail every long message:

    | Input | GPT-6 Luna, low | Claude Sonnet, medium | Limit |
    |---:|---:|---:|---:|
    | about 250 characters | 2.9-4.1 s | not measured | 11.5 s |
    | 2,000 | 10.2 s | 6.9 s | 22 s |
    | 4,000 | 19.0 s | 10.9 s | 34 s |
    | 7,900 | 32.5 s | 15.9 s | 57 s |

    The short row is four calls from the model comparison above; the others are
    one call each, on 2026-12-31. Efforts above medium keep a full minute.

## What is experimental

`CodexAppServerSpeechProcessor` lives in the test target, in
`Tests/AppServerExperiment`: it is compiled, tested and available to the evals,
and no part of it ships in the app. Its lifecycle is:

1. Launch a private stdio App Server and initialize it once.
2. Create a fresh ephemeral root thread for each rewrite, with the speech
   rubric as `baseInstructions` and the source as the turn input.
3. Observe agent deltas for measurements only, then return the final/null-phase
   agent message from the successful authoritative `turn/completed` items.
4. Unsubscribe the thread and reuse the process, rotating it after 20 successful
   rewrites. Do not reuse conversation history between source messages.

This uses the connection/thread/turn lifecycle in the official
[App Server documentation](https://learn.chatgpt.com/docs/app-server).
The prototype was validated against **codex-cli 0.149.1 on 2026-08-25**. Its
schema and isolation flags are version-sensitive; this is not a promise of
compatibility with every later CLI.

Isolation is intentionally stronger than the shipping exec path:

- A private temporary Codex home and empty workspace; the saved `auth.json`
  is linked, never printed or included in reports. `account/read` must confirm
  ChatGPT-account auth. The process otherwise inherits the parent environment;
  an environment allowlist/scrub remains production-hardening work.
  Do not add an API-key fallback: reusing the user's subscription is a product
  requirement for this experiment.
- Read-only sandbox, never approvals, built-in OpenAI provider, and explicit
  disabling/verification of apps, plugins, skills, hooks, MCP and tool modes.
  Unknown client actions or tool attempts fail closed; do not weaken preflight
  checks merely to get a new CLI version to run.
- `CodexLeanModelCatalog` derives a one-model catalog from the selected binary's
  `debug models --bundled` result. It preserves the model entry except for
  `tool_mode="direct"` and `apply_patch_tool_type=null`, because the bundled
  Luna metadata otherwise forces coding tool surfaces back on.
- Cancellation during initialization and during a turn, bounded TERM/KILL
  shutdown, and process reuse are covered with fake-protocol tests. Long-lived
  token refresh and CLI-update compatibility still need production-level
  qualification before UI integration.

Two additional exec modes remain as measurement seams:

- `.outputFileAfterExit`: original process-exit baseline.
- `.jsonEventsAndProcessExit`: records terminal completion and process exit
  from the same inference, then waits for exit so the next fixture does not
  overlap teardown. Production uses `.jsonEvents` instead.

`.modelInstructionsFile` is also eval-only. It replaces built-in base
instructions rather than merely appending the rubric, but does not itself
remove every other piece of the agent request. See the
[configuration reference](https://learn.chatgpt.com/docs/config-file/config-reference).

## Evidence and decision

The following synthetic-fixture reports are intentionally tracked despite
`eval-output/` being ignored for ordinary generated runs:

- [32-call transport comparison, raw inputs and outputs](../eval-output/codex-eval-transport-app-server-2026-08-25T20-50-58Z.md).
- [Independent metric/semantic review of that run](../eval-output/codex-eval-transport-app-server-2026-08-25T20-50-58Z-analysis.md).
- [Earlier instruction-file / reasoning-none experiment](../eval-output/codex-eval-instructions-none-2026-08-25T19-16-55Z.md).
  This is historical evidence from an earlier driver, not another test entry
  point in the current harness. We chose to retain low reasoning and not pursue
  none further.

The transport run used Luna / low reasoning / low verbosity / Standard,
8 fixtures times 4 backends, balanced order, one sample per cell:

| Backend | Median usable completion | Median input tokens | Reviewed semantic checks |
|---|---:|---:|---:|
| A: exec output file | 7,544 ms | not recorded | 291/292 |
| B: exec JSON, prompt rubric | 6,023 ms | 10,459.5 | 291/292 |
| C: exec JSON, replacement rubric | 6,874.5 ms | 7,284.5 | 291/292 |
| D: lean App Server, replacement rubric | 6,542 ms | 889.5 | 290/292 |

The causal win is **about half a second**, measured from terminal completion
to exit within the same call: median 486.5 ms for B and 510 ms for C. Do not
attribute the entire separate-call A-to-B difference to JSON.

Replacement instructions reduced input by about 30.5%; the lean App Server
package reduced it by 91.5% versus B. This did not establish faster completed
rewrites: D won 4/8 against C, with paired median 339 ms slower but mean 118 ms
faster. Server initialization was only 60–77 ms; that metric excludes pre-launch
catalog extraction/temp setup, while total cold time includes them.

Cold and warm D use different fixture variants. Their headline medians cannot
isolate persistence. Prompt caching and generated-token counts also differed.
One stochastic sample per cell is enough for exploration, not a reliable speed
ranking. The first App Server text delta is not comparable to exec's first
lifecycle event; neither is completion-only latency.

The original lexical matcher produced 134 flags, 129 of which were false
positives on independent review (spoken numbers/times, identifier splitting,
articles, and equivalent phrasing). It has since been hardened, so a rerun's
raw aggregate score is not directly comparable. These counts were adjudicated
by independent coding-agent reviewers, not a human rating panel, and still
conceal severity:

- A, B and D omitted the job identifier `184` from raw URL evidence.
- C and D changed `build-queue-fixtures.sh` into a regenerate-fixtures action.
  This actionable mutation blocks promoting either replacement variant. The
  shared mutation suggests prompt formulation or model variance, not proof of
  an App Server transport defect.

Keep B active. Keep C/D parked. Do not describe any backend as perfectly
faithful based on this run.

## Verification and benchmark commands

Checkpoint verification on 2026-08-30: all 185 local tests passed. The hosted
benchmarks were not rerun; their measurements remain explicitly dated above.

Unset the opt-ins for hosted speech evals and ElevenLabs live tests when running
the local verification gate:

```sh
env -u ENABLE_SPEECH_EVAL -u ELEVENLABS_API_KEY swift test
git diff --check
```

For a signed manual-test build, use `./script/build_and_run.sh`; plain
`swift build` does not stage asset catalogs or preserve the app's signing
identity. Normal tests cover default/migration/Fast settings, fragmented JSON,
early return and teardown timing, fallback/failure behavior, persistent-process
reuse, fresh threads, tool rejection, cold/active cancellation and final versus
commentary selection.

Only when intentionally resuming hosted evaluation, with the CLI installed
and the desired account already authenticated (these consume its usage):

```sh
# One call using the current shipping defaults.
ENABLE_SPEECH_EVAL=1 swift test --filter CodexCLISpeechEvalTests/smokeSingleInvocation

# Two calls through one App Server: cold, then warm.
ENABLE_SPEECH_EVAL=1 swift test --filter CodexCLISpeechEvalTests/smokePersistentAppServer

# The balanced 32-call A/B/C/D comparison described above.
ENABLE_SPEECH_EVAL=1 swift test --filter CodexCLISpeechEvalTests/emitExecJSONAndAppServerComparison

# Optional broader 12-call model/effort/verbosity sweep, not the transport gate.
ENABLE_SPEECH_EVAL=1 swift test --filter CodexCLISpeechEvalTests/emitMatrixComparisonEval
```

Run one named eval at a time, not the whole env-enabled suite: Swift Testing
can otherwise run different hosted evals concurrently and contaminate timings.
The comparison currently pins Standard; changing the Settings Fast toggle does
not change the benchmark. Reports are emitted before the final quality gate,
so a nonzero test result can still contain valid measurements and outputs.
Inspect protocol failures separately from semantic/lexical flags. The archived
32-call run passed its protocol gates but failed its zero-quality-flags gate.

## Known limits and resuming work

Nothing below is required to keep using the current optimization:

1. **If revisiting App Server:** record `codex --version`, recheck its generated
   schema (`codex app-server generate-json-schema --help`) and model catalog,
   then rerun the local lifecycle/isolation tests before hosted smoke tests.
   Preserve no-tool execution and subscription auth. Qualify refresh, exit,
   reconnection, and version mismatch behavior before moving it into `Sources`
   and wiring Settings/AppModel.
2. **If revisiting replacement instructions:** preserve exact action verbs,
   command basenames, and meaningful URL identifiers, then repeat each fixture
   at least three times with counterbalanced order. Keep the exec-JSON prompt
   backend as a control. Record call-to-turn-start overhead explicitly and
   compare cold/warm runs of the same inputs before claiming a persistence win.
3. **Deferred by choice:** progressive TTS, raw Responses API/API-key support,
   and skipping the rewrite for plain messages (see [TODO.md](../TODO.md)). No
   need to re-open these merely to finish the App Server experiment.

## Code map

- [Production processor and execution modes](../Sources/Services/CodexCLISpeechProcessor.swift)
- [Long messages, and checking each rewrite](../Sources/Services/MessageRewriter.swift)
- [Tidying without a model](../Sources/Services/SpokenText.swift)
- [Time limit, failures and logging, shared with Claude](../Sources/Services/RewriterCLI.swift)
- [Finding the CLIs](../Sources/Services/CommandSearchPath.swift)
- [JSONL parser](../Sources/Services/CodexExecJSONStream.swift)
- [Parked App Server prototype](../Tests/AppServerExperiment/CodexAppServerSpeechProcessor.swift)
- [Lean model catalog](../Tests/AppServerExperiment/CodexLeanModelCatalog.swift)
- [Shared rubric](../Sources/Models/SpeechRewriterInstructions.swift)
- [Settings persistence and processor selection](../Sources/Stores/AppModel.swift)
- [Rewriter settings UI](../Sources/Views/SettingsView.swift)
- [Fixture inputs, requirements, ordering and report generation](../Tests/CodexCLISpeechEvalTests.swift)
