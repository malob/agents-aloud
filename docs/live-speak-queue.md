# Live Speak scheduling

Live Speak prioritizes continuity within a conversation over global message
chronology. There is one playback stream and one arrival-ordered backing
collection, with a projected order used for playback, rewrite priority, and
queue positions. It does not need separate speech engines per session.

## Session runs

The chosen auto session keeps its run while its audio is playing or it has
any queued messages. Pending and in-flight rewrites count as queued: rewrite
latency must not decide when playback changes conversations. Messages
arriving from the chosen session join its current run, rather than creating
a fixed-size batch.

After its current message ends and its queue is empty, select the session
whose oldest waiting message arrived first. Preserve arrival order within
each session. Once the handoff chooses the next session, keep that choice even
while waiting for its rewrite; a new message from the old session cannot
reclaim the run.

For arrivals `A1, B1, A2, B2`, playback is `A1, A2, B1, B2`. If `A3` arrives
before A's run is exhausted, it plays before B. If it arrives after handoff to
B, it waits until B's run ends. Preparing B in advance is not a handoff.

An empty queue does not mean the upstream agent has finished its turn. Do
not wait for a future message, add a grace period, or consult the agent's
running state. There is no run-length limit or chronological-mode setting.
A session that produces messages faster than they can be spoken may hold
the stream indefinitely; that is the accepted continuity/fairness tradeoff,
not a reason to silently drop or summarize other sessions' waiting messages.

## Rewrite priority

The next pending rewrite follows intended playback order: manual requests,
then the chosen auto session, then other sessions in run order. Rewrite
completion does not lock playback position. For example, a ready B message
still waits behind a newly arrived A message while A owns the run.

Keep preparing other sessions while the chosen session has no pending
rewrite; this can usefully overlap B's rewrite with A's audio. Never cancel a
rewrite simply to reorder work. Only explicit removal, Stop, or another
existing cancellation operation should discard an in-flight item's work.

Rewrites run one at a time, with one exception: the message that should play
next doesn't wait behind another message's rewrite. If it is still pending, it
gets a second one alongside. That covers a new A message arriving during B's
rewrite, and a click on Speak during any rewrite; both used to cost the length
of that rewrite in silence. Held messages aren't about to play, so they never
start a second one. There are never more than two: each is a separate CLI
process, and everything behind the next message has time.

A run of failed rewrites gets one notice, counted in the order they finish.
Rewrites still running when the user switches rewriters are used, but neither
reported nor counted.

Measured on 2027-01-01 with a 245-character message clicked 0.3 s into the
rewrite of a 449-character one, median of five: the click waited 3.3 s before
and 1.4 s after with Claude Sonnet, 7.0 s and 3.1 s with GPT-6 Luna. Two at
once took no longer each than one alone.

## User controls

- Manual Speak requests retain click order and take priority over queued
  auto messages. They do not interrupt current audio or cancel an in-flight
  rewrite. Speak from Here queues an ordered manual sequence, claiming any
  overlapping auto items into that sequence with their prepared/in-flight
  work intact. Already-playing or already-manual items are not duplicated;
  existing manual requests retain their earlier click order.
- A manual sequence is a temporary detour: return to the chosen auto session
  if it still has messages, otherwise choose the next oldest waiting session.
- Hold gates auto playback only. Current audio is untouched, manual requests
  can play, and rewrites continue. Release retains the full backlog and uses
  session-grouped order.
- Pause preserves the current utterance and run. Skip removes one message,
  not the entire session's run. Stop clears current playback and all waiting
  work.

## Failures

A message that fails to play is skipped, but a failure that would repeat stops
the queue instead of using it up: the network, key, quota, or voice is the
problem; two messages fail in a row; or it happens while speech is paused. The
failed message returns to the front with its rewrite intact, and the floating
chip shows the reason and how many messages are waiting.

Try Again, or clicking Speak on any message, starts playback again. New
arrivals join the queue without another attempt. Stop, or emptying the queue,
clears the state. A voice preview plays through it, so a fix can be checked.

## Maintenance

Scheduling lives in `Sources/Services/SpeechController.swift`; regression
tests live in `Tests/SessionGroupedSpeechTests.swift` and
`Tests/SpeechControllerTests.swift`. Keep the queue displayed
by the UI consistent with projected playback order, while allowing it to
change when new work arrives. Do not reintroduce the old rule that starting
a rewrite commits an item's playback position.
