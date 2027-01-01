# Changelog

Each release on GitHub shows its section from here (`script/release.sh`).

## 0.1.1

If you use 0.1.0, please update: it has the first two problems below.

**Privacy**
- Images in a conversation are no longer downloaded when you look at it. Their
  addresses could carry text from the conversation to another site.
- The Codex rewriter can no longer use tools or the accounts connected to your
  ChatGPT, such as Gmail or Drive. It never needed them.
- Message text stays out of the system log and off the disk.
- macOS no longer asks for your Documents folder because of Claude Code's
  settings.

**Faster speech**
- New replies are noticed at once, and a message you click doesn’t wait for
  another one to be rewritten.
- With Claude Sonnet, now the recommended rewriter, most messages are ready in
  one to two seconds.
- Long messages are rewritten in parts, two to three times faster, and none is
  too long any more.

**New**
- See and change the rewriter’s instructions in Settings → Rewriter.
- Without a rewriter, symbols, web addresses and code are left out instead of
  being read character by character.
- GPT-6.1 Terra is available for the Codex rewriter.
- New users start at 200 words per minute instead of 400. If you never changed
  the speed, you’ll notice: set your own in Settings → Speech.

**Fixed**
- Live Speak stays on when a session disappears from the sidebar and comes back.
- Pausing near the end of a message, or playing a voice sample, no longer loses
  your place.
- Messages repeated after Claude Code compacts a conversation show up once.
- `claude` and `codex` are found when the app is opened from Finder, however they
  were installed.
- Very large Codex sessions no longer slow the app down.
- Rewriter problems are explained in a notice, and given up on early.

## 0.1.0

First release.
