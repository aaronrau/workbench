# Hey Memo continuous voice notes

Work Bench has a local `Hey Memo` assistant that continuously transcribes,
translates non-English speech to English, and updates one coherent on-device
note until the speaker explicitly stops it. Memo input is downstream of durable
raw transcription and is never sent to the Voice WebSocket.

```text
G2 / phone audio → journal → VAD → raw transcript
                                         │
             ┌───────────────────────────┴───────────────────────────┐
             │                                                       │
  leading "Hey Memo" (or active stop phrase)                active continuous note
             │                                                       │
  Gemma memo_intent classification                   non-English → translate_to_en
  (start_note / stop_note / none)                                    │
             │                                        durable memo source record
             └───────────────────────────┬───────────────────────────┘
                                         │
                         Gemma memo_revision in isolated process
                                         │
                         atomic memo JSON + .md / shared folder / Conversation UI
                                         │
                              bounded live projection on G2
```

## Intent classification and activation

When a leading `Hey Memo` (or supported memo-like acoustic variant such as
`Hey me mo` or `Hey mimo`) is detected, Work Bench classifies the utterance
using Gemma's dedicated `memo_intent` task in the isolated LiteRT-LM process:

- **`start_note`** (for example, `Hey Memo, take a note`, `Hey Memo, start
  taking notes`, or `Hey Memo, take a note: <initial text>`): starts a
  continuous note-taking session. Command words are stripped; any dictated
  content immediately following the start command becomes the first source
  utterance.
- **`stop_note`** (for example, `Hey Memo, stop`, `Hey Memo, stop taking note`,
  `Hey Memo, end taking note`, `Hey Memo, finish the note`, or a standalone
  `end taking note` / `stop taking note` while a note is already active):
  finalizes and saves the active note without adding the stop command to the
  note.
- **`none`**: ignored when no note is active (never opens a note for casual
  remarks or bare `Hey Memo`); while a note is active, non-command speech
  continues into the note.

Wake evidence still requires both `Hey` and exact or explicitly supported
memo-like acoustic evidence (`me mo`, `mimo`); a standalone `Hey` cannot be
expanded into `Hey Memo`, and ordinary prose such as `I wrote a memo yesterday`
cannot activate the assistant. If Gemma is missing, times out, or returns
invalid output, a conservative local fallback still recognizes explicit start
and stop note phrases so the user is never trapped in an active session.

Intent classification can finish after later utterances have already reached
raw STT. To avoid losing those turns, the memo service keeps at most 32 recent
segment states for one minute in memory only. When `start_note` activates, it
claims later buffered segments in order and waits for any unfinished raw or
translated turn.

## Continuous transcription, translation, and revisions

Once a note session is active, it stays open across arbitrary silence pauses
rather than timing out after a few seconds — you do not need to repeat
`Hey Memo` for each utterance.

- Every newly started live VAD segment belongs to the active note before
  WebSocket matching. Raw and translated/corrected transcript files remain
  independently durable.
- During uninterrupted continuous speech, VAD rollover chunks (~15–17 s) stream
  immediately with overlap deduplication instead of waiting for a silence gap.
- Non-English utterances (for example Chinese, Japanese, Cantonese, or Korean
  from SenseVoiceSmall) are translated to English via `translate_to_en` even if
  automatic coding-agent correction is turned off, and `memo_revision` also
  translates any mixed-language content into natural English. When **Gemma 4
  E4B Audio (1-step EN)** is selected as the speech model, Gemma translates
  captured WAV speech directly to English in a single step (`audio_translate_to_en`)
  with no separate STT or text-translation pass.

Memo records live under the application-support directory:

```text
workbench/memos/
├── <memo-id>.memo.json
└── <inverted-ms>-<YYYYMMDD>-<HHMMSS>.md
```

The JSON record retains ordered source utterances (both raw original text and
translated/final text), the current generated note, revision number,
timestamps, status, and a metadata-only error code. Every update uses a partial
file followed by atomic rename. The `.md` file is a clean Markdown derivative
(`# Title` heading plus concise paragraphs/bullets) with a stable
reverse-timestamp filename derived from `createdAt` across every revision of
the note so A–Z and natural-sorting editors list the newest notes at the top.

When an Android shared folder is selected under **Tools → File storage**, Work
Bench creates a `_Memo` subfolder inside that folder (so it sorts at the top in
Markdown editors such as Slate, Obsidian, or Markor) and automatically exports
`_Memo/<inverted-ms>-<YYYYMMDD>-<HHMMSS>.md` (`text/markdown`) on every
revision, on finalization, on app startup, and when choosing a shared folder.
Subsequent startups skip re-exporting unchanged notes so edits made in external
apps after finalization are preserved.

Gemma receives the prior committed note plus the ordered source utterances. Its
separate `memo_revision` prompt requires a short title, concise paragraphs or
bullets in English, preservation of concrete facts and uncertainty, and no
invented content. Requests use the same isolated, single-worker LiteRT-LM
process as transcript correction. New input arriving during a revision is
coalesced into the next revision; a stale response cannot finalize the session.

If Gemma is missing, times out, returns invalid output, or its process stops,
the ordered transcribed/translated text remains the fallback note. Capture,
VAD, STT, raw transcript access, and memo finalization remain available.

## Stopping and explicit finish

Continuous note-taking ends only on an explicit stop boundary:

1. **Voice stop command**: `Hey Memo, stop`, `Hey Memo, stop taking note`,
   `Hey Memo, end taking note`, `Hey Memo, finish the note`, or a standalone
   `end taking note` / `stop taking note` while active.
2. **G2/R1 double tap**: consumed before normal gesture behavior, flushes any
   active VAD segment, and begins finalization.
3. **Wearable disconnect**: finalizes cleanly after flushing.

When finalization begins, the memo stops accepting unrelated new turns, waits
for any already claimed raw, translated, or revising utterances with a bounded
watchdog, then saves the final note.

During memo mode, the G2 page starts as a single line on trigger:

```text
Listening... (double tap when done)
```

As each new transcript arrives, it is appended on a new line beneath the single
header row (changing to `Updating... (double tap when done)` during background
note revision and `Finalizing...` once stopping begins). Up to eight wrapped
transcript lines fit directly beneath the header on one nine-row G2 page. Once
lines exceed one screen, the host paginates into nine-row tail-anchored pages
(header, seven body rows, and `[ current/total · Swipe to scroll ]`) and
automatically scrolls to the most recently added lines whenever new transcript
text arrives. Swipe down advances, swipe up returns, and the first/last page
boundaries do not wrap. These gestures change only the local G2 projection and
never route memo text to the Voice WebSocket.

Memo display ownership pauses normal transcript, inbound-message, gesture-label,
and visual pulse writes without stopping continuous LC3 capture. The phone
retains the complete note; the glasses projection is sanitized, host-paginated,
and keeps the latest 4096 characters.

## History, restart, and privacy

The **Conversation** tab combines voice memos with optional speaker-labeled
turns. A live memo shows `Listening`, `Updating`, or `Finalizing`; a completed
memo shows `Saved`. Memo history does not require speaker analysis or a shared
folder.

An app restart restores an unfinished memo as `Interrupted` but never silently
resumes microphone ownership. Late corrected results for a completed memo
segment remain locally consumed and cannot restart the memo or route to an
agent.

Logs contain only state, intent label, provider, revision, counts, character
lengths, and timing. They never contain memo or transcript text.
