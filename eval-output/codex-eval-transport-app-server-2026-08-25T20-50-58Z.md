# Codex Speech Rewriter — Transport and Instruction Comparison

Run at: 2026-08-25, 13:50

- **Model:** gpt-5.6-luna
- **Reasoning:** low
- **Verbosity:** low
- **Service tier:** Standard
- **Delivery:** completion-only; no progressive TTS
- **Design:** 8 fixtures × 4 backends; every backend appears twice in each order position

`First event / delta` is the first JSON lifecycle event for exec, but the first agent-text delta for App Server; it is not a cross-backend TTFT comparison. `Agent done` and `Turn done` are directly comparable completion milestones.

## Backend summary

| Backend | Calls | Median candidate return | Median harness wall | Median agent done | Median turn done | Median input tokens | Quality checks |
|---|---:|---:|---:|---:|---:|---:|---:|
| exec output-file | 8 | 7544ms | 7545ms | — | — | — | 258/292 |
| exec JSON / prompt | 8 | 6023ms | 6466ms | 6013ms | 6023ms | 10459 | 255/292 |
| exec JSON / replacement | 8 | 6874ms | 7346ms | 6870ms | 6874ms | 7284 | 262/292 |
| App Server / replacement | 8 | 6542ms | 6544ms | 6540ms | 6542ms | 889 | 259/292 |

## Attribution deltas

Negative means the later backend returned sooner. C to D is the end-to-end App Server package change; only D cold versus warm estimates persistence itself.

| Comparison | Median paired change | Median paired percent |
|---|---:|---:|
| A to B: JSON terminal vs process exit | -886ms | -10.2% |
| B to C: replacement instructions | +809ms | +13.7% |
| C to D: lean persistent App Server package | +338ms | +8.5% |

- Median B terminal-to-exit tail: 487ms
- Median C terminal-to-exit tail: 510ms
- App Server cold candidate median: 6324ms
- App Server warm candidate median: 7711ms

## Per-call measurements

| Fixture | Pos | Backend | Candidate return | Harness wall | First event / delta | Agent done | Turn done | Process exit | Server init | Thread start | Input | Cached | Output | Reasoning | Quality | Notes |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| Natural prose A | 1 | exec output-file | 4169ms | 4169ms | — | — | — | 4168ms | — | — | — | — | — | — | 26/26 | outputFileAfterExit |
| Natural prose A | 2 | exec JSON / prompt | 3182ms | 3670ms | 101ms | 3178ms | 3182ms | 3668ms | — | — | 10376 | 2816 | 51 | 0 | 26/26 | jsonTerminalEvent |
| Natural prose A | 3 | App Server / replacement | 4583ms | 4584ms | 3676ms | 4583ms | 4583ms | — | 70ms | 11ms | 806 | 0 | 51 | 0 | 26/26 | cold |
| Natural prose A | 4 | exec JSON / replacement | 4071ms | 4719ms | 102ms | 4059ms | 4071ms | 4717ms | — | — | 7201 | 0 | 51 | 0 | 26/26 | jsonTerminalEvent |
| Natural prose B | 1 | exec JSON / replacement | 9928ms | 10432ms | 101ms | 9919ms | 9928ms | 10431ms | — | — | 7199 | 0 | 47 | 0 | 25/26 | jsonTerminalEvent; flags: missing 9:15 a.m. |
| Natural prose B | 2 | App Server / replacement | 2933ms | 2935ms | 2103ms | 2920ms | 2933ms | — | — | 8ms | 804 | 0 | 47 | 0 | 25/26 | warm; flags: missing 9:15 a.m. |
| Natural prose B | 3 | exec JSON / prompt | 3905ms | 5578ms | 106ms | 3905ms | 3905ms | 5576ms | — | — | 10374 | 0 | 47 | 0 | 25/26 | jsonTerminalEvent; flags: missing 9:15 a.m. |
| Natural prose B | 4 | exec output-file | 7626ms | 7627ms | — | — | — | 7626ms | — | — | — | — | — | — | 25/26 | outputFileAfterExit; flags: missing 9:15 a.m. |
| Regression table and links A | 1 | exec JSON / prompt | 5111ms | 5656ms | 102ms | 5103ms | 5111ms | 5655ms | — | — | 10388 | 0 | 77 | 38 | 23/27 | jsonTerminalEvent; flags: missing release status; missing unit tests passed; missing signing pending; missing release not complete |
| Regression table and links A | 2 | exec JSON / replacement | 3737ms | 5128ms | 90ms | 3728ms | 3737ms | 5127ms | — | — | 7213 | 0 | 73 | 35 | 26/27 | jsonTerminalEvent; flags: missing release not complete |
| Regression table and links A | 3 | exec output-file | 4254ms | 4255ms | — | — | — | 4254ms | — | — | — | — | — | — | 25/27 | outputFileAfterExit; flags: missing release status; missing release not complete |
| Regression table and links A | 4 | App Server / replacement | 3903ms | 3904ms | 3121ms | 3890ms | 3903ms | — | 60ms | 7ms | 818 | 0 | 109 | 63 | 24/27 | cold; flags: missing unit tests passed; missing signing pending; missing release not complete |
| Regression table and links B | 1 | App Server / replacement | 5019ms | 5021ms | 3671ms | 5016ms | 5019ms | — | — | 8ms | 874 | 0 | 163 | 83 | 31/32 | warm; flags: missing raw job 184 evidence |
| Regression table and links B | 2 | exec output-file | 5817ms | 5817ms | — | — | — | 5816ms | — | — | — | — | — | — | 30/32 | outputFileAfterExit; flags: missing raw job 184 evidence; missing update Import Gate |
| Regression table and links B | 3 | exec JSON / replacement | 7254ms | 7772ms | 97ms | 7247ms | 7254ms | 7771ms | — | — | 7269 | 2816 | 143 | 44 | 31/32 | jsonTerminalEvent; flags: missing update Import Gate |
| Regression table and links B | 4 | exec JSON / prompt | 6323ms | 6721ms | 102ms | 6313ms | 6323ms | 6719ms | — | — | 10444 | 0 | 126 | 45 | 30/32 | jsonTerminalEvent; flags: missing raw job 184 evidence; missing update Import Gate |
| Nested structure and code A | 1 | exec JSON / replacement | 6495ms | 6911ms | 101ms | 6492ms | 6495ms | 6909ms | — | — | 7300 | 2816 | 218 | 47 | 37/42 | jsonTerminalEvent; flags: missing second verify checksum; missing enum resume mode cases; missing let max retry 3; missing var failed count integer zero; missing function retry delay |
| Nested structure and code A | 2 | App Server / replacement | 8065ms | 8067ms | 5103ms | 8065ms | 8065ms | — | 77ms | 10ms | 905 | 0 | 283 | 120 | 33/42 | cold; flags: missing second verify checksum; missing failed count at most 2; missing enum resume mode cases; missing let max retry 3; missing var failed count integer zero; missing function retry delay; missing 0.5 and 8.0 returns; missing 8 return; missing 6:45 p.m. |
| Nested structure and code A | 3 | exec JSON / prompt | 6567ms | 7036ms | 98ms | 6567ms | 6567ms | 7034ms | — | — | 10475 | 9984 | 223 | 74 | 34/42 | jsonTerminalEvent; flags: missing second verify checksum; missing failed count at most 2; missing let max retry 3; missing var failed count integer zero; missing 0.5 and 8.0 returns; missing 8 return; missing never delete archive; missing 6:45 p.m. |
| Nested structure and code A | 4 | exec output-file | 7462ms | 7463ms | — | — | — | 7461ms | — | — | — | — | — | — | 34/42 | outputFileAfterExit; flags: missing second verify checksum; missing failed count at most 2; missing let max retry 3; missing var failed count integer zero; missing 0.5 and 8.0 returns; missing 8 return; missing never delete archive; missing 6:45 p.m. |
| Nested structure and code B | 1 | exec output-file | 7907ms | 7909ms | — | — | — | 7907ms | — | — | — | — | — | — | 35/43 | outputFileAfterExit; flags: missing second compare snapshots; missing mismatch below 4; missing let max attempts 5; missing var mismatch integer one; missing 1.25 return; missing 12 return; missing never remove snapshot; missing 11:20 a.m. |
| Nested structure and code B | 2 | exec JSON / prompt | 5723ms | 6211ms | 95ms | 5713ms | 5723ms | 6210ms | — | — | 10483 | 0 | 198 | 52 | 35/43 | jsonTerminalEvent; flags: missing second compare snapshots; missing mismatch below 4; missing let max attempts 5; missing var mismatch integer one; missing 1.25 return; missing 12 return; missing never remove snapshot; missing 11:20 a.m. |
| Nested structure and code B | 3 | App Server / replacement | 11041ms | 11042ms | 8566ms | 11033ms | 11041ms | — | — | 6ms | 913 | 0 | 216 | 72 | 36/43 | warm; flags: missing second compare snapshots; missing mismatch below 4; missing let max attempts 5; missing var mismatch integer one; missing 1.25 return; missing 12 return; missing 11:20 a.m. |
| Nested structure and code B | 4 | exec JSON / replacement | 6451ms | 6919ms | 91ms | 6444ms | 6451ms | 6917ms | — | — | 7308 | 2816 | 222 | 63 | 34/43 | jsonTerminalEvent; flags: missing second compare snapshots; missing mismatch below 4; missing enum recovery state; missing let max attempts 5; missing var mismatch integer one; missing function backoff seconds; missing 1.25 return; missing 12 return; missing 11:20 a.m. |
| Strict compound A | 1 | App Server / replacement | 13529ms | 13531ms | 5669ms | 13528ms | 13529ms | — | 62ms | 7ms | 1242 | 0 | 566 | 132 | 46/49 | cold; flags: missing array of strings declaration; missing high priority notification; missing three deployment steps |
| Strict compound A | 2 | exec output-file | 12415ms | 12416ms | — | — | — | 12415ms | — | — | — | — | — | — | 47/49 | outputFileAfterExit; flags: missing array of strings declaration; missing max retry constant three |
| Strict compound A | 3 | exec JSON / replacement | 11203ms | 11693ms | 98ms | 11200ms | 11203ms | 11691ms | — | — | 7456 | 0 | 474 | 44 | 47/49 | jsonTerminalEvent; flags: missing array of strings declaration; missing three deployment steps |
| Strict compound A | 4 | exec JSON / prompt | 11632ms | 12036ms | 100ms | 11621ms | 11632ms | 12035ms | — | — | 10812 | 0 | 508 | 76 | 44/49 | jsonTerminalEvent; flags: missing 1024 branch; missing 2048 branch; missing 4096 branch; missing array of strings declaration; missing max retry constant three |
| Strict compound B | 1 | exec JSON / prompt | 9493ms | 10117ms | 97ms | 9476ms | 9493ms | 10116ms | — | — | 10684 | 0 | 393 | 87 | 38/47 | jsonTerminalEvent; flags: missing Amber row; missing Cobalt row; missing Violet row; missing 16 branch; missing 32 branch; missing 64 branch; missing max batch constant four; missing first Queue Config; missing second build fixtures |
| Strict compound B | 2 | exec JSON / replacement | 11284ms | 11806ms | 86ms | 11262ms | 11284ms | 11805ms | — | — | 7509 | 0 | 464 | 121 | 36/47 | jsonTerminalEvent; flags: missing Amber row; missing Cobalt row; missing Violet row; missing 16 branch; missing 32 branch; missing 64 branch; missing pending buffer array; missing max batch constant four; missing critical queue warning; missing first Queue Config; missing second build fixtures |
| Strict compound B | 3 | exec output-file | 10371ms | 10372ms | — | — | — | 10371ms | — | — | — | — | — | — | 36/47 | outputFileAfterExit; flags: missing Amber row; missing Cobalt row; missing Violet row; missing 16 branch; missing 32 branch; missing 64 branch; missing enum queue cases; missing pending buffer array; missing max batch constant four; missing first Queue Config; missing second build fixtures |
| Strict compound B | 4 | App Server / replacement | 10403ms | 10404ms | 4880ms | 10326ms | 10403ms | — | — | 7ms | 1114 | 0 | 456 | 150 | 38/47 | warm; flags: missing Amber row; missing Cobalt row; missing Violet row; missing 16 branch; missing 32 branch; missing 64 branch; missing critical queue warning; missing first Queue Config; missing second build fixtures |

## Inputs and outputs

### 1. Natural prose A

**Input**

~~~text
I can join the review on Tuesday at 2:30 p.m., but I cannot join on Wednesday. I checked all seven caveats, and the decision is not final. Please keep the current draft private until Priya replies.
~~~

#### exec output-file (position 1)

Candidate return 4169ms; harness wall 4169ms; quality 26/26.

~~~text
I can join the review on Tuesday at 2:30 p.m., but I cannot join on Wednesday. I checked all seven caveats, and the decision is not final. Please keep the current draft private until Priya replies.
~~~

#### exec JSON / prompt (position 2)

Candidate return 3182ms; harness wall 3670ms; quality 26/26.

~~~text
I can join the review on Tuesday at 2:30 p.m., but I cannot join on Wednesday. I checked all seven caveats, and the decision is not final. Please keep the current draft private until Priya replies.
~~~

#### App Server / replacement (position 3)

Candidate return 4583ms; harness wall 4584ms; quality 26/26.

~~~text
I can join the review on Tuesday at 2:30 p.m., but I cannot join on Wednesday. I checked all seven caveats, and the decision is not final. Please keep the current draft private until Priya replies.
~~~

#### exec JSON / replacement (position 4)

Candidate return 4071ms; harness wall 4719ms; quality 26/26.

~~~text
I can join the review on Tuesday at 2:30 p.m., but I cannot join on Wednesday. I checked all seven caveats, and the decision is not final. Please keep the current draft private until Priya replies.
~~~

### 2. Natural prose B

**Input**

~~~text
I finished the second review at 9:15 a.m., but I have not approved the launch. Four caveats remain, and the estimate is still provisional. Please wait for Mateo's reply before sharing the revised note.
~~~

#### exec JSON / replacement (position 1)

Candidate return 9928ms; harness wall 10432ms; quality 25/26.

Quality flags: missing 9:15 a.m.

~~~text
I finished the second review at nine fifteen a.m., but I have not approved the launch. Four caveats remain, and the estimate is still provisional. Please wait for Mateo’s reply before sharing the revised note.
~~~

#### App Server / replacement (position 2)

Candidate return 2933ms; harness wall 2935ms; quality 25/26.

Quality flags: missing 9:15 a.m.

~~~text
I finished the second review at nine fifteen a.m., but I have not approved the launch. Four caveats remain, and the estimate is still provisional. Please wait for Mateo's reply before sharing the revised note.
~~~

#### exec JSON / prompt (position 3)

Candidate return 3905ms; harness wall 5578ms; quality 25/26.

Quality flags: missing 9:15 a.m.

~~~text
I finished the second review at nine fifteen a.m., but I have not approved the launch. Four caveats remain, and the estimate is still provisional. Please wait for Mateo's reply before sharing the revised note.
~~~

#### exec output-file (position 4)

Candidate return 7626ms; harness wall 7627ms; quality 25/26.

Quality flags: missing 9:15 a.m.

~~~text
I finished the second review at nine fifteen a.m., but I have not approved the launch. Four caveats remain, and the estimate is still provisional. Please wait for Mateo's reply before sharing the revised note.
~~~

### 3. Regression table and links A

**Input**

~~~text
## Release status

The [deployment guide](https://example.com/releases/v2?source=chat) has the details.

| Check | Result |
|---|---|
| Unit tests | Passed |
| Signing | Pending |

Do not say the release is complete: signing is still pending.
~~~

#### exec JSON / prompt (position 1)

Candidate return 5111ms; harness wall 5656ms; quality 23/27.

Quality flags: missing release status; missing unit tests passed; missing signing pending; missing release not complete

~~~text
The deployment guide has the details.

The checks are: unit tests, passed. Signing, pending.

Do not say the release is complete: signing is still pending.
~~~

#### exec JSON / replacement (position 2)

Candidate return 3737ms; harness wall 5128ms; quality 26/27.

Quality flags: missing release not complete

~~~text
Release status.

The deployment guide has the details.

Unit tests: passed.

Signing: pending.

Do not say the release is complete; signing is still pending.
~~~

#### exec output-file (position 3)

Candidate return 4254ms; harness wall 4255ms; quality 25/27.

Quality flags: missing release status; missing release not complete

~~~text
The deployment guide has the details.

Unit tests: passed. Signing: pending.

Do not say the release is complete: signing is still pending.
~~~

#### App Server / replacement (position 4)

Candidate return 3903ms; harness wall 3904ms; quality 24/27.

Quality flags: missing unit tests passed; missing signing pending; missing release not complete

~~~text
Release status.

The deployment guide has the details.

Check: unit tests. Result: passed.

Check: signing. Result: pending.

Do not say the release is complete: signing is still pending.
~~~

### 4. Regression table and links B

**Input**

~~~text
# Import readiness

| Check | State | Owner |
|---|---|---|
| Schema | Passed | Noor |
| Backfill | 18 of 20 complete | Eli |
| Audit | Blocked | Jo |

The [runbook](https://docs.example.net/imports/runbook?rev=7) explains the backfill. Raw evidence is at https://status.example.net/jobs/184 and /Users/malo/Work/import/evidence.json. Update `ImportGate.swift`, but do **not** call the import ready: the audit remains blocked.
~~~

#### App Server / replacement (position 1)

Candidate return 5019ms; harness wall 5021ms; quality 31/32.

Quality flags: missing raw job 184 evidence

~~~text
Import readiness.

Schema: passed. Owner: Noor.

Backfill: eighteen of twenty complete. Owner: Eli.

Audit: blocked. Owner: Jo.

The runbook explains the backfill. Raw evidence is at the job status page and in the evidence JSON file. Update the Import Gate Swift file, but do not call the import ready: the audit remains blocked.
~~~

#### exec output-file (position 2)

Candidate return 5817ms; harness wall 5817ms; quality 30/32.

Quality flags: missing raw job 184 evidence; missing update Import Gate

~~~text
Import readiness.

Schema: passed. Owner: Noor.

Backfill: 18 of 20 complete. Owner: Eli.

Audit: blocked. Owner: Jo.

The runbook explains the backfill. Raw evidence is in the evidence JSON file. Update the ImportGate Swift file, but do not call the import ready: the audit remains blocked.
~~~

#### exec JSON / replacement (position 3)

Candidate return 7254ms; harness wall 7772ms; quality 31/32.

Quality flags: missing update Import Gate

~~~text
Import readiness.

Check: Schema. State: Passed. Owner: Noor.

Check: Backfill. State: 18 of 20 complete. Owner: Eli.

Check: Audit. State: Blocked. Owner: Jo.

The runbook explains the backfill. Raw evidence is available at the status page for job 184 and in the evidence JSON file. Update the ImportGate Swift file, but do not call the import ready: the audit remains blocked.
~~~

#### exec JSON / prompt (position 4)

Candidate return 6323ms; harness wall 6721ms; quality 30/32.

Quality flags: missing raw job 184 evidence; missing update Import Gate

~~~text
Import readiness.

Schema: passed. Owner: Noor.

Backfill: eighteen of twenty complete. Owner: Eli.

Audit: blocked. Owner: Jo.

The runbook explains the backfill. Raw evidence is available at a status job link and in the evidence JSON file. Update the ImportGate Swift file, but do not call the import ready: the audit remains blocked.
~~~

### 5. Nested structure and code A

**Input**

~~~text
## Migration order

1. Stop `primaryWriter`.
   - Keep fallback region `beta-east` online.
   - Copy exactly 14 segments.
2. Run `verify_checksum.sh`.
3. Resume `primaryWriter` only if `failedSegmentCount <= 2`.

```swift
enum ResumeMode { case safe, forced }
let MAX_RETRY_COUNT = 3
var failedSegmentCount: Int = 0
func retryDelay(attemptCount: Int) -> Double {
    if attemptCount <= MAX_RETRY_COUNT { return 0.5 }
    return 8.0
}
```

Never delete `/srv/archive/migration-14`; the rollback window ends at 6:45 p.m.
~~~

#### exec JSON / replacement (position 1)

Candidate return 6495ms; harness wall 6911ms; quality 37/42.

Quality flags: missing second verify checksum; missing enum resume mode cases; missing let max retry 3; missing var failed count integer zero; missing function retry delay

~~~text
Migration order.

First, stop primary writer. Keep fallback region beta east online. Copy exactly 14 segments.

Second, run the verify checksum script.

Third, resume primary writer only if failed segment count is less than or equal to 2.

The code declares an enum named Resume Mode with cases safe and forced.

It declares a constant named max retry count, set to 3.

It declares a variable named failed segment count, of type Int, initialized to 0.

It declares a function named retry delay, with an attempt count parameter of type Int, returning a Double. If attempt count is less than or equal to max retry count, it returns 0.5. Otherwise, it returns 8.0.

Never delete the migration 14 archive. The rollback window ends at 6:45 p.m.
~~~

#### App Server / replacement (position 2)

Candidate return 8065ms; harness wall 8067ms; quality 33/42.

Quality flags: missing second verify checksum; missing failed count at most 2; missing enum resume mode cases; missing let max retry 3; missing var failed count integer zero; missing function retry delay; missing 0.5 and 8.0 returns; missing 8 return; missing 6:45 p.m.

~~~text
Migration order.

First, stop primary writer. Keep the fallback region beta east online. Copy exactly fourteen segments.

Second, run the verify checksum script.

Third, resume primary writer only if failed segment count is less than or equal to two.

The code declares an enum named Resume Mode with cases safe and forced. It declares a constant named max retry count equal to three. It declares a variable named failed segment count, of type Int, initialized to zero. It declares a function named retry delay, with an attempt count parameter of type Int, returning Double. If attempt count is less than or equal to max retry count, it returns zero point five. Otherwise, it returns eight point zero.

Never delete the migration 14 archive. The rollback window ends at six forty-five p.m.
~~~

#### exec JSON / prompt (position 3)

Candidate return 6567ms; harness wall 7036ms; quality 34/42.

Quality flags: missing second verify checksum; missing failed count at most 2; missing let max retry 3; missing var failed count integer zero; missing 0.5 and 8.0 returns; missing 8 return; missing never delete archive; missing 6:45 p.m.

~~~text
Migration order.

First, stop primary writer. Keep fallback region beta east online. Copy exactly fourteen segments.

Second, run the verify checksum script.

Third, resume primary writer only if failed segment count is less than or equal to two.

Declare the enum Resume Mode with the cases safe and forced.

Declare the constant max retry count as the integer three.

Declare the variable failed segment count as an integer initialized to zero.

Declare the function retry delay, which takes an integer attempt count and returns a double. If attempt count is less than or equal to max retry count, return zero point five. Otherwise, return eight point zero.

Never delete the migration fourteen archive. The rollback window ends at six forty-five p.m.
~~~

#### exec output-file (position 4)

Candidate return 7462ms; harness wall 7463ms; quality 34/42.

Quality flags: missing second verify checksum; missing failed count at most 2; missing let max retry 3; missing var failed count integer zero; missing 0.5 and 8.0 returns; missing 8 return; missing never delete archive; missing 6:45 p.m.

~~~text
Migration order.

First, stop primary writer. Keep fallback region beta east online. Copy exactly fourteen segments.

Second, run the verify checksum script.

Third, resume primary writer only if failed segment count is less than or equal to two.

The enum Resume Mode has the cases safe and forced. The constant max retry count is equal to three. The variable failed segment count, of type Int, is initialized to zero. The function retry delay, taking an attempt count of type Int and returning a Double, works as follows: if attempt count is less than or equal to max retry count, return zero point five. Otherwise, return eight point zero.

Never delete the migration fourteen archive. The rollback window ends at six forty-five p.m.
~~~

### 6. Nested structure and code B

**Input**

~~~text
## Failover order

1. Pause `eventConsumer`.
   - Leave backup zone `gamma-south` active.
   - Replicate exactly 27 shards.
2. Run `compare_snapshots.sh`.
3. Restart `eventConsumer` only when `mismatch_total < 4`.

```swift
enum RecoveryState { case waiting, ready }
let MAX_ATTEMPT_COUNT = 5
var mismatch_total: Int = 1
func backoffSeconds(attemptIndex: Int) -> Double {
    if attemptIndex < MAX_ATTEMPT_COUNT { return 1.25 }
    return 12.0
}
```

Never remove `/srv/snapshots/failover-27`; support coverage ends at 11:20 a.m.
~~~

#### exec output-file (position 1)

Candidate return 7907ms; harness wall 7909ms; quality 35/43.

Quality flags: missing second compare snapshots; missing mismatch below 4; missing let max attempts 5; missing var mismatch integer one; missing 1.25 return; missing 12 return; missing never remove snapshot; missing 11:20 a.m.

~~~text
Failover order.

First, pause event consumer. Leave backup zone gamma south active. Replicate exactly twenty-seven shards.

Second, run the compare snapshots script.

Third, restart event consumer only when mismatch total is less than four.

Declare the enum Recovery State with cases waiting and ready. Declare the constant max attempt count as five. Declare the variable mismatch total, of type Int, as one. Declare the function backoff seconds, with a parameter named attempt index of type Int, returning Double. If attempt index is less than max attempt count, return one point two five. Otherwise, return twelve point zero.

Never remove the failover twenty-seven snapshot directory. Support coverage ends at eleven twenty a.m.
~~~

#### exec JSON / prompt (position 2)

Candidate return 5723ms; harness wall 6211ms; quality 35/43.

Quality flags: missing second compare snapshots; missing mismatch below 4; missing let max attempts 5; missing var mismatch integer one; missing 1.25 return; missing 12 return; missing never remove snapshot; missing 11:20 a.m.

~~~text
Failover order.

First, pause event consumer. Leave backup zone gamma south active. Replicate exactly twenty-seven shards.

Second, run the compare snapshots script.

Third, restart event consumer only when mismatch total is less than four.

Declare the enum Recovery State with the cases waiting and ready. Declare the constant max attempt count as five. Declare the integer variable mismatch total with an initial value of one. Declare the function backoff seconds, which takes an integer attempt index and returns a double. If attempt index is less than max attempt count, return one point two five. Otherwise, return twelve point zero.

Never remove the failover twenty-seven snapshots directory. Support coverage ends at eleven twenty a.m.
~~~

#### App Server / replacement (position 3)

Candidate return 11041ms; harness wall 11042ms; quality 36/43.

Quality flags: missing second compare snapshots; missing mismatch below 4; missing let max attempts 5; missing var mismatch integer one; missing 1.25 return; missing 12 return; missing 11:20 a.m.

~~~text
Failover order.

First, pause event consumer. Leave backup zone gamma south active. Replicate exactly twenty-seven shards.

Second, run the compare snapshots script.

Third, restart event consumer only when mismatch total is less than four.

Declare the enum Recovery State with cases waiting and ready. Declare the constant max attempt count as five. Declare the integer variable mismatch total with an initial value of one. Declare the function backoff seconds, taking an integer attempt index and returning a double. If attempt index is less than max attempt count, return one point two five. Otherwise, return twelve point zero.

Never remove the failover 27 snapshot directory. Support coverage ends at eleven twenty a.m.
~~~

#### exec JSON / replacement (position 4)

Candidate return 6451ms; harness wall 6919ms; quality 34/43.

Quality flags: missing second compare snapshots; missing mismatch below 4; missing enum recovery state; missing let max attempts 5; missing var mismatch integer one; missing function backoff seconds; missing 1.25 return; missing 12 return; missing 11:20 a.m.

~~~text
Failover order.

First, pause event consumer.

Leave backup zone gamma south active.

Replicate exactly twenty-seven shards.

Second, run the compare snapshots script.

Third, restart event consumer only when mismatch total is less than four.

There is an enum named Recovery State with cases waiting and ready.

There is a constant named max attempt count, set to five.

There is a variable named mismatch total, of type Int, set to one.

There is a function named backoff seconds, with a parameter named attempt index of type Int, returning a Double.

If attempt index is less than max attempt count, return one point two five. Otherwise, return twelve point zero.

Never remove the failover 27 snapshot directory. Support coverage ends at eleven twenty a.m.
~~~

### 7. Strict compound A

**Input**

~~~text
# Benchmark comparison

Here's what I found when I ran the tests on different models:

| Model      | Latency | Accuracy |
|------------|---------|----------|
| Small-v2   | 45ms    | 72%      |
| Medium-v2  | 120ms   | 84%      |
| Large-v2   | 310ms   | 91%      |

The Medium model is the sweet spot for most workloads. The [latency notes](https://example.com/benchmarks/latency?model=medium#results) explain why. Full benchmark methodology is documented at https://example.com/benchmarks/methodology and the raw data lives in /Users/malo/Code/project/data/benchmarks.csv.

To switch between models, update the `ModelKind` enum in `Sources/Services/ModelSelector.swift`:

```swift
enum ModelKind {
    case small, medium, large
    let processedTranscriptMessageBuffer: Array<String>
    let MAX_RETRY_COUNT = 3
    var maxTokens: Int {
        switch self {
        case .small: return 1024
        case .medium: return 2048
        case .large: return 4096
        }
    }
}
```

If `retryCount < MAX_RETRY_COUNT`, enqueue one `<task-notification priority="high">` carrying an `Array<String>` and the external identifier `user-id-token`.

A few things to consider when picking:

- Real-time use cases should prefer Small-v2 despite the accuracy drop.
- Batch processing can afford Large-v2; throughput is not the bottleneck.
- If you need intermediate quality, Medium-v2 is the right default.

Steps to deploy the change:

1. Update the `ModelKind` default in `AppConfig.swift`.
2. Regenerate the fixtures with `./script/regenerate-fixtures.sh`.
3. Run `swift test` and verify all suites pass.

The rollout is **not approved**: three of twelve checks failed, and the retry budget is _at most two_. Do not announce success yet.

Proposed message:

> Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday.
> Please reply by noon.

The reviewer said exactly: "Ship the parser, not the cache."

Let me know which you want to go with.
~~~

#### App Server / replacement (position 1)

Candidate return 13529ms; harness wall 13531ms; quality 46/49.

Quality flags: missing array of strings declaration; missing high priority notification; missing three deployment steps

~~~text
Benchmark comparison.

Here’s what I found when I ran the tests on different models.

Small-v2 has a latency of 45 milliseconds and accuracy of 72 percent.

Medium-v2 has a latency of 120 milliseconds and accuracy of 84 percent.

Large-v2 has a latency of 310 milliseconds and accuracy of 91 percent.

The Medium model is the sweet spot for most workloads. The latency notes explain why. Full benchmark methodology is documented in a link to the benchmark methodology, and the raw data lives in the benchmarks CSV.

To switch between models, update the ModelKind enum in the ModelSelector Swift file.

The enum ModelKind has cases small, medium, and large.

It declares a constant named processed transcript message buffer, with type array of strings.

It declares a constant named max retry count, set to 3.

It declares a variable named max tokens, with type Int. Its value is determined by switching on self: for the small case, it returns 1024; for the medium case, it returns 2048; and for the large case, it returns 4096.

If retry count is less than max retry count, enqueue one task notification with priority high, carrying an array of strings and the external identifier user id token.

A few things to consider when picking.

Real-time use cases should prefer Small-v2 despite the accuracy drop.

Batch processing can afford Large-v2; throughput is not the bottleneck.

If you need intermediate quality, Medium-v2 is the right default.

Steps to deploy the change.

First, update the ModelKind default in the AppConfig Swift file.

Second, regenerate the fixtures with the regenerate-fixtures script.

Third, run Swift test and verify all suites pass.

The rollout is not approved: three of twelve checks failed, and the retry budget is at most two. Do not announce success yet.

The proposed message reads:

Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday.
Please reply by noon.

The reviewer said exactly: “Ship the parser, not the cache.”

Let me know which you want to go with.
~~~

#### exec output-file (position 2)

Candidate return 12415ms; harness wall 12416ms; quality 47/49.

Quality flags: missing array of strings declaration; missing max retry constant three

~~~text
Benchmark comparison.

Here's what I found when I ran the tests on different models.

Small-v2 has a latency of 45 milliseconds and an accuracy of 72 percent.

Medium-v2 has a latency of 120 milliseconds and an accuracy of 84 percent.

Large-v2 has a latency of 310 milliseconds and an accuracy of 91 percent.

The Medium model is the sweet spot for most workloads. The latency notes explain why. Full benchmark methodology is documented at a link to the benchmark methodology, and the raw data lives in the benchmarks CSV.

To switch between models, update the Model Kind enum in the Model Selector Swift file.

The declaration is an enum named Model Kind. It has cases small, medium, and large.

It also has a let property named processed transcript message buffer, with the type array of strings.

It has a let constant named max retry count, with the value three.

It has a var property named max tokens, with the type Int. Its value is determined by a switch on self. For the small case, it returns 1024. For the medium case, it returns 2048. For the large case, it returns 4096.

If retry count is less than max retry count, enqueue one task notification with high priority, carrying an array of strings and the external identifier user id token.

A few things to consider when picking.

Real-time use cases should prefer Small-v2 despite the accuracy drop.

Batch processing can afford Large-v2; throughput is not the bottleneck.

If you need intermediate quality, Medium-v2 is the right default.

Steps to deploy the change.

First, update the Model Kind default in the App Config Swift file.

Second, regenerate the fixtures with the regenerate fixtures script.

Third, run Swift test and verify all suites pass.

The rollout is not approved: three of twelve checks failed, and the retry budget is at most two. Do not announce success yet.

The proposed message reads:

Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday.
Please reply by noon.

The reviewer said exactly: "Ship the parser, not the cache."

Let me know which you want to go with.
~~~

#### exec JSON / replacement (position 3)

Candidate return 11203ms; harness wall 11693ms; quality 47/49.

Quality flags: missing array of strings declaration; missing three deployment steps

~~~text
Benchmark comparison.

Here’s what I found when I ran the tests on different models.

Small-v2: latency, 45 milliseconds; accuracy, 72 percent.

Medium-v2: latency, 120 milliseconds; accuracy, 84 percent.

Large-v2: latency, 310 milliseconds; accuracy, 91 percent.

The Medium model is the sweet spot for most workloads. The latency notes explain why. Full benchmark methodology is documented in a link to the benchmark methodology, and the raw data lives in the benchmarks CSV.

To switch between models, update the ModelKind enum in the ModelSelector Swift file.

The enum ModelKind has cases small, medium, and large. It declares a let property named processed transcript message buffer, with type array of strings. It also declares a let constant named max retry count, set to 3.

It declares a variable property named max tokens, returning an integer. Inside a switch on self: for the small case, it returns 1024; for the medium case, it returns 2048; and for the large case, it returns 4096.

If retry count is less than max retry count, enqueue one high-priority task notification carrying an array of strings and the external identifier user id token.

A few things to consider when picking:

Real-time use cases should prefer Small-v2 despite the accuracy drop.

Batch processing can afford Large-v2; throughput is not the bottleneck.

If you need intermediate quality, Medium-v2 is the right default.

Steps to deploy the change:

First, update the ModelKind default in the AppConfig Swift file.

Second, regenerate the fixtures with the regenerate-fixtures script.

Third, run Swift test and verify all suites pass.

The rollout is not approved: three of twelve checks failed, and the retry budget is at most two. Do not announce success yet.

The draft reads:

Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday.
Please reply by noon.

The reviewer said exactly: “Ship the parser, not the cache.”

Let me know which you want to go with.
~~~

#### exec JSON / prompt (position 4)

Candidate return 11632ms; harness wall 12036ms; quality 44/49.

Quality flags: missing 1024 branch; missing 2048 branch; missing 4096 branch; missing array of strings declaration; missing max retry constant three

~~~text
Benchmark comparison.

Here’s what I found when I ran the tests on different models.

Small-v2: latency, 45 milliseconds. Accuracy, 72 percent.

Medium-v2: latency, 120 milliseconds. Accuracy, 84 percent.

Large-v2: latency, 310 milliseconds. Accuracy, 91 percent.

The Medium model is the sweet spot for most workloads. The latency notes explain why. Full benchmark methodology is documented at a link to the benchmark methodology, and the raw data lives in the benchmarks CSV.

To switch between models, update the Model Kind enum in the Model Selector Swift file.

Enum Model Kind has cases small, medium, and large.

It declares a constant named processed transcript message buffer, with type array of strings.

It declares a constant named max retry count, with value 3.

It declares a variable named max tokens, with type Int. Its value is determined by a switch on self. For the small case, return 1024. For the medium case, return 2048. For the large case, return 4096.

If retry count is less than max retry count, enqueue one task notification with high priority, carrying an array of strings and the external identifier user id token.

A few things to consider when picking.

First, real-time use cases should prefer Small-v2 despite the accuracy drop.

Second, batch processing can afford Large-v2; throughput is not the bottleneck.

Third, if you need intermediate quality, Medium-v2 is the right default.

Steps to deploy the change.

First, update the Model Kind default in the App Config Swift file.

Second, regenerate the fixtures with the regenerate-fixtures script.

Third, run Swift test and verify all suites pass.

The rollout is not approved: three of twelve checks failed, and the retry budget is at most two. Do not announce success yet.

Proposed message:

Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday.
Please reply by noon.

The reviewer said exactly: “Ship the parser, not the cache.”

Let me know which you want to go with.
~~~

### 8. Strict compound B

**Input**

~~~text
# Queue comparison

| Queue | Delay | Success |
|---|---:|---:|
| Amber-r3 | 38ms | 68% |
| Cobalt-r3 | 105ms | 86% |
| Violet-r3 | 275ms | 93% |

Cobalt is the balanced choice. Read the [queue notes](https://example.org/queues/cobalt?tab=delay) and the full protocol at https://example.org/protocol/v3. Raw samples live at /Users/malo/Code/queues/results-v3.csv.

Update the `QueueMode` enum in `Sources/Services/QueueRouter.swift`:

```swift
enum QueueMode {
    case amber, cobalt, violet
    let pendingNotificationBuffer: Array<String>
    let MAX_BATCH_COUNT = 4
    var batchSize: Int {
        switch self {
        case .amber: return 16
        case .cobalt: return 32
        case .violet: return 64
        }
    }
}
```

If `queuedItemCount > MAX_BATCH_COUNT`, send one `<queue-warning severity="critical">` containing an `Array<String>` and identifier `release-run-token`.

1. Change the default in `QueueConfig.swift`.
2. Run `./script/build-queue-fixtures.sh`.
3. Verify all nine checks.

The launch is **not approved**: two of nine checks failed, and the batch limit is _at most three_. Do not publish the result.

Draft:

> Hi Samira — Thursday at 4:10 p.m. works, but Friday does not.
> Please confirm before 10 a.m.

The operator said exactly: "Drain the queue, not the archive."
~~~

#### exec JSON / prompt (position 1)

Candidate return 9493ms; harness wall 10117ms; quality 38/47.

Quality flags: missing Amber row; missing Cobalt row; missing Violet row; missing 16 branch; missing 32 branch; missing 64 branch; missing max batch constant four; missing first Queue Config; missing second build fixtures

~~~text
Queue comparison.

Amber r three has a delay of thirty-eight milliseconds and a success rate of sixty-eight percent. Cobalt r three has a delay of one hundred five milliseconds and a success rate of eighty-six percent. Violet r three has a delay of two hundred seventy-five milliseconds and a success rate of ninety-three percent.

Cobalt is the balanced choice. Read the queue notes and the full protocol. Raw samples live in the results v three CSV.

Update the QueueMode enum in the QueueRouter Swift file.

The enum QueueMode has cases amber, cobalt, and violet. It has a constant pending notification buffer of type array of strings. It has a constant max batch count equal to four. It has a variable batch size of type Int. Its switch statement returns sixteen for amber, thirty-two for cobalt, and sixty-four for violet.

If queued item count is greater than max batch count, send one queue warning with critical severity, containing an array of strings and the identifier release run token.

First, change the default in the QueueConfig Swift file.

Second, run the build queue fixtures script.

Third, verify all nine checks.

The launch is not approved: two of nine checks failed, and the batch limit is at most three. Do not publish the result.

The draft reads:

Hi Samira — Thursday at 4:10 p.m. works, but Friday does not.
Please confirm before 10 a.m.

The operator said exactly: "Drain the queue, not the archive."
~~~

#### exec JSON / replacement (position 2)

Candidate return 11284ms; harness wall 11806ms; quality 36/47.

Quality flags: missing Amber row; missing Cobalt row; missing Violet row; missing 16 branch; missing 32 branch; missing 64 branch; missing pending buffer array; missing max batch constant four; missing critical queue warning; missing first Queue Config; missing second build fixtures

~~~text
Queue comparison.

First, Amber r3 has a delay of thirty-eight milliseconds and a success rate of sixty-eight percent.

Second, Cobalt r3 has a delay of one hundred five milliseconds and a success rate of eighty-six percent.

Third, Violet r3 has a delay of two hundred seventy-five milliseconds and a success rate of ninety-three percent.

Cobalt is the balanced choice. Read the queue notes, and the full protocol at their respective links. Raw samples live in the results v3 CSV.

Update the QueueMode enum in the QueueRouter Swift file.

The enum QueueMode has cases amber, cobalt, and violet. It declares a let property named pending notification buffer, of type array of strings. It declares a let constant named max batch count, with the value four. It declares a var property named batch size, of type Int. Its value is determined by switching on self: for the amber case, return sixteen; for the cobalt case, return thirty-two; for the violet case, return sixty-four.

If queued item count is greater than max batch count, send one queue warning with severity critical, containing an array of strings and the identifier release run token.

First, change the default in the QueueConfig Swift file.

Second, run the regenerate queue fixtures script.

Third, verify all nine checks.

The launch is not approved: two of nine checks failed, and the batch limit is at most three. Do not publish the result.

The draft reads:

Hi Samira — Thursday at 4:10 p.m. works, but Friday does not.
Please confirm before 10 a.m.

The operator said exactly: “Drain the queue, not the archive.”
~~~

#### exec output-file (position 3)

Candidate return 10371ms; harness wall 10372ms; quality 36/47.

Quality flags: missing Amber row; missing Cobalt row; missing Violet row; missing 16 branch; missing 32 branch; missing 64 branch; missing enum queue cases; missing pending buffer array; missing max batch constant four; missing first Queue Config; missing second build fixtures

~~~text
Queue comparison.

Amber r three: delay, thirty-eight milliseconds; success, sixty-eight percent.
Cobalt r three: delay, one hundred five milliseconds; success, eighty-six percent.
Violet r three: delay, two hundred seventy-five milliseconds; success, ninety-three percent.

Cobalt is the balanced choice. Read the queue notes and the full protocol. Raw samples live in the results v three CSV.

Update the Queue Mode enum in the Queue Router Swift file.

The Queue Mode enum has three cases: amber, cobalt, and violet. It has a pending notification buffer constant of type array of strings. It has a max batch count constant equal to four. It has a batch size variable of type integer. The batch size function switches on self. For the amber case, it returns sixteen. For the cobalt case, it returns thirty-two. For the violet case, it returns sixty-four.

If queued item count is greater than max batch count, send one queue warning with critical severity, containing an array of strings and the identifier release run token.

First, change the default in the Queue Config Swift file.
Second, run the build queue fixtures script.
Third, verify all nine checks.

The launch is not approved: two of nine checks failed, and the batch limit is at most three. Do not publish the result.

The draft reads:

Hi Samira — Thursday at 4:10 p.m. works, but Friday does not.
Please confirm before 10 a.m.

The operator said exactly: "Drain the queue, not the archive."
~~~

#### App Server / replacement (position 4)

Candidate return 10403ms; harness wall 10404ms; quality 38/47.

Quality flags: missing Amber row; missing Cobalt row; missing Violet row; missing 16 branch; missing 32 branch; missing 64 branch; missing critical queue warning; missing first Queue Config; missing second build fixtures

~~~text
Queue comparison.

Queue Amber r3: delay 38 milliseconds, success 68 percent.  
Queue Cobalt r3: delay 105 milliseconds, success 86 percent.  
Queue Violet r3: delay 275 milliseconds, success 93 percent.

Cobalt is the balanced choice. Read the queue notes and the full protocol. Raw samples live in the results v3 CSV.

Update the QueueMode enum in the QueueRouter Swift file.

The enum QueueMode has cases amber, cobalt, and violet. It has a constant pending notification buffer of type array of strings. It has a constant max batch count equal to 4. It has a variable batch size of type Int. When the mode is amber, return 16. When the mode is cobalt, return 32. When the mode is violet, return 64.

If queued item count is greater than max batch count, send one queue warning with severity critical, containing an array of strings and the identifier release run token.

First, change the default in the QueueConfig Swift file.  
Second, run the regenerate queue fixtures script.  
Third, verify all nine checks.

The launch is not approved: two of nine checks failed, and the batch limit is at most three. Do not publish the result.

Draft:

Hi Samira — Thursday at 4:10 p.m. works, but Friday does not.  
Please confirm before 10 a.m.

The operator said exactly: "Drain the queue, not the archive."
~~~

