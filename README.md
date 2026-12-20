# Audio Recorder

A standalone macOS menu bar recorder and native recording library for Discord, Phone, WhatsApp and microphone-only voice memos. Swift, SwiftUI, Core Audio and AVFoundation; MIT licensed. Recording and playback need no OBS, audio driver, server or account. Optional transcription uses a local Python/MLX Whisper runtime.

## Install

1. Download the app ZIP from the [latest release](https://github.com/jonasgantner/audio-recorder/releases/latest). The download requires Apple silicon and macOS 26 or newer.
2. Unzip it, drag **Audio Recorder.app** into **Applications**, and open it. This build is not notarized. If macOS blocks the first launch, use **System Settings → Privacy & Security → Open Anyway** for this app. [Apple’s instructions](https://support.apple.com/en-us/102445)
3. Click the Audio Recorder icon in your menu bar. Under **More options → Save folder…**, choose where to keep your recordings.
4. Choose **Microphone only** for a short test. Allow **Microphone** access, then press **Stop** and play the recording in **Library**. For calls, open the app you want to record, press **Run** next to it, and also allow **System Audio Recording** access.

## Use

Click **Run** beside the audio app, then **Stop** to save. If the source app is closed, **Open** launches it first. One source records at a time.

- **Mic · L** is the chosen microphone on the left channel.
- **Audio · R** is the selected app's output, mixed to mono on the right channel. Multiple people in that app share this channel.
- **Microphone only**, at the bottom, records the chosen mic to a mono WAV with one meter. It uses the Voice Memos icon and starts no application-audio tap. Saved files are named `Voice Memo yyyy-MM-dd HH-mm-ss.wav`.
- **Pause**, left of Stop, stops both capture sources. Resume continues the same file and removes paused time, including device startup, from its saved timeline. Stop also works while paused.
- The split activity traces show the last eight seconds of captured peak levels, with numeric peak dB. They are activity envelopes, rather than individual sample waveforms.
- The menu icon is white while idle, red while recording and orange while paused. The active app name and elapsed timer are white. Closing the panel keeps recording; **Stop** finishes it.
- The panel starts pinned. Unpin for click-away dismissal. The menu bar icon always toggles the panel in either pin state. More options includes save folder, permissions and Quit.
- Session rows use the installed apps' icons. The footer selects the recording microphone and shows its actual name. **Auto** uses the default non-Bluetooth physical input, otherwise the built-in or another non-Bluetooth input. **System default** and specific devices are also available. This choice belongs to this recorder and never changes macOS input/output defaults.
- **⌃⌥⌘R** starts/stops the selected app. Registration failure is shown in More options. A closed call app opens first; press again when ready.
- **Library ↗** opens the native library. Until you choose a save folder, recordings go to `~/code/infra/recordings/data/inbox/native`.
- Notices use a short summary, such as **Saved with audio gaps**, with technical diagnostics behind **Details**. Normal device changes are informational; actual problems turn the menu-bar icon orange. Saved warnings can be dismissed, and remain available with that recording in the Library. **Open Settings** appears only for an explicit audio-access denial. Silence is shown as a neutral “Waiting for sound” status.

The app records only after Run or the shortcut. Idle panels do not capture audio. Quitting while recording offers Save & Quit or Cancel. With a native recorder, capture ends when its process exits.

Launch at login uses macOS's native main-app login item, with no separate daemon. You can disable it in System Settings → General → Login Items & Extensions. The following setup and status commands run without opening a window or capturing audio.

```sh
"/Applications/Audio Recorder.app/Contents/MacOS/CallRecorder" --enable-login
"/Applications/Audio Recorder.app/Contents/MacOS/CallRecorder" --login-status
```

Confirm `launchAtLogin` is `enabled`; `requiresApproval` means macOS still requires approval in Login Items & Extensions. Run setup from the installed copy so the login item points to the permanent app location. When updating from source, quit the installed copy and copy the new bundle into Applications as well.

## Library

- Listen with waveform, scrubbing, ±10-second seek and 0.75×–2× speed. Stereo recordings offer both channels, Mic/left or Audio/right; listening to one channel creates a temporary mono copy without changing the original.
- Choose **Rename** (or double-click the title), edit with standard macOS shortcuts including **⌘A**, then **Save/Return** to finish or **Cancel/Escape** to discard the draft. **⌘W** closes the Library even while editing and discards an unfinished rename. Renaming moves the recording and its companion files together; existing names are never overwritten. Imports copy audio into the recording folder and preserve the source.
- Organize with library folders (metadata, not filesystem moves). Search matches titles, sources, folders and saved transcript text. New recordings appear when saved; Refresh scans the selected recording folder and its subfolders.
- Transcribe on demand with German selected by default; English and automatic language detection are available. Jobs run one at a time and can be cancelled. A cancelled retry preserves the previous transcript.
- Failed transcriptions keep **Details** and **Try again** beside the selected recording until retried or the app closes, even after dismissing the alert. The latest worker or result-decoding failure also retains a private diagnostic log at `~/Library/Caches/ai.exique.call-recorder/Transcription/last-failure.log`, including its exit code or signal. Temporary converted audio is still removed.
- Click a transcript timestamp to play from that point in the original audio. Each channel is transcribed independently, with its source label and original timing; this distinguishes microphone versus app audio, not individual participants sharing the app channel.
- **Reading** is the default transcript view. Consecutive fragments from one channel join into paragraphs, with one source label and timestamp per turn. A channel change or a pause of at least three seconds starts a new turn; long turns break at sentence boundaries after roughly 80 words. Click text to play from that fragment's original time; the current phrase is highlighted. Right-click for **Copy paragraph**. **Detailed** keeps the original selectable text and every segment timestamp. The view choice is remembered; both views use the existing transcript without rewriting it or running transcription again.
- **All / Input · mic / Output · app** filters the transcript in both Reading and Detailed views. Input shows the microphone text; Output shows the recorded app's text. The selection is remembered, and phrases keep their original seek times after filtering. Imported stereo transcripts use **Left / Right** labels. A channel with no transcript text shows an explicit empty state. Saved transcripts and exports remain complete; the listening selector controls which audio channel plays.
- Export original audio, Markdown, plain text, timestamped JSON or raw Whisper results. Files beside the audio are `.recording.json` (identity/folder), `.transcript.json`, `.transcript.md` and `.whisper_raw.json`. Existing capture `.json` reports remain separate. No original is automatically deleted.

For optional transcription, create a Python environment with `mlx-whisper`, `silero-vad`, `torch` and `numpy`. Install `ffmpeg` in a location the app searches, such as `/opt/homebrew/bin`. In Library settings, select your environment’s Python executable. The original default is `~/code/infra/transcribe/.venv/bin/python`. The bundled worker uses `mlx-community/whisper-large-v3-mlx` and Silero VAD, processes bounded chunks and skips nonspeech. Public model weights may download on first use. With cached models, transcription works offline. Whisper text and timings can contain mistakes and should be reviewed.

Raw Whisper diagnostics serialize unavailable/nonfinite confidence scores as JSON `null`, so the native app can decode the result even when Whisper produces `NaN`. Transcript timestamps remain finite and are validated separately. Worker serialization regression tests run with the transcription Python and `Scripts/test_transcribe_recording.py`, without loading a model.

Library settings and the recorder's Save folder use the same directory. No background folder scanner, automatic transcription or meeting/database ingest is enabled. Quitting cancels unfinished transcription jobs.

## Permissions and compatibility

Requires macOS 26 or newer. Built and tested on macOS 27. Call modes need **Microphone** and **System Audio Recording** permissions in macOS Privacy & Security. Microphone-only mode needs just **Microphone**. Permissions previously granted to OBS do not transfer. No screen or camera capture is implemented. Call audio is captured inclusively from the selected app and its helper bundle IDs; an unavailable app never falls back to recording all system audio.

Use headphones to prevent sound from the speakers entering the microphone. The microphone is recorded directly: the call app's mute, noise suppression and echo cancellation do not necessarily apply to this separate recording. A call app's UI mute therefore does not mute the recorder's microphone.

Opening a Bluetooth headset microphone can switch it to lower-quality playback. **Auto** avoids selecting that mic when another input is available. Keep headphones as output and use the built-in/USB mic for recording and in the call app. Another app opening the headset mic can still trigger the switch; see [Apple's explanation](https://support.apple.com/en-us/102217).

## Audio and saving

Output is uncompressed PCM WAV: 48,000 Hz, 16-bit. Calls are stereo, microphone left and selected app right; voice memos are true mono. Resampling cannot improve the bandwidth of a Bluetooth microphone or a compressed incoming call. Equal file settings alone do not prove identical sound to another recorder.

Two independent HAL capture callbacks copy mono PCM into preallocated C single-producer/single-consumer rings. No Swift/Objective-C calls, locks, allocation, UI or disk I/O occur in those callbacks. The app tap uses a private tap-only aggregate with no physical microphone subdevice. Normal app audio remains audible.

A serial worker writes raw audio and per-buffer host-clock timestamps to a private session directory. On Stop, native high-quality sample-rate conversion aligns both channels to the same host timeline and corrects measured device-clock drift. Timestamp gaps become silence. The completed file is checked for size, format and frame count before being moved into the recording folder. Long files use RF64. A JSON report beside each WAV records timing fits, warnings and dropped-frame counts.

Changes to the chosen input and output/format are checked during recording. The affected source is rebuilt; uncertain queued samples after a PCM format change are discarded and reported, preserving a gap. App process restoration uses macOS's bundle-based process-tap restoration. These mechanisms reduce lost audio; they cannot promise seamless capture through hardware disconnection, OS failure, or an app crash.

Private scratch files live under `~/Library/Application Support/ai.exique.call-recorder/InProgress`. The manifest is checkpointed every two seconds. An exclusive per-session lock prevents another recorder instance from recovering live buffers. If saving is interrupted, **Recover unsaved recordings** renders the retained data. A crash can lose the most recent unchecked buffers. Successful, warning-free saves remove only their own scratch data; sessions with warnings retain their sources. Originals in the recording folder are never overwritten or deleted.

Audio, transcripts and reports stay on this Mac. The app performs no uploads, messaging, calendar access or automatic call detection.

## Build

Requires Xcode with the macOS 27 SDK or newer to compile the optional test-tone helper. The app itself targets macOS 26. The Swift package has no external dependencies.

```sh
git clone https://github.com/jonasgantner/audio-recorder.git
cd audio-recorder
zsh build.sh
open "dist/Audio Recorder.app"
```

Quit the app before rebuilding or replacing it. The build uses ad hoc signing by default. Set `CALL_RECORDER_SIGN_IDENTITY` to use your own code-signing identity.

## Tests

```sh
swift test
```

Native tests cover capture and recovery, channel isolation, drift correction, format changes, clipping, RF64, library renames, channel listening, microphone selection and pause timing.

Opt-in hardware diagnostics are built into the executable. Normal launches never run these modes:

```sh
"dist/Audio Recorder.app/Contents/MacOS/CallRecorder" --list-audio
"dist/Audio Recorder.app/Contents/MacOS/CallRecorder" --native-probe --bundle-id com.hnc.Discord --seconds 15 --output /absolute/test/folder
"dist/Audio Recorder.app/Contents/MacOS/CallRecorder" --native-probe --microphone-only --seconds 6 --pause-after 2 --pause-for 3 --output /absolute/test/folder
```

A probe requests the same microphone/audio permissions and uses the production capture/save engine. `--audio-fixture --frequency 660 --seconds 60` plays a quiet local test tone (the optional fixture helper uses macOS 27's read-only audio-buffer API). Distinct helper app bundle IDs allow selected-app/excluded-app and restart verification without placing calls or sending messages.

## Source

- `App.swift`: native status item, session panel, split activity traces and shortcut.
- `RecorderModel.swift`: UI state, permissions, start/stop and recovery actions.
- `NativeAudio.swift`: Core Audio process tap, microphone device and private aggregate lifecycle.
- `RealtimeAudio.c`: realtime PCM conversion and ring buffers.
- `CaptureEngine.swift`: capture worker, meters, health checks and save orchestration.
- `RecordingStore.swift`: private spool, timestamps, drift fitting, resampling, WAV/RF64 and recovery.
- `CaptureClock.swift`: pause-aware hardware timeline and packet boundary trimming.
- `AudioLibraryStore.swift`: metadata, folders, safe renaming/import and channel preparation.
- `AudioLibraryModel.swift`, `AudioLibraryView.swift`, `AudioLibraryPlayer.swift`: native library and player.
- `LocalTranscription.swift`, `Scripts/transcribe_recording.py`: cancellable local Whisper jobs and VAD/timestamp handling.
- `NativeDiagnostics.swift`: explicit local hardware-test modes.

Capture uses Apple's [Core Audio process taps](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps). No third-party application source is incorporated.
