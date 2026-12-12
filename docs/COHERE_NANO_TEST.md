# Cohere Transcribe 2 Nano on Android

The expanded test on 2026-12-12 found that **Cohere Transcribe 2 Nano had
the lowest word error rate** on the archived scripted G2 recordings. It made
31 errors in 629 words (4.93%). Parakeet 110M made 65 (10.33%) and decoded
the same audio about 2.7 times as fast. Nano transcribed 19 of 23 recordings
without a word error.

Nano also led when excluding every take of the safety phrase, when removing
any single recording, and when giving each of the 11 scripts equal weight.
All four models repeated their error counts across three passes. None matched
the final four words on the five-minute stress recording. These controlled
English scripts cannot establish accuracy for unscripted conversations.

## Expanded word error rate test on archived recordings

The primary comparison uses **23 G2 recordings, 629 reference words and
11 distinct scripts**. The recordings include 12 short turns, eight takes of
the audio safety phrase and three longer turns. Their combined duration
after accounting for overlapping audio is 275.65 seconds.

One separate 310.15-second stress recording repeats the same 13 sentences
five times. Including it adds 1,105 words and gives that one recording almost
64% of the combined reference words. It is useful for checking speech that
crosses file boundaries. Keep its score separate when choosing a model for
short requests.

### Results by model

The main set contains 629 reference words. A perfect take has no word errors.
The ending check looks for the final four reference words in order within
the last 14 recognized words. Punctuation and case are ignored.

| Model | WER | Word errors | Output words | Perfect takes | Ending matched | Decode time |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Cohere Transcribe 2 Nano | 4.93% | 31 | 629 | 19/23 | 22/23 | 24.8 s |
| Parakeet 110M | 10.33% | 65 | 617 | 11/23 | 20/23 | 9.0 s |
| Parakeet 0.6B | 10.97% | 69 | 623 | 12/23 | 20/23 | 21.9 s |
| Tiny Whisper | 17.33% | 109 | 630 | 6/23 | 15/23 | 12.5 s |

### How much the choice of clips matters

Short turns have 90 reference words, the repeated safety check has 104,
and the three long turns have 435. Excluding the safety check leaves 525.
The combined score includes the stress run and covers 1,734 words.

| Model | Short turns | Safety check | Long turns | Without safety check | Stress run | Combined |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Cohere Transcribe 2 Nano | 1.11% | 0.00% | 6.90% | 5.90% | 7.60% | 6.63% |
| Parakeet 110M | 5.56% | 7.69% | 11.95% | 10.86% | 10.05% | 10.15% |
| Parakeet 0.6B | 6.67% | 4.81% | 13.33% | 12.19% | 9.50% | 10.03% |
| Tiny Whisper | 17.78% | 8.65% | 19.31% | 19.05% | 12.94% | 14.53% |

### Five-minute stress run

The reference has 1,105 words. It repeats the same ending, so the ending
check is limited to the last 14 recognized words.

| Model | WER | Word errors | Output words | Ending matched | Decode time |
| --- | ---: | ---: | ---: | ---: | ---: |
| Cohere Transcribe 2 Nano | 7.60% | 84 | 1083 | No | 25.9 s |
| Parakeet 110M | 10.05% | 111 | 1080 | No | 10.4 s |
| Parakeet 0.6B | 9.50% | 105 | 1075 | No | 15.4 s |
| Tiny Whisper | 12.94% | 143 | 1079 | No | 18.3 s |

### Resource measurements

Memory figures are the highest sampled values for the standalone native
decoder process in MiB, taken after warm-up and each decode. Android thermal
status was sampled at the start and after each pass.

| Model | PSS | RSS | Swap | Thermal samples | Low memory | Kills | Process deaths |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Cohere Transcribe 2 Nano | 1,675.9 | 1,702.3 | 15.3 | 0 / 0 / 0 / 0 | 0 | 0 | 0 |
| Parakeet 110M | 545.8 | 571.9 | 0.0 | 0 / 0 / 0 / 0 | 0 | 0 | 0 |
| Parakeet 0.6B | 1,513.8 | 1,539.9 | 0.0 | 0 / 0 / 0 / 0 | 0 | 0 | 0 |
| Tiny Whisper | 604.1 | 630.2 | 0.0 | 0 / 0 / 0 / 0 | 0 | 0 | 0 |

Counts come from Android system, event and main logs during each model run.
The measurements exclude the Flutter UI, VAD, speaker analysis and correction.

Timing varied across passes. For example, Parakeet 0.6B took between 14.3
and 30.1 seconds on the main set. These times measure native decoding only.
The app can choose a different provider for Parakeet.

### Selection and scoring

The reference text came from the fixed scripts in the
[G2 turn suite](../.agents/skills/kokoro-g2-transcription-loop/scripts/kokoro_turn_suite.py)
and the [audio safety check](../.agents/skills/kokoro-g2-transcription-loop/scripts/kokoro_g2_loop.py).
Candidate discovery used known phrase fragments in archived machine
transcripts and neighboring recordings. This can miss the hardest recordings.
The scorer used the original scripts as the reference. Host-only audio
templates helped confirm the order and completeness of the phrases from their
spectrograms. Distinct captures of the same passage count separately.
Duplicate WAVs were removed by SHA-256. No new playback or live capture was
involved.

For a long turn, decode each existing WAV in sequence. Apply the app's
18-second window limit, 500 ms overlap and matching text merge inside each
file. At a file boundary, remove duplicate boundary words only if the end of
the prior file and the start of the next share identical PCM samples. Score
the whole turn against the script once. The 39.50-second sample from the
first test stays outside the accuracy totals because its ending had a weaker
match. The previously joined 35.05-second control is also excluded to avoid
counting the same speech again.

All models used the same Android 16 phone, build 195 native libraries, two
CPU threads, greedy decoding and the same verified WAV bytes. The test
checked model and provider markers after warm-up and after every decode.
The normalized word error rate (WER) is the total insertions, deletions and
substitutions divided by reference words. Lower is better. Each take counts
once in WER. Decode times are medians of three passes. No Gemma correction
or agent routing was involved.

## Earlier installation and timing checks

The following smaller test used two complete short references and a joined
control. Its results are separate from the expanded comparison above.

### Phone verification

Work Bench 1.0.0+194 imported the pinned INT8 files and reported Nano ready
on CPU. The first transfer exposed a shell-owned folder that the app could
not traverse. Parakeet stayed active. After correcting the staging permissions,
the import succeeded and the app saved the selection. The transfer helper
now sets those permissions. A failed switch also resets the dropdown.

Release 1.0.0+195 on Android 16 restored Nano after the update and again on
cold start. The worker and **Tools → Audio processing** showed Nano on CPU.
Silero VAD independently selected CPU. Parakeet 0.6B had selected NNAPI in
the app before the switch. The CPU test below cannot establish how much time
a user will save over their usual app configuration.

### Decoder timings

The same phone ran a standalone native test using the actual arm64 Sherpa
and ONNX Runtime libraries extracted from the APK. The two releases shipped
byte-identical recognition libraries. Each model used two CPU threads,
greedy decoding, a one-second silent warm-up, 18-second windows and 500 ms
overlap. The timer covered stream creation, decode and result retrieval.
The scorer removed matching overlap using the app's word comparison and
applied the [test suite's normalization](../.agents/skills/kokoro-g2-transcription-loop/scripts/kokoro_g2_loop.py).

These are median decode times in milliseconds. The first three rows cover
two passes in opposite model order with three repetitions per pass. Each
pass used one fixed release for all models. The final row is an additional
three-repetition control on build 195.

| Saved input | Nano | Parakeet 0.6B | Parakeet 110M |
| --- | ---: | ---: | ---: |
| 7.95 s | 241 | 277 | 95 |
| 17.85 s | 726 | 627 | 205 |
| 39.50 s | 1,654 | 1,461 | 467 |
| 35.05 s joined control | 1,284 | 1,244 | 407 |

### Word errors and coverage

The archived 16 kHz mono WAVs matched fixed phrases from the
[G2 test suite](../.agents/skills/kokoro-g2-transcription-loop/scripts/kokoro_turn_suite.py).
Each recognizer received the same SHA-256-verified bytes. The control joined
three previously captured PCM streams in the order `duration_five_seconds`,
`duration_fifteen_seconds`, `short_continuation`. It tests window handling
with known wording. Its pauses differ from continuous speech.

| Input | Output words per model | Nano WER | 0.6B WER | 110M WER | Final four reference words |
| --- | ---: | ---: | ---: | ---: | --- |
| 7.95 s | 11 | 0% | 0% | 0% | All present |
| 17.85 s | 57 | 1.75% | 1.75% | 1.75% | All present |
| 35.05 s joined control | 88 | 1.14% | 3.41% | 2.27% | All present |

The original 39.50 s capture produced 130 words with Nano and 120 words
with each Parakeet model. Its exact final sentence could not be independently
verified. No recognizer matched the proposed ending. Exclude this clip from
accuracy and final-phrase conclusions. Timing remains usable.

### Memory and limits

Highest samples from the native test process after warm-up or decode, in MiB,
exclude Flutter, VAD, conversation analysis and Gemma.

| Model | PSS | RSS | Swap |
| --- | ---: | ---: | ---: |
| Cohere Transcribe 2 Nano | 1,615.7 | 1,642.0 | 0 |
| Parakeet 0.6B | 1,508.6 | 1,535.2 | 0 |
| Parakeet 110M | 524.2 | 550.9 | 0 |

Each run started and ended at Android thermal status 0. The observed Android
logs contained no low-memory, process-kill or process-death events during the
timed runs. The native harness checked the model and provider at readiness
and completion. Source hashes, reference phrases and per-run measurements
stay outside the repository.

The recordings predate the firmware update. No new acoustic replay was
performed. The results describe local decoding and cannot establish an effect
of firmware on microphone capture, BLE, VAD or end-to-end response time.
