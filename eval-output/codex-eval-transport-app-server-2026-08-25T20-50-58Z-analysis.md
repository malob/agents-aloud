# Codex transport/App Server benchmark — reviewed analysis

This note interprets the raw 32-call report in
`codex-eval-transport-app-server-2026-08-25T20-50-58Z.md`. The raw report is
preserved unchanged. Its lexical matcher was useful for surfacing outputs for
review, but its aggregate score is not a semantic-quality score: 129 of its 134
flags were false positives after an independent output-by-output review by
coding-agent reviewers, not a human rating panel.

## Configuration

- 8 fixtures × 4 backends, with every backend appearing twice in each order
  position.
- GPT-5.6 Luna, low reasoning, low verbosity, Standard service tier.
- Completion-only. No progressive TTS or partial-text return.
- One stochastic inference sample per backend/fixture.

| Backend | Description |
|---|---|
| A | `codex exec`, final output file read after process exit |
| B | `codex exec --json`, prompt-delivered rewrite instructions |
| C | `codex exec --json`, replacement model-instructions file |
| D | Persistent `codex app-server`, replacement `baseInstructions`, lean one-model catalog |

## What the run establishes

### Exec JSON saves about half a second

B and C record the semantic terminal event and process exit from the same
invocation. Their terminal-to-exit tails were:

| Backend | Median | Mean | Range |
|---|---:|---:|---:|
| B | 486.5 ms | 634.6 ms | 396–1,671 ms |
| C | 510 ms | 618.1 ms | 414–1,390 ms |

This is the cleanest causal result in the benchmark. Returning on a successful
JSON `turn.completed` event removes roughly 0.5 seconds from the existing
completion-only path. The larger paired A-to-B change, −886.5 ms, contains
ordinary inference variance because A and B are separate calls.

### Replacement instructions really do remove prompt material

| Backend | Median input tokens | Change from B |
|---|---:|---:|
| B | 10,459.5 | — |
| C | 7,284.5 | −30.5% |
| D | 889.5 | −91.5% |

B-to-D removed exactly 9,570 input tokens for every fixture. C-to-D removed a
median 87.8%. That constant structural reduction is strong evidence that the
normal Codex agent stack is being removed, not merely cached or hidden from
telemetry. The App Server prototype combines replacement instructions with a
lean one-model catalog and disables tool, skill, MCP, app, planning, and related
agent facilities.

The prompt reduction did not become a stable completion-time reduction in this
sample. D generated a median 10 more output tokens and 28.5 more reasoning
tokens than C, which likely consumed some or all of the prefill saving.

### Keeping App Server alive is cheap, but did not yet make inference faster

| Backend | Median candidate return | Median harness wall |
|---|---:|---:|
| A | 7,544 ms | 7,545 ms |
| B | 6,023 ms | 6,466 ms |
| C | 6,874.5 ms | 7,345.5 ms |
| D | 6,542 ms | 6,544 ms |

App Server initialization was 60–77 ms, median 66 ms. A new ephemeral thread
usually took 5–11 ms. The paired C-to-D median made D 339 ms slower; the
arithmetic mean made D 118 ms faster; D won exactly 4 of 8 fixtures. The sign
changes with the aggregation, so this run does not establish a completion-time
win for D.

The raw cold/warm medians are confounded because every cold call used fixture A
and every warm call used fixture B. Within each fixture family, warm-minus-cold
was −1,650, +1,116, +2,976, and −3,126 ms: two wins, two losses, median −267 ms.
There is no stable persistence effect above inference noise. The measured
server/thread overhead is already small enough to show that model inference is
the dominant remaining delay.

The cold initialization metric excludes pre-launch temporary setup and the
separate `codex debug models --bundled` catalog extraction, although total cold
time includes both. A follow-up benchmark should record call-to-turn-start
explicitly if the complete local cold-start tax matters.

## Independent semantic review

| Backend | Raw matcher | Reviewed semantic result | Genuine failures |
|---|---:|---:|---:|
| A | 258/292 | 291/292 | 1 |
| B | 255/292 | 291/292 | 1 |
| C | 262/292 | 291/292 | 1 |
| D | 259/292 | 290/292 | 2 |

All four backends removed full URLs, made tables listenable, preserved table
associations, negations, ordered steps, nested code logic and numbers, and the
wording of quoted/drafted passages.

The genuine failures were:

- A, B, and D omitted the identifier `184` from raw job-status URL evidence.
  C preserved it. This is a minor-to-moderate fidelity loss.
- C and D changed the action in `build-queue-fixtures.sh` from **build** to
  **regenerate**. This is a serious actionable semantic mutation.

The shared C/D mutation points at the replacement-instruction formulation (or
ordinary model variance), not App Server persistence. The fixture is valuable:
it caught a real failure that a general fluency judgment would miss.

Most matcher false positives came from digits rendered as number words, spoken
time forms, `return` versus `returns`, inserted articles, CamelCase splitting,
and one fact distributed across adjacent sentences. The matcher has been
hardened for future runs, but the raw report remains the historical output of
the original gate.

## Decision

1. Use backend B in the app now. Its JSON terminal event provides a directly
   measured ~0.5-second improvement and it had no actionable command mutation.
2. Keep D as an isolated prototype rather than the production default.
3. Strengthen replacement instructions around exact action verbs, filenames,
   commands, and identifiers embedded in URLs; then compare C and D with at
   least three samples per fixture.
4. Do not add progressive TTS yet. App Server's first text delta arrived a
   median of about 2.3 seconds before completion, so streaming remains a
   promising later optimization, but it is intentionally outside this test.

The benchmark supports App Server as a good architectural fit—tiny protocol
overhead, dramatically leaner input, explicit lifecycle events, and a reusable
authenticated process—but not yet as a demonstrated latency or fidelity win.
