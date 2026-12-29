# Technical implementation details

This document contains the implementation specifics intentionally omitted from
the high-level README.

The code described here is the wearable hardware, local audio, and interaction
foundation for the broader Work Bench goal. Intent processing, the
authenticated computer bridge, and Claude Code/Codex delegation remain future
layers.

## Protocol basis

The project is standalone from MentraOS. Its G2/R1 protocol implementation was
audited against MentraOS `dev` commit
`dccb6c56380277f3d4ea5bc55c935de081a314c8` from 2026-07-24.

## G2 transport

- Groups left and right advertisements by manufacturer serial number.
- Connects the right control lens before the left lens to avoid observed
  Android GATT status-133 races.
- Negotiates a 247-byte Android MTU and high-performance connection priority.
- Authenticates both lenses, selects pipe roles, synchronizes local time,
  completes onboarding state, and initializes gestures.
- Implements the G2 protobuf subset, CRC-16, transport fragmentation and
  reassembly, page lifecycle, heartbeats, text, images, and raw writes.
- Sends EvenHub and device-setting heartbeats and retries dropped active
  connections.

## Hub page and audio

The page contains a 32x24 4-bit grayscale audio pulse image at the upper-left
with the gesture text container immediately to its right on the same row. The
dot is hidden before streaming, dim and small at quiet levels, then grows
brighter and larger through six quantized activity states. Audio is kept
enabled independently from tap and double-tap input. A displayed ring event
clears after three seconds; each new event cancels and restarts that expiration
timer.

The agent history selector uses the Hub rebuild command to replace that compact
`520x64` gesture slot with a dedicated `576x288` full-page text container. A
startup/create command is not reused because firmware accepts it only at page
startup and otherwise retains the existing visualizer geometry. The selector
uses a borderless container with the same four-pixel inner inset on every
selector and detail page. Each agent begins as
`[Agent] content` and flows into at most one continuation row after CR/LF and
repeated whitespace are collapsed. A fixed 25-pixel pointer gutter keeps both
rows aligned when selection moves.
A shared measured-text layout fills up to nine rows. Short entries therefore fit
the complete `[x]`, five-agent, and Memo selector on one page; longer two-row
entries use the eight rows beneath the fixed header, with complete-block
look-ahead scrolling that keeps the next entry visible. Pulse writes pause while
history owns the page. Dismissal rebuilds the compact visualizer without
stopping continuous LC3 capture.

The ordinary latest-wins display queue uses the same full-height replacement
for `Queued:`, `Sending:`, `Sent:`, `Saved:`, and inbound `Received:` text. It
never sends those messages through the compact visualizer text update. A
terminal or received status exits the full-page owner after its two-second
hold, rebuilds the pulse page, and leaves continuous audio capture running.

Memo and retained-message agent details are host-paginated rather than relying
on firmware text scrolling. Each page reuses the four-pixel history inset, puts
the tap action in its fixed controls, and uses eight body rows below Memo's one
title or seven body rows below an inactive agent's title and Listen Mode
control. The selector reads only the newest indexed message per agent, and an
open detail reads at most the newest 64 indexed messages for that agent.
Retained agent history exposes at most eight newest-first G2 pages and ends the
last page with `More history is available on phone.` when older rows remain;
every durable message remains available in the phone history. Every
agent title ends `- Swipe to navigate`. An active manual session
puts its only lifecycle/preview status beside the agent name and adds a fixed
Preview Correction row, leaving six
pixel-width-wrapped transcript rows.
Swipe down advances, swipe up goes back, and neither boundary wraps. To
preserve reading position, the final content row of one page repeats as the
first content row of the next page.
A separate firmware-valid 20-by-144-pixel image container is centered at the
right edge. Its position and dimensions remain fixed while paging. Each bitmap
renders one continuous 4-pixel solid foreground rectangle that moves inside
that container. Fourteen black pixels precede it and a two-pixel black mask
follows it, covering the native edge artifact so no background track is
visible. Before every send, the complete BMP is checked for its `BM` signature,
canonical 4-bit palette, exact file and row lengths, zero padding, and the G2
image range of 20–288 pixels wide by 20–144 pixels high. The detail thumb has a
stricter binary contract: decoded palette indices must be exactly 0 and 15, so
partial gray values cannot reach the glasses. The detail text keeps the full
borderless `576x288` firmware viewport.
Host wrapping uses the G2
glyph advances published by
`@evenrealities/pretext`. A shared 50-unit physical calibration compensates for
standalone-advance measurement versus firmware kerning and uses roughly five
more average characters per line. The text container remains 576 pixels wide,
with 568 pixels inside the stable inset. The thumb stops two pixels before the
right edge and is the only visible scroll decoration. One-page details omit the
unnecessary indicator. On multi-page details the rectangle shrinks and moves
proportionally within the fixed container. Selector pages do not create the
image.

The native `TextContainerProperty` protocol exposes position, size, border,
padding, identity, event capture, and content, but no font-size control. The
layout therefore keeps the native readable type size and gains density through
the small stable inset, calibrated pixel-width wrapping, adaptive selector
paging, and the seven-row agent or eight-row Memo detail body. Rasterizing
smaller text into full-page image quadrants would require hundreds of BLE
fragments per update and is not used for an interactive menu.
History detail text is wrapped and paginated once per content revision. Render
writes are serialized and coalesced by page signature before they reach BLE.
While one render is in flight, only the newest pending page is retained, so
rapid swipes do not wait behind obsolete intermediate updates. Firmware
notifications therefore cannot recursively resend the same page. Ordinary
page turns use a text-container upgrade followed by the fixed-container thumb
bitmap. A structure-changing full-page rebuild waits 750 ms before the
validated bitmap upload. Firmware lifecycle exits during that controlled
replacement cannot start recovery or be mistaken for a controller hold; a
failed replacement schedules recovery only after its write sequence ends. A
completed controlled rebuild cancels any stale recovery. The phone's
`Test detail thumb` action closes an open history selector, sends synthetic
top, middle, and bottom pages at two-second intervals without private history,
then restores the Hub page automatically.

Selected-agent detail speech is a manually bounded transcript session. Its
first tap snapshots the selected agent and changes the VAD endpoint for audio
chunking. After VAD falls inactive, the worker retains one second of PCM;
positive VAD during that interval resets the chunk endpoint. A completed
one-second endpoint atomically queues that WAV in the persistent STT FIFO, but
does not end Listen Mode, correct text, or send. Each STT result appends to the
session accumulator and refreshes only the transcript body on G2. The single
status beside the agent name blinks its dot while STT is outstanding. Swipe
down from the Send control focuses Preview Correction, tap toggles it, and
swipe up returns to Send. When Preview Correction is On, each appended STT
result queues a
serialized correction of the newest aggregate. If speech arrives during
inference, G2 retains the corrected prefix, appends the newer raw tail, and
shows the queued/correcting/update-pending/current state explicitly.

The second tap is the selected-agent action boundary. It stops capture, waits
for an acknowledged VAD flush and every registered STT chunk, and persists the
combined transcript. With Preview Correction Off, it runs Gemma once and then
sends at most one command. With Preview Correction On, it waits for the newest
automatic preview and sends that cached result without invoking Gemma again. A
failed preview retains raw text and does not retry at Send. The default flow
remains separate: 1.5 seconds continuously VAD-inactive closes its logical turn
and allows its normal queued wake-word action. Neither mode uses a second
post-transcription silence timer.

The microphone notification format observed in MentraOS and on hardware is:

- 16,000 Hz;
- mono;
- 10 ms per LC3 frame;
- 40 compressed bytes per frame; and
- normally five frames / 200 compressed bytes per BLE notification.

Work Bench accepts whole groups of one to twelve LC3 frames. It separates
the G2 sequence header and the optional metadata after a five-frame batch
before journaling. One lens supplies the stream at a time. If the active lens
goes quiet for one second, the other can take over. Silence with identical
audio bytes and a fresh sequence number still advances the recording.

The app journals compressed LC3, decodes it to 16 kHz PCM with Google liblc3,
segments speech with Silero VAD, and transcribes saved segments locally with a
selected Sherpa-ONNX backend. Options include Tiny Whisper, Parakeet 110M CTC,
Parakeet 0.6B transducer and Cohere Transcribe 2 Nano on Android arm64.
Recognition runs locally. The display still uses the LC3
spectral global-gain index so rendering never waits for the decoder or models.

The on-glasses pulse is a codec-level loudness proxy rather than a
sample-accurate amplitude display. The phone UI meter uses decoded PCM. See
[Local audio pipeline and recovery](LOCAL_AUDIO_PIPELINE.md) for persistence,
worker boundaries, file layout, and restart behavior.

The image path refreshes at a BLE-safe maximum of roughly three updates per
second. Near-identical quiet frames are coalesced instead of retransmitted.
Each visual update still sends a complete uncompressed BMP through the G2
image-container protocol, so the 32x24 bitmap normally fits in fewer than four
BLE packets. Six-state quantization skips writes while the visible pulse is
unchanged.

Audio notifications, control notifications, and display writes remain separate
logical paths. The G2 control characteristic must serialize complete messages,
so fragment writes cannot safely run on concurrent threads. The write
scheduler instead prioritizes gesture text and control traffic over queued
audio-pulse and heartbeat work. It also briefly defers pulse refresh after
input, allowing tap/swipe feedback to complete first without interrupting LC3
reception.

## R1 routing

The app exposes one supported route: **Tri-Sync**. During pairing, the phone
briefly authenticates to the R1 management GATT service and asks it to link to
the G2 right lens. It then releases the temporary phone connection. Hub
receives taps, double-taps and swipes. On the firmware tested in July, a hold
opened the global Menu. Work Bench still infers holds from activity and page
events. The [newer Hub hold and release events](G2_FIRMWARE_CONTROL.md)
remain unverified on this direct BLE path.

Direct phone input is not an app mode. Testing showed that enabling TouchPad
reporting on the management GATT service did not emit an exclusive gesture
stream and could conflict with the ring's controller relationship to G2. The
low-level R1 protocol code remains as research and pairing infrastructure.
During that temporary management session, Work Bench reads the proprietary
`device_status` response for the R1 battery percentage; the optional standard
BLE Battery Service remains a fallback for firmware that exposes it.

Terminal protocol support remains in source for research. Terminal produces
real hold start/stop events and microphone data, but it replaces the Hub
foreground surface. The visualizer build therefore stays in Daily/Hub mode.

For physical traces and the complete feasibility analysis, see
[G2/R1 long press while an EvenHub page is active](G2_R1_HUB_LONG_PRESS.md).

## Background behavior

The visible app enables screen-sleep prevention for the app session and
reasserts it whenever the activity resumes.

Android uses a visible connected-device foreground service and
non-reference-counted partial CPU wake lock while a wearable session is
connecting, connected, or reconnecting. Service transitions are serialized,
the service uses `START_STICKY`, and switching apps does not dispose BLE
subscriptions or stop LC3 reception. The user, Android force-stop, or an OEM
battery manager can still stop it.

Android adapter shutdown can produce late RxAndroidBle errors after the Dart
subscription already received its disconnect. A process-level RxJava handler
consumes only those known transport-cancellation exceptions; other uncaught
errors still crash normally. G2 reconnect retries wait through the powered-off
state. An independent watchdog reissues the Hub audio-start command if control
links recover but LC3 notifications remain stale.

During discovery, a later scan response can supply a missing serial for the
same endpoint. Work Bench groups distinct left and right addresses, prefers
the last connected serial, and ignores ambiguous groups. On Android the
app stores the last complete serial and both endpoint and ring-handoff
addresses in private preferences after a successful connection. If no pair
advertises, both saved bonds must still exist and agree with any fresh
observations. A saved connection also needs a fresh G2 settings response or
audio packet before Work Bench treats it as connected. It never initiates
pairing from a saved address.

iOS declares `bluetooth-central`, which allows CoreBluetooth event delivery
while suspended subject to system scheduling. iOS does not allow an ordinary
third-party app to guarantee indefinite execution. The current BLE dependency
also does not implement CoreBluetooth state restoration after process
termination.

The app does not declare iOS background `audio`: microphone data arrives over
BLE rather than through an active `AVAudioSession`.

Transient lifecycle states never tear down the wearable services. On resume,
the app reasserts the screen and background-service policies and presents the
latest BLE state. While backgrounded, UI notifications are coalesced without
throttling BLE packets, audio reception, reconnect, heartbeats, or the G2 audio
pulse. Diagnostic history and log-entry size are bounded; an operating
system memory-pressure signal trims nonessential state and stale scan results
without disconnecting either wearable. Home retains only the 30 most recent
events. Its shared transcript view loads saved entries in 20-item scroll
batches and refreshes only while that text tab is selected.

## Project map

- `lib/src/protocol/g2_protocol.dart` — G2 commands, protobuf, CRC, transport,
  images, and input decoding.
- `lib/src/audio/g2_voice_level_tracker.dart` — silence calibration and
  speech-level smoothing.
- `lib/src/audio/capture_journal.dart` — durable LC3 journal isolate and
  bounded replay queue.
- `lib/src/audio/vad_worker.dart` — Silero VAD, pre/post-roll, and atomic WAVs.
- `lib/src/audio/nnapi_attestation.dart` — disposable ONNX Runtime profiles
  that prove hardware-only NNAPI node assignment before a provider is labeled.
- `lib/src/audio/speech_model.dart` — verified STT definitions, the Android
  arm64 Nano default and runtime model resolution.
- `lib/src/audio/speech_model_preferences.dart` — persisted Tools selection.
- `lib/src/audio/transcription_worker.dart` — selected STT isolate and durable
  transcription job ledger.
- `lib/src/audio/voice_memo_service.dart` — local `Hey Memo` ownership,
  iterative Gemma revisions, five-second silence finalization, and recovery.
- `lib/src/audio/voice_memo_store.dart` — atomic app-private memo JSON and text
  records.
- `lib/src/audio/conversation_analysis_service.dart` — optional path-only WAV
  consumer, enrollment, durable queue, and supervisor lifecycle.
- `lib/src/audio/conversation_analysis_worker.dart` — independent pyannote,
  TitaNet, and Parakeet 110M conversation isolate.
- `lib/src/audio/shared_audio_export_store.dart` — persisted Android
  document-tree selection, shared transcript listing, and file-backed playback
  state.
- `lib/src/audio/audio_pipeline_coordinator.dart` — startup gating, worker
  supervision, recovery buffers, and user-visible status.
- `third_party/sherpa_onnx_android_arm64_nnapi/` — pinned arm64 Sherpa-ONNX
  runtime fork, NNAPI CPU-device exclusion patch, licenses, and binary hashes.
- `tool/build_sherpa_nnapi_runtime.sh` — reproducible temporary-checkout build
  for the vendored Android runtime.
- `lib/src/ble/g2_connection.dart` — dual-lens lifecycle, audio, display,
  heartbeats, logging, and reconnect.
- `lib/src/protocol/r1_protocol.dart` — R1 authentication, commands, and
  event parsing.
- `lib/src/ble/r1_connection.dart` — R1 GATT lifecycle, input, battery, raw
  I/O, and reconnect.
- `lib/src/wearable_controller.dart` — permissions, scanning, persistence,
  logs, and application state.
- `lib/src/ui/home_page.dart` — simplified Home status UI and separate manual
  Tools screen.
- `lib/src/ui/home_history_panel.dart` — separate Events, Messages, and
  Conversation views with voice memos, aligned speaker-labeled turns, and color
  markers only in Conversation.
- `android/.../MainActivity.kt` — scoped Android document-tree access,
  transcript enumeration, and content-URI media playback.
- `android/.../SharedDocumentIndex.kt` — private SQLite lookups for exported
  file names and document URIs. The first launch imports the old preferences
  set in one transaction. Subsequent exports update one mapping at a time.
- `android/.../SharedHistoryCache.kt` — app-private SQLite index plus validated
  shared-folder recovery snapshots for history and speaker-attributed turns.
  A folder refresh stages rows in a private scratch database before replacing
  the cached history. Recovery snapshots exclude document URIs and export
  fingerprints.
- `tool/validate_android_history.sh <android-serial>` runs a synthetic
  migration and refresh on Android using the Kotlin CLI, Android SDK 36 and
  build tools 36.0.0. It uses an isolated temporary directory and leaves the
  installed app and its shared folder untouched.
- `android/.../BleConnectionService.kt` — Android foreground service and wake
  lock.
- `android/.../WorkBenchApplication.kt` — native BLE cancellation safety.
- `native/liblc3/` — vendored Apache-2.0 Google LC3 decoder sources.
- `assets/app_icon.svg` — cross-platform launcher-icon master.
- `tool/generate_app_icons.py` — Android/iOS icon raster generator.

## Validation

```sh
dart format --output=none --set-exit-if-changed lib test
flutter analyze
flutter test
flutter build apk --debug
```

Protocol tests cover CRC, fragmentation/reassembly, authentication types,
command construction, manufacturer-data parsing, G2 pair grouping, gesture
decoding, LC3 global-gain extraction, and speech-level smoothing.

Hardware interoperability still requires physical G2 and R1 devices. Android
has been exercised on a representative physical phone, including
transcription/VAD worker restart, expected reset/reconnect, Android adapter
loss/recovery, and an acoustic Kokoro-to-G2 transcription loop and matched-WAV Tiny
Whisper/Parakeet comparisons. The current native LC3 decoder integration is
Android-only. Because connecting without durable audio would violate the
capture-safety contract, Connect remains gated on iOS until its native LC3
bridge is implemented.

To regenerate launcher icons after editing `assets/app_icon.svg`, install
Pillow and run:

```sh
python3 tool/generate_app_icons.py
```

## Android microphone mode

The Home toolbar's microphone toggle supplies an alternative to the G2 LC3
stream. `PhoneMicrophoneSession` reserves audio ownership before permission
requests and retains it through recorder shutdown and durable VAD flush.
`AndroidMicrophoneSource` pulls bounded native PCM chunks through a dedicated
method channel. A separate microphone foreground service supports background
recording without activating the Bluetooth service. Both sources converge at
PCM16 input and reuse all speech processing and downstream consumers. See
[Phone microphone input](LOCAL_AUDIO_PIPELINE.md#phone-microphone-input) for the
format, lifecycle, capture safety, and physical validation contract.
