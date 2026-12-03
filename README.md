# Live Dictate

https://github.com/user-attachments/assets/1aade0ed-eec4-4aac-ad82-fdb6e631efbb

A 1:21 tour of the features ([video](docs/media/live-dictate-demo.mp4), [English subtitles](docs/media/live-dictate-demo-en.srt)). The Russian voice was synthesized by Live Dictate itself (Read Aloud, GigaEdge TTS); the screens are the ones shown under [Features](#features).

**Website:** [amx-community.github.io/live-dictate](https://amx-community.github.io/live-dictate/) (English and Russian).

A macOS menu-bar app for **streaming dictation that runs entirely on your Mac**. Press a global
hotkey (F12 by default), speak, and the text is typed into the frontmost app while you talk.

Under the hood: [GigaAM-v4](https://huggingface.co/ai-sage/GigaAM-v4) or
[GigaAM Multilingual-v2](https://huggingface.co/ai-sage/GigaAM-Multilingual-v2) (RNN-T, streaming)
through the [audio.cpp](https://github.com/amx-community/audio.cpp) C API, on the CPU (dictation, by default) or
the GPU through Metal (file transcription, speakers, Read Aloud). The microphone is
recorded at 16 kHz mono and pushed in 20 ms packets into a streaming session; each new piece of
the transcript is typed as soon as it arrives. When you pause, the phrase you just said is
recognised again offline with full context and corrected in place (see "Phrase fix"). Audio and
text never leave the Mac; the only network use is the one-time model download. GigaAM-v4 recognises Russian and English;
Multilingual-v2 recognises 21 languages (see "Models"). The interface is in English or Russian.

Why GigaAM: on the full FLEURS Russian test set (775 clips, measured 2 December 2026) GigaAM-v4 had the
lowest WER of the open models we tested — 4.36 % vs 4.76 % TheWhisper large-v3-turbo, 5.44 %
whisper-large-v3-turbo, 6.33 % Qwen3-ASR-1.7B — and is several times faster than all of them. Not measured:
Parakeet TDT v3, T-one, Canary, the full whisper-large-v3.

Speed on the oldest Apple Silicon Mac: a **MacBook Air M1 (2020, fanless, 16 GB)**, on AC power with
Low Power Mode off, q8_0, warm. Real-time factor, lower is faster (0.05 = one minute of speech in three
seconds). Newer M-series chips are faster.

| Mode | GigaAM-v4, CPU | GigaAM-v4, Metal | Multilingual-v2, CPU | Multilingual-v2, Metal |
|---|---|---|---|---|
| streaming, 160 ms chunk | **0.062** | 0.113 | 0.19 | 0.22 |
| streaming, 320 ms chunk | 0.045 | 0.084 | 0.14 | 0.16 |
| streaming, 640 ms chunk | 0.039 | 0.068 | 0.13 | 0.12 |
| offline, 10 min of a podcast ("Transcribe a File…") | 0.034 | 0.066 | 0.104 | **0.086** |

- Paced like a live microphone (160 ms), the text trails speech by 21 ms (p50) with GigaAM-v4 on the CPU,
  30 ms on Metal, 46 ms with Multilingual-v2 on Metal.
- Speakers (Nemotron 3 Diarization) on Metal: an hour of audio in 40 s (RTF 0.011; CPU 0.036).
- Read Aloud (GigaEdge TTS) on Metal: RTF 0.10, an hour of speech in about 6 minutes (CPU 0.13–0.15).
- Energy: streaming dictation costs a quarter of a watt on either backend (CPU +0.18 W, Metal +0.26 W);
  batch work is 4–13× cheaper on Metal, so that is where it runs. Details in "Dictation backend".

## Features

Screenshots of the English interface, drawn offscreen from the app's own views with invented
content (`scripts/screenshots.sh`); the Russian interface: [docs/screenshots-ru.md](docs/screenshots-ru.md).

**Menu-bar app.** The status, the model and the hotkey at a glance; the icon turns red while the microphone records.

<p><img src="docs/images/menu-idle-en.png" width="296" alt="Menu while idle"> <img src="docs/images/menu-recording-en.png" width="296" alt="Menu while recording"></p>

**Dictation settings.** Model, CPU or GPU, how much live typing lags (or **No streaming**: the whole phrase recognized when you finish), the end-of-phrase pause, output style and hotwords.

<p><img src="docs/images/settings-recognition-en.png" width="540" alt="Settings, Recognition"></p>

**Models.** Download, use and delete each model; sizes and licenses shown, every download checked by size and SHA-256.

<p><img src="docs/images/settings-models-en.png" width="540" alt="Settings, Models"></p>

**First launch.** Microphone, Accessibility and one model: everything dictation needs, on one screen.

<p><img src="docs/images/permissions-en.png" width="560" alt="Permissions window"></p>

**Transcribe a File.** Any audio file to text, with full context; with **Speakers** on it also says who said what.

<p><img src="docs/images/transcribe-file-en.png" width="760" alt="Transcribe a File with speakers"></p>

**Read Aloud.** Russian speech from text or a document (Markdown read as structure, code skipped), two voices, saved as M4A or WAV.

<p><img src="docs/images/read-aloud-en.png" width="840" alt="Read Aloud window"></p>

**My Recordings.** Optionally keep each dictation's audio and what was typed; re-transcribe it with another model or mode.

<p><img src="docs/images/recordings-en.png" width="860" alt="My Recordings window"></p>

**Command line.** The same engines from Terminal: `say` (say(1)-compatible, to the speakers or a file) and `asr` (with `--speakers`). Illustrative output.

<p><img src="docs/images/cli-en.png" width="860" alt="Terminal with say and asr"></p>

<details><summary>The other Settings panes</summary>

<p><img src="docs/images/settings-general-en.png" width="540" alt="Settings, General"> <img src="docs/images/settings-speakers-en.png" width="540" alt="Settings, Speakers"> <img src="docs/images/settings-fixes-en.png" width="540" alt="Settings, Corrections"> <img src="docs/images/settings-recordings-en.png" width="540" alt="Settings, Recordings"></p>

</details>

## Requirements

- Apple Silicon Mac (arm64), macOS 14 or later.
- Command Line Tools for Xcode (`xcode-select --install`) with Swift 6.2. Xcode itself is **not**
  required.
- `cmake` (for example from Homebrew: `brew install cmake`) and `git`.
- 271 MB of disk for the small model (868 MB more for the large one, optional; 107 MB more for
  the speaker model when "Speakers" is switched on), plus the audio.cpp build tree in `.build-deps/`.

## Build

```bash
git clone <this repository> live-dictate && cd live-dictate
scripts/make-signing-cert.sh   # once, optional: a stable signing identity (see "Signing")
scripts/build-audiocpp.sh      # once: audio.cpp → .build-deps/AudioCpp.xcframework (several minutes)
./build.sh                     # → build/Live Dictate.app, also installed to /Applications (LIVE_DICTATE_INSTALL=0 skips)
open "build/Live Dictate.app"
scripts/test.sh                # unit tests + end-to-end streaming tests (when the model is downloaded)
```

The pure logic (`LiveDictateLogic`: what to type, the phrase ledger, the hotkey gesture, words → speakers) has no
C API and no Apple frameworks; on Linux, `swift test` builds and runs just that part (the manifest
leaves the macOS targets out there), for example in the `swift:6.2` Docker image.

### How the xcframework is made without Xcode

audio.cpp's own `scripts/build_xcframework.sh` is not used, for three reasons:

1. it calls `xcodebuild -create-xcframework`, which Command Line Tools does not have;
2. it merges `engine_runtime` + ggml but **not** `src/capi/audiocpp.cpp`, so the shipped
   `audiocpp.h` has no symbols behind it;
3. it looks for ggml under `build/external/ggml/`, while this tree builds it under `build/ggml/`.

`scripts/build-audiocpp.sh` fetches `amx-community/audio.cpp` at the tag **`amx-2026-12-02-97bf100`**,
commit **`dd52d2f1`** (full SHA in the script): the fork's `amx` branch rebased on upstream `97bf1005`
— GigaAM-v4 and Multilingual-v2, Nemotron 3 Diarization, GigaEdge TTS (upstream PR
[#1488](https://github.com/0xShug0/audio.cpp/pull/1488)) with bounded per-length graph caches (amx
commit `0c463295`, upstream PR [#1514](https://github.com/0xShug0/audio.cpp/pull/1514), merged 2 December 2026: a long Read
Aloud no longer grows by one graph per sentence length); the AMX paths it turns on by default exist
only on x86-64 Linux and change nothing on a Mac. **The pin is a tag plus a SHA** because the fork
rebases `amx`: an older commit drops off the branch, and the fork tags every rebase
(`amx-<date>-<base>`) so the commit stays reachable. The script fetches the tag (never the branch)
into `.build-deps/audio.cpp` and refuses to build if the tag no longer names the pinned SHA (a moved
tag must not change the build silently). It then configures CMake the way audio.cpp's script does plus
`AUDIOCPP_BUILD_C_API(_STATIC)=ON`, builds `audiocpp_static`, merges it with `engine_runtime`,
ggml (base/cpu/metal/blas), sentencepiece, cJSON and libyaml via `libtool -static`, and writes the
xcframework by hand: `Info.plist` + `macos-arm64/libAudioCpp.a` + `Headers/{audiocpp.h,
module.modulemap}`. SwiftPM consumes it as `.binaryTarget(path:)`; the module map links `c++`,
Accelerate, Foundation, Metal and MetalKit. `AUDIOCPP_MIRROR=/path/to/clone` fetches from a local
checkout instead of GitHub (with the tag, or with only the commit on some branch or tag);
`--fetch-only` stops after the checkout and its checks. The script stops if the clone is not
exactly at the pinned commit or has local changes.

Build choices:

- **Metal with `GGML_METAL_EMBED_LIBRARY=ON`** — the shader source is compiled at runtime, so no
  `metal` compiler is needed (Command Line Tools has none). Cost: see "Known issues".
- `AUDIOCPP_MODEL_SET=custom`, `AUDIOCPP_MODELS=gigaam_asr,nemotron_3_diar,gigaedge_tts` (recognition,
  the "Speakers" diarizer and the "Read Aloud" speech model; Silero VAD is always in the runtime).
  `gigaedge_tts` needs no extra static libraries (it is part of `engine_runtime`).
- `AUDIOCPP_DEPLOYMENT_BUILD=ON` — model specs compiled in, no `model_specs/` dir needed at runtime.
- `ENGINE_ENABLE_OPENMP=OFF` (AppleClang has none; avoids a libomp.dylib dependency), `ENGINE_ENABLE_ANE=OFF`.

### App icon

`Resources/AppIcon.icns` is drawn by code: `swift scripts/make-icon.swift` renders every iconset
size (16–1024 px) with CoreGraphics — a microphone and lines of text with a typing caret on the
macOS rounded-square body, with a simplified glyph at 16 and 32 px — and packs them with
`iconutil`. Edit the script and run it again to change the icon (`--preview DIR` also writes a
512 px and a 32 px PNG to look at), then `./build.sh`. Finder and Launchpad cache icons: if the
old one lingers, `touch "build/Live Dictate.app"` or move the app to another folder and back.

## First launch

The first launch opens the **Permissions** window (menu: **Permissions…**) — it opens by itself at
every launch until onboarding is complete:

- **Microphone** — "Allow…" shows the system prompt; "Open System Settings" if it was denied.
- **Accessibility** — needed for the global hotkey (a CGEventTap) and for typing text into other
  apps (synthetic key events carrying Unicode text). Add Live Dictate in System Settings › Privacy
  & Security › Accessibility and switch it on; the status refreshes live and the hotkey starts by
  itself once granted.
- **Recognition model** — one row: ✓ with the model's name when any recognition model is on disk
  (the selected one if it is there); otherwise a single prominent **Download GigaAM-v4 (271 MB)**
  with its progress and **Cancel** (and a failure or a resumable `.part` under it). Below:
  **Other models — Settings › Models**, which opens the Models tab (the large model, the speaker
  model, Delete). One model is enough: onboarding is complete once the microphone and
  Accessibility are granted and **at least one recognition model** is on disk (the speaker model
  does not count).

## Models

| | GigaAM-v4 (small, default) | GigaAM Multilingual-v2 (large) |
|---|---|---|
| Catalog id | `gigaam-v4` | `gigaam-multilingual-v2` |
| File | `gigaam-v4-rnnt-q8_0.gguf`, **271 MB** (270,912,032 bytes) | `gigaam-multilingual-v2-rnnt-q8_0.gguf`, **868 MB** (867,834,368 bytes) |
| Source | [`amx-community/GigaAM-v4-GGUF`](https://huggingface.co/amx-community/GigaAM-v4-GGUF) at revision `395373af` | [`audio-cpp/audio.cpp-gguf`](https://huggingface.co/audio-cpp/audio.cpp-gguf/tree/main/GigaAM-ASR-GGUF) at revision `6ce7ba8b` |
| SHA-256 | `14ad051b…be53` | `8f513253…9d3f` |
| Languages | Russian, English | 21: ru en kk ky uz be fr es ba ka hy ro tk az tg de it nl pl pt tt |
| Speed | fast | about 2× the compute (see the table above) |

The catalog (`ModelCatalog` in `LiveDictateLogic`) pins each file by URL revision, size and SHA-256.
Both are downloaded into `~/Library/Application Support/live-dictate/models/`, one file per model,
so they coexist. A download goes through `<file>.part`, resumes with an HTTP Range request, and is
checked for size and SHA-256 before it is moved into place; one download runs at a time.

**Settings › Models** lists every downloadable model in one list — GigaAM-v4, GigaAM
Multilingual-v2, Nemotron 3 Diarization (the speaker model, see "Speakers") and GigaEdge TTS (the
speech model with its two dictionaries, see "Read Aloud") — each with its size,
a one-line description, an *In use* / *Selected* badge and its state: downloaded, not downloaded,
downloading % (with a progress bar and **Cancel**), partly downloaded % (resumes), download failed.
Buttons: **Download** (disabled while another download runs), **Cancel**, **Use** (a downloaded
recognition model that is not the selected one) and **Delete…**, which asks for confirmation and
removes the file and any `.part` (`ModelStore.delete`). What a Delete does is decided first by
`ModelCatalog.deletion`:

- the **selected recognition model**: it is unloaded (queued on the engine queue before the file is
  unlinked; a load in flight is released after it and no longer makes the app ready) and the app is
  left in the "selected model missing" state — never switched to the other model; the confirmation
  says so;
- the **speaker model**: the loaded diarizer is freed and Speakers is switched off (left on, it
  would refuse every file for the missing model; switching it on again downloads it);
- the **speech model**: its GGUF, both dictionaries and their directory are removed and Read
  Aloud's loaded synthesizer is freed; refused while Read Aloud is synthesizing;
- **refused** (the button is disabled, with a tooltip) while that model downloads, while any
  dictation is recording (the loaded model may still be the previous selection), or while a
  recording is being re-transcribed with it.

**Selection.** Settings › Recognition › **Model** picks the model (default: GigaAM-v4; stored as
`modelID`). Changing it loads the new model and recreates the streaming session, the phrase-fix
session and the file-transcription session; the old model is freed first (a phrase re-check or a
file transcription already running keeps it until it returns; a phrase of the previous model is
never re-checked with the new one). A change made during a dictation waits until the dictation stops. If the selected model is not downloaded, Settings › Recognition says
"This model is not downloaded. Download it in Settings › Models." with **Go to Models**, which
selects that tab; the menu shows the same (with **Open Settings › Models…**), the hotkey only beeps, and file transcription is refused — the
other model is **never** used in its place. Exception, so that "download any one model" really is
enough on a fresh install: when a download finishes, the selected model is not on disk and the
downloaded one is the only model there, it becomes the selection.

**Language hint (Multilingual-v2 only).** Settings › Recognition › **Speech language**: Automatic
(the model's automatic language prior, no option sent), Russian + English (`ru-en`, equal weight),
or any of the 21 languages. It is passed as audio.cpp's `language` request option to dictation, the
phrase fix and file transcription, and applies from the next dictation (no new session). The picker
is hidden for GigaAM-v4, which has no language prior.

Menu: status (model not downloaded / loading / ready / recording / error), the selected model,
start/stop, a running download with its percentage and Cancel, **Transcribe a File…**,
**Read Aloud…**, **My Recordings…**, **Settings…**, **Permissions…**, Quit.

The menu-bar icon is a plain microphone (a template image, so it follows a light or dark menu
bar) and turns into a **white microphone on a red disc while the microphone is recording**. The
app has no Dock icon (`LSUIElement`); its app icon shows in Finder, Spotlight, Launchpad, the
Permissions window and the system's microphone prompt.

## Localization

The interface is in English and Russian. Every user-visible string (menu, Permissions,
Settings, Transcribe a File, status texts, errors shown to the user) goes through `L10n.tr(key)`
(`Sources/LiveDictate/L10n.swift`) with semantic keys; the tables are
`Sources/LiveDictate/Resources/{en,ru}.lproj/Localizable.strings`, declared as SwiftPM resources of
the app target (`defaultLocalization: "en"`). The microphone prompt
(`NSMicrophoneUsageDescription`) is localized by `Resources/{en,ru}.lproj/InfoPlist.strings`.
Model names and "Live Dictate" are not translated; logs stay English (user-facing problems carry an
English log text and a localized UI text, technical details such as C API messages pass through
as they are).

- **In the .app:** `./build.sh` copies `en.lproj` and `ru.lproj` (both tables) into
  `Contents/Resources/`, and `Info.plist` has `CFBundleDevelopmentRegion = en` and
  `CFBundleLocalizations = (en, ru)`.
- **Outside the .app** (`swift run`): the SwiftPM resource bundle `live-dictate_LiveDictate.bundle`
  next to the executable holds the same `.lproj` folders.
- **Language:** follows the system by default. Settings › General › **Language** (System /
  English / Русский) **applies immediately**, no relaunch: `L10n` reads the strings from the
  chosen `<lang>.lproj` directly through `Localizer` (`Sources/LiveDictateCore/Localizer.swift`)
  instead of relying on `Bundle.main`'s localization, which macOS fixes at launch. "System" follows
  the system-wide preferred languages, re-read when it is picked. Every view observes `AppSettings`,
  whose `interfaceLanguage` switches `L10n` before they re-render, so the menu, Permissions,
  Settings and Transcribe a File update in place (a file transcription result stays); window titles
  are re-set, and the windows and the menu get the matching `\.locale` for SwiftUI's own strings.
  What the app tells the user is kept as values (`Problem`, load times, download errors), not as
  translated text, so errors already shown switch too. Numbers in UI strings are formatted for the
  UI language (`1,5 с` / `1.5 s`). The setting also writes the app's own `AppleLanguages` (System
  removes it), for what macOS localizes itself: the microphone prompt, the Open panel and standard
  text menus follow it from the next launch. A `-AppleLanguages` launch argument decides the
  language at launch (it wins over the stored setting); a later change in Settings applies as usual.
- **Check:** `"build/Live Dictate.app/Contents/MacOS/live-dictate" --l10n-check -AppleLanguages '(ru)'`
  prints the container bundle, the language in use and a few strings, then exits without starting
  the app (safe next to a running copy); add `--l10n-switch` to also switch to the other language
  and back to System, as Settings does. `LocalizationTests` check that both tables have the same
  keys and format specifiers, that every key used in `Sources/LiveDictate` exists and none is
  unused, and that the Russian table resolves through a `Bundle`; `LocalizerTests` check an explicit
  choice, "System" against given preferences, switching back and forth, and number formatting.

## Signing

macOS ties the Microphone and Accessibility grants to the bundle id
(`io.github.amx-community.live-dictate`) **and** the code signature.

- `scripts/make-signing-cert.sh` (run once) creates a self-signed code-signing identity
  `live-dictate-dev` in your login keychain. It does not need to be trusted and needs no sudo; it
  may ask for your login keychain password once. `./build.sh` signs with it when it exists, and
  the grants then survive rebuilds.
- Without it, `./build.sh` signs ad-hoc (`codesign -s -`) and prints a warning: every rebuild is a
  new identity to macOS, so it asks for Microphone and Accessibility again after each build (an old
  Accessibility entry may linger and not work: remove it and add the app again).

`LIVE_DICTATE_SIGN_IDENTITY=<name>` makes both scripts use another identity name. No certificates
or keys are stored in this repository.

## Settings

Stored in UserDefaults (domain `io.github.amx-community.live-dictate`).

The Settings window (menu › **Settings…**, ⌘,) has toolbar tabs, as the system's own Settings windows
do: **General**, **Recognition**, **Models**, **Speakers**, **Corrections**, **Recordings**. The window takes the height of the
selected tab, its title is the tab's name, and it opens on the tab shown last (`settingsTab`). The
"Recordings are off" banner of My Recordings opens it on Recordings. Each tab fits a 13" screen in
both languages; on a shorter screen a tab scrolls.

| Tab | Setting | Default | Notes |
|---|---|---|---|
| General | Hotkey | F12 | F1–F19 (swallowed; ⌘/⌃/⌥+F-key passes through), or a clean tap of Right ⌥ / Right ⌘ (observed only) |
| General | Mode | Toggle | or Hold to talk |
| General | Space between dictations | on | types a space before a dictation when the previous one went into the same app and did not end in whitespace |
| General | Interface language | System | System / English / Русский — applies immediately; what macOS shows itself (microphone prompt, Open panel) follows after a relaunch |
| Recognition | Model | GigaAM-v4 | or GigaAM Multilingual-v2 (see "Models"); loads the model and recreates every session; refused, never substituted, when not downloaded |
| Recognition | Speech language | Automatic | Multilingual-v2 only: Automatic, Russian + English, or one of its 21 languages; applies from the next dictation |
| Recognition | Dictation runs on | CPU | CPU (recommended) or GPU (Metal): the streaming session and its end-of-phrase VAD; recreates the session (after a dictation in progress). Default CPU for everyone, existing users included — see "Dictation backend" |
| Recognition | Live typing (the future context) | 160 ms | 160 / 320 / 640 — a larger chunk costs less compute, but text arrives later; recreates the session. **No streaming**: the utterance is recognized as a whole when the dictation ends (see "No streaming"); from the next dictation |
| Recognition | End-of-phrase pause | 500 ms | Silero streaming VAD; 0 = off — recreates the session |
| Recognition | Output | e2e | e2e (punctuation, capitals) or raw — recreates the session |
| Recognition | Hotwords | empty | comma-separated words the decoder should favour; applies from the next dictation |
| Models | — | — | every downloadable model: Download / Cancel / Use / Delete… (see "Models") |
| Speakers | Speakers (who said what) in Transcribe a File | off | see "Speakers"; the first switch-on downloads the speaker model (107 MB); also a checkbox in the Transcribe a File window (the same setting); off frees the model; below it, the speaker model's state and **Go to Models** (downloading or deleting it is done there) |
| Corrections | Fix each phrase when you pause (offline re-check) | **on** | see "Phrase fix"; applies from the next phrase |
| Recordings | Keep recordings (last 100) | **off** | see "My Recordings"; turning it on applies from the next dictation; turning it off also drops the dictation in progress and keeps the existing ones (Settings › Recordings › Delete All Recordings… removes them) |

The hotkey's up/down state is read from the key itself, never toggled (`HotkeyState`): a
modifier's device-dependent bit in the flags of **its own** flagsChanged event (Right ⌘ 0x10, Right
⌥ 0x40 — Left ⌘/⌥ have other bits and never trigger; another modifier's event, possibly posted by
another app with untrustworthy bits, only counts as other input), an F-key's keyDown/keyUp
(auto-repeat ignored). When the tap is installed or macOS re-enables it after disabling it
(`tapDisabledByTimeout`/`ByUserInput`), the app reads the key's current state (the same device bit
from `CGEventSource.flagsState`, `keyState` for an F-key): a key already held (the app launched
with Right ⌘ down) is ignored until it is released, and that release neither starts nor toggles a
dictation; a key-up lost while the tap was off ends a hold-to-talk dictation.

The tabs are AppKit's toolbar-style `NSTabViewController` with one SwiftUI pane per tab
(`Sources/LiveDictate/SettingsWindow.swift`): a SwiftUI `TabView` gets that look only in a SwiftUI
`Settings` scene, and the app's windows are plain `NSWindow`s (they come to the front reliably from
the menu bar of an app without a Dock icon). A new tab is one `SettingsTab` case (in
`LiveDictateLogic`, where a test pins the toolbar order) plus its label, SF Symbol and view in
`SettingsWindow.swift`.

A session-changing setting or a model change made during a dictation is applied after it stops.

### Dictation backend

Live dictation (the streaming session and its Silero end-of-phrase VAD) runs on the **CPU by
default**: measured on an M1 without Low Power Mode, GigaAM-v4 streaming on the CPU has RTF 0.062
against 0.113 on Metal, its text lags 21 ms behind the audio against 30 ms (p50), it draws about the
same power (+183 against +256 mW); Multilingual-v2 streams at RTF 0.19 against 0.22. (The phrase-fix
session is made on Metal at load either way, so the first launch from a new app path still pays the
Metal compile, ~18 s, before the first dictation can start.) Settings › Recognition › **Dictation runs on**
switches it to the GPU (Metal), which takes load off the processor; the change recreates the
session (after a dictation in progress). A kept recording stores the backend it ran on
(`settings.backend`), and replaying it (the probe's `replay`, a streaming re-transcription in My
Recordings) uses that backend unless `--backend` asks for another.

Batch work stays on Metal, where it takes 4–13× less energy: Transcribe a File, `asr`, Speakers,
Read Aloud, an offline re-transcription — and the **phrase fix**, measured
(`live-dictate-probe phrase-bench`, M1 on AC power, warm sessions, 4 CPU threads, median of 7 runs;
1–10 s clips: our TTS in Russian and audio.cpp's English sample):

| Phrase (no VAD, as a phrase fix runs) | 0.96 s | 2.4 s | 3 s | 5.1 s | 6 s | 6.8 s | 7.6 s | 10 s | all eight |
|---|---|---|---|---|---|---|---|---|---|
| Metal | 36 ms | 64 ms | 72 ms | 119 ms | 119 ms | 165 ms | 170 ms | 197 ms | **942 ms** |
| CPU | 27 ms | 69 ms | 84 ms | 158 ms | 156 ms | 192 ms | 207 ms | 260 ms | 1152 ms |

Metal is faster for every phrase but the shortest, and it leaves the CPU to the stream that goes on
while a fix runs, so phrase fixes run on Metal whatever the dictation setting.

### No streaming

The fourth option of **Live typing**, **No streaming** («Без стрима»): the phrase is recognized as a
whole when you finish dictating (release the key, or press it again in toggle mode). No live text,
but no stray words from noise and better punctuation in long phrases — for when you are not looking
at the screen.

- While dictating, only the audio is collected (no streaming run), and the menu-bar icon shows the
  recording. **The in-field indicator described below is switched off** (`DictationIndicator.inFieldEnabled`,
  not in Settings): tried in Telegram, typing «🎤» opens the emoji suggestion pop-up and the indicator
  is not removed, and there is no reliable way to remove it across apps. The rest of this list
  describes the code that stays for a better indicator.
- With it on, «🎤» is typed into the focused
  field as the sign that the microphone is on — but only into an **editable text element**, checked
  through Accessibility (a text field, text area, combo or search field, or an element whose value
  and selection can be set; never a password field), and only with **Secure Event Input** off. A
  message list, a calendar, a field that is not text: no indicator (the menu-bar icon shows the
  recording). «🎤» (U+1F3A4) is one code point with emoji presentation, so one Delete removes it in
  every editor; «🎙️» needs a variation selector (U+1F399 U+FE0F) that editors deleting by code
  point would leave behind.
- Every Accessibility call waits at most 0.25 s for the app (`AXUIElementSetMessagingTimeout`, on
  the system-wide element and on each element): a hung or busy app reads as "cannot tell", so no
  indicator and no Delete, and the main thread with the event tap is not held up.
- In a terminal (the list in "Phrase fix": iTerm2, Terminal, Ghostty, kitty, WezTerm, Alacritty,
  Warp, Hyper) the focus is always its text input and its Accessibility caret is the terminal's
  cursor, so the indicator follows the **terminal rule** instead: it is typed whenever Secure Event
  Input is off, and removed with one Delete when the same app is in front, no key was pressed and no
  mouse button clicked since (the event tap running), and Secure Event Input is still off — no
  Accessibility checks, no read-back. A full-screen program in a command mode (vim's normal mode,
  `less`) receives «🎤» and that Delete like any typed text — as it receives the dictated text
  itself. The recording's focus snapshot says "terminal rule".
- A moment after typing it, the app reads the field back (its selected range and the characters
  before the caret). If Accessibility tells nothing there (no caret, no text: some Electron apps), or
  its text can be read but does not end with «🎤» (it did not land, or the caret is elsewhere), that
  app gets no indicator for the rest of the session.
- On release the menu-bar icon shows "Recognizing…", and the whole utterance gets one offline pass
  (`WholeUtterance`: Silero VAD chunking, the Output setting, hotwords and the language hint) on the
  dictation backend. CPU is the faster one here: Silero runs cheaply on it (`phrase-bench` with VAD
  on: 1259 against 1726 ms for the eight 1–10 s clips; 0.97 / 1.92 / 6.1 s against 1.80 / 3.26 /
  10.3 s for 30 / 60 / 180 s of speech). One recognition at a time: while one runs the hotkey only
  beeps, and a model switch waits for it.
- **A Delete is pressed only when it provably removes our «🎤»**: the same app and the same focused
  element (by Accessibility identity), «🎤» read right before the caret with nothing selected (and
  the caret where it was after typing it, when that was read), no key press or click from anyone
  else since (a disabled event tap counts as one), and Secure Event Input off. Anything else — the
  field cannot be read, the user clicked or typed, focus moved — leaves it alone and the text is
  typed after it: a stray «🎤» is acceptable, a deleted character or message is not. The same rule
  holds for an empty result, a failed recognition and quitting the app. If another app is in front,
  nothing is typed or deleted there: the menu shows "Not typed (another app came to the front): …"
  and the recording keeps the text.
- Then the text is typed at once (with the space between dictations).
- The phrase fix of streaming dictation deletes nothing while Secure Event Input is on, either.
- A dictation stops by itself at 30 minutes (the longest kept), with a message in the menu, and its
  text is typed as usual.
- Memory: each GigaAM-v4 session holds about 270 MB (`live-dictate-probe session-memory`: streaming
  +278 MB, the no-streaming offline session +258 MB, the Metal phrase-fix session +264 MB, the same
  on CPU and Metal). In this mode only the offline session is kept: the streaming and phrase-fix
  sessions are released, and made again (warm) when you switch back to a streaming option — after
  a dictation in progress.
- A kept recording says `"streaming": false` in its settings; `finalText` is the offline text,
  `phrases` its one phrase (fix "not checked": it is already the offline text), `typed_characters`
  and `backspaces` what was typed and deleted. A dictation with no text is kept (a missed
  recognition), and a failed one too, with the error in `failure` and the audio for a re-run. The
  probe's `replay` runs such a recording's offline pass again on the recorded backend and compares
  the text; a streaming re-run in My Recordings is recorded as a streaming one.
- **Diagnostics.** To learn what real apps report, each phrase fix (in `phrases[].fix.focus`) and
  each no-streaming dictation (`focus`) keeps a snapshot in record.json — the app's bundle id, the
  focused element's role and subrole, whether it is editable, its value settable, its text readable,
  whether the text before the caret ended with ours, the role typed into, whether it was the same
  element, and the decision with its reason. Roles and booleans only, never text. The probe's
  `replay` prints them. Dictating once into iTerm2, VS Code or Telegram with My Recordings on tells
  what each reports.
- Not tried by the build that added this (no GUI was run): which apps report their caret and text
  through Accessibility. It is written against the documented attributes, which native Cocoa text
  (TextEdit, Notes, Mail's compose window, Messages) and the text fields of Safari and Chrome
  provide; terminals and Electron apps vary.

### Transcribe a file (offline)

"Transcribe a file…" takes a dropped or chosen file (anything AVFoundation reads: wav, m4a, mp3,
aiff, caf, flac), decodes it to 16 kHz mono, runs a full-context offline session with Silero VAD
chunking and timestamps, and shows `[mm:ss.s – mm:ss.s] text` segments (optionally per-word times
and confidences) with a Copy button. It uses its own session on its own queue, so a long file does
not block dictation. The whole file is decoded into memory (about 230 MB of floats per hour of
audio).

### Speakers (who said what)

With **Speakers (who said what)** on (a checkbox in the Transcribe a File window, the same setting
as Settings › Speakers; off by default), a transcribed file is shown as replicas:

```
[00:38] B: они без словаря работают.
[00:39] A: Они работают без словаря, но они работают на правилах, свойственных языку
[00:43] B: под конкрет.
[00:44] A: У каждого языка свой, свои алгоритмы стемминга. Они очень быстрые, потому что …
```

- **Model.** [NVIDIA Nemotron 3 Diarization](https://huggingface.co/nvidia/Nemotron-3-Diarization)
  (Streaming Sortformer), audio.cpp family `nemotron_3_diar`, task `diar`, as audio.cpp's GGUF
  [`audio-cpp/Nemotron-3-Diarization-GGUF`](https://huggingface.co/audio-cpp/Nemotron-3-Diarization-GGUF):
  `nemotron-3-diarization-q8_0.gguf`, **107 MB** (106,675,136 bytes), revision `647d39fe`, SHA-256
  `9a737455…6d0b` (`ModelCatalog.diarization`). License OpenMDW-1.1 (see "Licenses"). It works on
  the sound alone, in any language, and tells **up to 8 voices** apart, numbered in order of first
  appearance; it does not know who they are. The upstream card warns that Q8_0 is not exactly
  BF16: on their 311 s test it moved boundaries over 1.2 % of the timeline (BF16 is 199 MB).
- **Download.** The model is not in the recognition list (never offered for dictation, not needed
  for onboarding). It is downloaded the first time Speakers is switched on, by the same
  `ModelDownloader` as the recognition models (into the same models directory, `.part` + resume,
  size and SHA-256 checked), with its state, progress and Download / Cancel under the checkbox of
  the Transcribe a File window and in Settings › Models (Settings › Speakers shows its state and
  **Go to Models**); if another download is running, it starts after it. **Delete…** in Settings ›
  Models removes it, frees the loaded diarizer and switches Speakers off. A cancelled or failed download
  is not retried by itself (the Download button, or switching Speakers off and on, retries), and
  only that switch-on queues it: Speakers left on from an earlier run never starts the 107 MB
  download by itself (not at launch, not after another model's download). A
  file dropped while the model is missing is refused with a message.
- **Run.** After the file is transcribed (as above), the same offline queue loads the model once
  (`Diarizer`, its own registry, model and session on Metal) and diarizes the decoded samples.
  Switching Speakers off frees it. The C API returns the result as **speaker turns**
  (`audiocpp_result_speaker_turn`: start/end sample at 16 kHz, `speaker_0` … `speaker_7`, mean
  activity probability); turns of different voices may overlap. No audio.cpp patch is needed.
- **Streaming session, not one offline run.** An offline `session_run` builds features and
  pre-encodes the whole file in one graph, so its memory grows with the length (on a CPU: 0.39 GB
  for 5 min, 2.3 GB for 40 min, 2.9 GB for 50 min, 5.5 GB for 98 min). `Diarizer` therefore
  pushes the file through a **streaming** session in the model's own chunks (27.2 s, the default
  `very_high` profile = the offline geometry) and takes all turns from `audiocpp_stream_finish`:
  the turns are the same as offline (start, end and voice identical on 27 s, 5, 40, 50 and 98 min;
  confidences within 1e-4), and the peak stays at 0.2–0.7 GB for 5–50 min (0.85 GB for 98 min,
  which includes the 375 MB of samples). `live-dictate-probe diarize --diar-mode offline` runs the
  other way for comparison.
- **Words → speakers** (`SpeakerAttribution` in `LiveDictateLogic`, unit-tested): each GigaAM word
  goes to the voice whose turns overlap it the longest (a tie: the voice that appeared first). A
  word outside every turn stays with the previous word's voice inside a sentence (pause ≤ 1 s),
  otherwise goes to a turn starting within 1 s after it, otherwise to the nearest turn. Up to two
  words after a sentence end that precede a change of voice go to the new voice (word times drift;
  the idea and the numbers come from our earlier diarization pipeline). A run of another voice shorter
  than **0.3 s** between two runs of one voice does not split the replica. Consecutive words of
  one voice are one replica, with the time of its first word; voices are labelled A, B, … in order
  of their first word. One voice found: the usual segments are shown, with a note.
- **Output.** The replicas in the window and on Copy; "Words" still adds the word lines. The app
  has no file export, so there is no SRT/JSON (the replicas carry start, end, speaker and text if
  one is added).

Measured on Linux (lab VM, Xeon Gold 5412U shared with other jobs, CPU backend, Q8_0, AMX off — a
rough check, not a benchmark; **Metal on a Mac is not measured yet**):

| File | Voices found | Diarization, 8 threads (streaming) | Peak RSS streaming | Peak RSS one offline run |
|---|---|---|---|---|
| 27 s, AMI meeting excerpt | 3 | 0.6 s | 0.16 GB | — |
| 5 min, two-person IT talk (ru) | 2 | 7 s | 0.22 GB | 0.39 GB |
| 40 min, AMI TS3007c (en, 4 people) | 4 | 51 s | 0.57 GB | 2.3 GB |
| 50 min, YouTube report with interviews (ru) | 8 | 61 s | 0.68 GB | 2.9 GB |
| 98 min, IT podcast, two people (ru) | 2 | 192 s | 0.85 GB | 5.5 GB |

The speed is about 2–4 % of real time on 8 threads (the same order as GigaAM-v4 offline on that CPU,
2.2 %); 4 and 8 threads give identical turns. On the 40-min AMI meeting the words land on the
speaker of the AMI manual annotation for **91.7 %** of GigaAM's words (after mapping voices to
participants one to one; a crude check, not DER); the smoothing above makes 127 replicas instead
of 195 for −0.2 points.

Limits: at most 8 voices (a ninth is not reported as a voice of its own; not tested); when two
people talk at once, each word still goes to one of them; short replies ("yes", "угу") under 0.3 s inside someone's replica are
folded into it; a voice heard briefly (a quote, an ad, a video insert) gets its own letter; the
labels are per file (A in one file is not A in another); the whole file is decoded into memory
first (as for transcription).

### Read Aloud (text to speech)

**Read Aloud…** in the menu opens a window that speaks Russian text on this Mac with
[GigaEdge TTS](https://huggingface.co/ai-sage/GigaEdge-Models) (audio.cpp family `gigaedge_tts`,
task `tts`, mode `offline`, **Metal**). The text comes from a file dropped on the window or chosen
with **Open…** — `.txt` (UTF-8; another encoding is refused, not misread), `.rtf`, `.docx`, `.odt`
(read as plain text through `NSAttributedString`, `DocumentText` in `LiveDictateCore`, off the main
thread; any other file type is refused) — or is typed or pasted into the editor. **Voice**: Female (`voice_1`) or Male (`voice_2`), the `voice_id`
request option (stored as `speechVoice`). **Read Aloud** (⌘↩) starts, **Stop** (⌘.) stops,
**Pause**/**Resume** pause the playback (synthesis goes on).

- The text is split into sentences by `SentenceSplitter` (`LiveDictateLogic`, unit-tested): `.` `!`
  `?` `…` and runs of them, line breaks (hard-wrapped lines are joined; a line-end hyphen is kept,
  «по-»/«русски» → «по-русски»), paragraphs; not at `3.5`, `т.е.`, initials, «т. е.», «ул.», «см.»,
  «стр.», list numbers «1.»; at «в 1999 г. Потом», «в XIX в. Тогда»; a sentence over 300
  characters is cut at its last `, ; : —` under the cap, else at a space. Splitting is linear (a
  text without punctuation included) and runs on the synthesis queue, not the main thread. Each
  sentence is one `session_run` on one session, reused, on a background queue; it is scheduled on an
  `AVAudioPlayerNode` as soon as it is ready, so the first sentence plays while the rest are
  synthesized. Synthesis stays at most 60 s of audio ahead of playback (a paused playback holds it). The window shows "Sentence i of n", how many are synthesized, the sentence playing,
  and the synthesis time against the speech (RTF) with the model's load and session times.
- The model puts its own pauses only between the sentences of one request, never after the last,
  so the app adds them: 500 ms after a sentence or a line, 150 ms after a cut at a clause mark,
  900 ms after a paragraph (the model's own values for the first two).
- **Stop** silences the playback at once and stops the synthesis after the sentence in flight (a
  `session_run` cannot be interrupted). A sentence the model refuses (`AUDIOCPP_ERR_INVALID_ARGUMENT`,
  e.g. nothing to speak in it) is skipped and counted; any other error stops the run and is shown in
  the window as audio.cpp reports it (a failure to create the Metal session included), and the next
  run creates the session anew.
- **Save M4A…** (AAC, 64 kbit/s) / **Save WAV…** (16-bit PCM) write the run's audio, 24 kHz mono,
  with the pauses: all of it once the run is done, what is synthesized so far before that. The run's
  audio is not kept in memory: it is spooled as raw float samples to a file in the temporary folder
  (`live-dictate-read-aloud-*.f32`, about 345 MB of disk per hour of speech), which the next run,
  closing the window and quitting delete (and the next launch, if the app was killed). Save writes
  to a temporary file in the system's "item replacement" folder on the target's volume and replaces
  the target only when it is complete; quitting during a Save removes that file and leaves the target.
- Closing the window stops reading and frees the model and the run's audio; the text stays.
- **The model** (catalog id `gigaedge-tts`): `gigaedge-tts-f16.gguf`, **208 MB** (207,949,472 bytes)
  from [`amx-community/GigaEdge-TTS-GGUF`](https://huggingface.co/amx-community/GigaEdge-TTS-GGUF)
  at revision `77a0cda3`, SHA-256 `0017363f…d770`; MIT. The GGUF does not carry the two **CC BY-SA
  4.0** dictionaries of the text stage (`yo.dict` for 'ё', `morph.dict` for the agreement of numbers
  with nouns; 732 KB and 3.5 MB): they are downloaded with the model, from the original
  [`ai-sage/GigaEdge-Models`](https://huggingface.co/ai-sage/GigaEdge-Models/tree/main/tts/model/text/ru)
  at revision `d73a095e` (`tts/model/text/ru/`), each checked by size and SHA-256, into
  `models/gigaedge-tts-text-ru/`, and passed as the session option `gigaedge_tts.text_data_path`. They
  are never bundled in the app or stored in this repository. Model and dictionaries are one entry in
  Settings › Models (212 MB together; downloaded one file after another, deleted together); the
  window offers **Download** while they are missing.
- The 24 kHz output is what the model produces; the app does not resample it.

#### Markdown

With **Markdown** checked (it is checked when a `.md` or `.markdown` file is opened and unchecked for
other files; for typed or pasted text it stays as you set it, and it is not a setting), the text is
read as Markdown (`MarkdownSpeech` in `LiveDictateLogic`, unit-tested). The editor keeps the
original text: only what is spoken is converted, and "Sentence i of n" counts the spoken sentences.
`live-dictate say` does the same for `-f file.md` / `.markdown`, and `--markdown` / `--no-markdown`
override that rule (a message or standard input is plain text unless `--markdown`). The phrases are
Russian whatever the interface language, since the voice is Russian:

- Headings (`#`…`######`, setext `===`/`---`): the text as a sentence of its own, with a paragraph
  pause before and after. Thematic breaks (`---`, `***`): a paragraph pause.
- Ordered lists: «Далее список.», then «Пункт 3: …» with the list's own numbers. Unordered lists:
  «Далее список из N пунктов.» («из 1 пункта», «из 21 пункта»; top-level items), then each item.
  Nested items (indented by spaces or tabs): «Подпункт 1: …» or «Подпункт: …». Task items «сделано:
  …» / «не сделано: …». Each item is a sentence of its own (a period is added when it has no end
  mark); what else is inside an item (more paragraphs, a quote, code) is Markdown of its own, read
  after it. As in CommonMark, only `1.` (or a bullet) can start a
  list in the middle of a paragraph: a hard-wrapped «…в\n1999. Год…» stays text.
- Emphasis and strikethrough (CommonMark's delimiter runs and flanking rules: `*args, **kwargs` stays
  as it is, `**a *b***` is "a b") and inline code: their text (`README.md` stays as it is). Two
  deviations, for speech: `*` between digits (`2*3*4`) and `_` runs followed by `.` and a letter
  (`__init__.py`) stay as written.
- Links: their text. `<https://…>` and bare URLs (parentheses inside them included): «ссылка» (a mail
  autolink «адрес почты»). Images and `<img alt>`: «Рисунок: alt.» or «Рисунок.». Reference links
  (`[text][label]`, `[label][]`, `[label]`) are read as their text when the label is defined (in a
  quote too) and stay as written otherwise (`matrix[i][j]`); definitions are dropped.
- Code blocks (fenced or indented, also inside a list item): «Далее фрагмент кода, пропускаю.»
- Tables (a delimiter row with as many cells as the header): «Далее таблица из N строк.», then each
  row as «Колонка — значение, …»; a table without rows: «Далее таблица.» and its header. `\|` in a
  cell is a pipe.
- Quotes: «Цитата: » before their first block; what is inside is Markdown too (headings, lists, code).
- HTML: tags of known elements are stripped, their text kept (block tags such as `<p>`, `<td>`,
  `<summary>` leave a space between words); other words in angle brackets (`<Enter>`, `Vec<u8>`) are
  read as text. A comment, `<style>` or `<script>` that starts a line hides everything up to its end;
  elsewhere in a line one that closes on the same line is removed, and an unclosed one loses only its
  opening — never the rest of the document. Nothing inside code is touched. YAML front matter (with
  `key:` lines) and TOML (`+++`) are dropped. A backslash at the end of a line (a hard break) is a
  space. Footnote references are dropped and the footnotes read at the end, each as
  «Примечание 1: …». Backslash escapes and HTML entities are decoded.

The blocks reach the splitter as paragraphs (a 900 ms pause between them), and list items and
table rows as lines (500 ms). The conversion is linear in the size of the text: about 0.2–0.8 s
per MB in a release build, whatever the input (unmatched delimiters, brackets, long lines, many short
lines); 40,000 random documents of Markdown fragments and 66 adversarial files ran without a crash on a
512 KB stack. Nesting past 16 quote levels or 32 link levels is read flat instead of recursed into, and
the app and `say` run the conversion on a thread with a 16 MB stack.

### My Recordings

When something is mis-recognised (say, «Okay» typed on silence or noise), the audio and what the app
did with it are what is needed to understand and tune it. With Settings › Recordings › **Keep
recordings (last 100)** on (it is **off** by default), each dictation is kept on disk:

```
~/Library/Application Support/live-dictate/recordings/   (0700)
  20261201-153012-345-a1b2c3/                             (0700; UTC time to the ms + 6 random hex digits)
    audio.wav                                             (0600)
    record.json                                           (0600)
```

- `audio.wav` is the dictation exactly as it was pushed into the stream, start to stop: 16 kHz mono,
  16-bit PCM (the stream gets 32-bit floats, so a replay's input equals the original up to 16-bit
  rounding). A dictation longer than 30 minutes keeps its first 30 minutes (`audio.truncated`).
- `record.json` (`schema_version` 1, snake_case keys): `created_at`, `duration_seconds`, the app version,
  build and git commit (`build.sh` stamps `LDGitCommit` into Info.plist) and the audio.cpp version; the
  model (catalog id, file, pinned SHA-256); the settings of the session and the request (`future_context_ms`,
  `endpoint_silence_ms`, `head`, `hotwords`, `language`, `vad_enabled`, `fix_phrases`, `backend`,
  `return_timestamps`); the frontmost app's **bundle id only** (no window titles); the text as typed
  (`typed_text`: the screen after every phrase correction, with the separator), the stream's text, the
  final transcript, divergence, typed-character and Delete counts, the finish tail that was not
  typed (`dropped_tail`, see "Design: what gets typed"); every stream **delta** with the
  audio position (samples) where it came out; the **voice-activity** events (speech start with
  Silero's probability, phrase ends, in samples); the stream's **words** with sample ranges and
  confidence; the **phrases** as they were (sample range in the WAV, lead, stream text, screen text,
  the offline re-check's text and whether the fix was applied, skipped and why, not checked, or
  failed, with Delete/typed counts and the re-check's timing); and `retranscriptions`, appended by
  later re-runs (model, mode, settings, text, words with confidence, phrases for a streaming re-run,
  timings, `created_at`).
- Words: every dictation's stream is started with `return_timestamps=true` (the finish tail is
  judged by word confidence; no other request change; measured: no difference in push time or RTF). GigaAM publishes cumulative word lists
  on events, and `audiocpp_stream_finish`'s result holds all of them with confidence, which is what
  is stored. With the e2e head the words are the decoder's pieces, so numbers may read as words
  ("Twenty two thousand…") where the text has digits. Voice-activity events carry Silero's
  probability for a speech start; a phrase end has none.
- Writing: the engine queue only appends each pushed 20 ms packet (as Int16), the deltas and the
  events; at stop the main thread adds the ledger and each phrase-fix outcome, and the files are
  written on the recordings' own queue (temporary file + rename, mode 0600). A re-check still
  running at stop is `pending`, and `record.json` is rewritten when it returns. After the 101st
  recording is saved, the oldest is deleted. A failed write is logged (ids, lengths and reasons only,
  never the text) and never affects dictation.

**My Recordings…** (menu) lists them in a table, newest first: date and time, length, model, app
(its name in the interface language; the last part of the bundle id when the app is not on this
Mac) and the first words. The buttons above the text: **▶ Play** / **■ Stop** (the WAV on the
default output, one recording at a time; it stops when another recording is selected, the
recording is deleted, a re-transcription or a dictation starts — the microphone must not hear it —
or the window closes), **Save Audio…** (copies the WAV), **Show in Finder** and **Delete**
(confirmed); the last three are also on right-click. On the right: the
typed text and every re-transcription (model, mode, date), each with a **Copy** button, and the
phrases with their stream and offline text and fix status. **Re-transcribe** takes a model
(either catalog model; one that is not downloaded is disabled, with the hint to download it in
Settings › Models and a **Go to Models** button) and a mode: **Offline** (the whole recording with full context and VAD
chunking, as Transcribe a File) or **Streaming** (the recording streamed again with its saved
settings, the phrase fix replayed when it was on). The result is appended to the record.
It runs on its own queue with its own sessions, freed afterwards, and never touches the dictation's
sessions: with the model that dictation has loaded it shares that model (its sessions are created
on the engine queue, like the phrase-fix and file sessions); with the other model it loads it for
the run and releases it after. Cancel stops a streaming re-run at the next packet; an offline run
cannot be interrupted, so Cancel drops its result.

Privacy: the recordings are the user's own voice. They stay on this Mac (nothing is uploaded),
readable by the user only, are off by default, and are deleted one by one in the window, all at
once with Settings › Recordings › **Delete All Recordings…**, or by removing the folder above.

## Design: what gets typed

GigaAM-v4 streaming in audio.cpp publishes `partial_text` as **deltas** of a running transcript,
not snapshots. The transcript is `committed segments + " " + decode(current tokens)` with a greedy
RNN-T decoder whose tokens are final once emitted; an endpoint moves the current segment into
`committed` with the same separator. So the transcript only grows, and **every delta is typed
immediately**; the stream itself never needs a backspace (the only backspaces come from the
phrase fix below).

One exception: text that the model decodes only when the stream ends (the audio after the last
chunk boundary) does not arrive as a delta; `audiocpp_stream_finish` returns it in the final result.
`TypingPlan` therefore types `final − streamed text` at stop (byte-wise prefix check). If the final
text ever did not start with the streamed text, it types nothing more and reports the divergence in
the menu rather than backspacing in someone else's app. The check compares stream with stream, so
phrase corrections on screen do not affect it. The integration test asserts `streamed == final` at
all three chunk sizes.

**A finish tail with no speech is not typed** (`FinishTail`). After a Silero endpoint the decoder
restarts, and `audiocpp_stream_finish` decodes the near-silence between that endpoint and the key
release from the fresh state; it often "hears" a word there («Right.», «Шахман.», «0.», confidence
0.06–0.25; hotwords make it more frequent, and a short tap on noise does the same). The app follows
the voice-activity events in order: if the VAD reported no speech start after the last endpoint (or
none in the whole dictation), the finish's text is not typed and that phrase is not re-checked (its
offline run hallucinates the same word). `record.json` keeps it as `dropped_tail` (text, the highest
word confidence, reason). A real word after a pause is kept: Silero reports its speech start within
about 0.1 s, before the release. Two cases keep the tail whatever the VAD says:

- it **continues the last streamed word** (the stream typed «Провер», the finish adds «ка.»): after
  an endpoint GigaAM starts the new segment with a space, so a hallucinated tail always has one;
- the VAD is **deaf**: no speech start in the whole dictation, yet the stream typed text (quiet
  speech or a distant microphone; Silero never fires there). Its silence is no evidence, so the
  tail is judged by confidence as below, and the phrases are re-checked.

With the end-of-phrase pause off (no VAD), or a deaf one, a finish tail is dropped only when every
word of it is below 0.3 confidence; punctuation alone («.») has no confidence of its own and is
kept. One more case is judged by confidence, more strictly: the VAD reported **no event at all** and
**nothing was streamed** — a quiet one-word dictation that fits entirely in the finish («Проверка.»,
«Так.»). Such a tail is kept when its **highest word confidence is at least 0.6** (the confidence
`dropped_tail` reports). Measured on real dictations at −12…−20 dB: real one-word
dictations 0.69–0.99, hallucinations with no VAD event at most 0.52 (noise taps 0.16–0.28, «Right.»
0.52); the threshold recovers 18 of 19 such dictations that were being lost. Word confidences come
from `return_timestamps=true`, which every dictation now asks for (without them there is no
evidence, and such a tail is dropped). Whenever a tail is dropped, its phrase is not re-checked, so
the fix cannot type it again. The bug is described for upstream in `docs/upstream-bugs.md`.

### Phrase fix (offline re-check at each pause)

Streaming has no future context, so it makes more mistakes than offline recognition of the same
audio (GigaAM-v4 q8_0 at 320 ms, WER: FLEURS ru 6.3 % stream vs 4.7 % offline, LibriSpeech-other
5.8 % vs 4.4 %). Seeing a mistake while dictating, people tend to say the phrase again; the fix
corrects it as soon as you pause instead.

- **When.** The stream closes a phrase at an endpoint: Silero VAD saw the end-of-phrase pause
  (500 ms by default). The C API reports it as a `SPEECH_SEGMENT` voice-activity event whose sample
  (`audiocpp_event_voice_activity(event, i, &kind, &sample, &probability)`) is the segment's end; the
  segment starts at the previous endpoint. Stopping the dictation closes the last phrase too.
- **What.** The app keeps the dictation's 16 kHz audio since the last endpoint (it pushes the
  samples itself, so the endpoint sample indexes its own buffer), cuts the phrase out and runs it
  through a full-context **offline** GigaAM session (same model and head, its own session on its own
  queue, like "Transcribe a file…"; warmed at launch). Phrases longer than 30 s are not re-checked.
- **How it is applied.** `PhraseLedger` (pure, unit-tested) models the screen as a list of phrases,
  each with the stream's text and what is on screen for it now, plus the open phrase. The offline
  text is compared with the phrase's screen text Character by Character; from the first difference
  on, the phrase's tail **and everything typed after the phrase** is erased with Delete key presses,
  then the corrected tail and that later text are typed again. This handles the race: while phrase
  N is being re-checked the stream is already typing phrase N+1, and N+1's text is simply retyped
  after N's correction. Typing, phrase boundaries and corrections all run on the main thread in
  stream order, so the ledger always matches what was sent to the app.
- **Guards.** A correction is made only if: the frontmost app is the one the dictation started in;
  no key was pressed and no mouse button clicked (counted by the app's event tap, its own synthetic
  events excluded) since the phrase began typing; and it needs at most 80 Delete presses. An empty
  offline result never erases anything. And through Accessibility, blocked only on **positive
  evidence** that the Deletes would land outside our text (`PhraseFixFocus`, reason "focus is not
  the text we typed into"):
  - the element the phrase's first text went into, or the focused one now, is not text: a table,
    outline, list, row, cell, browser, button, menu or image (a Mail or Notes list). A group or web
    area is no evidence either way: Electron apps (VS Code, Cursor, Slack, Obsidian) report their real
    editors as bare groups;
  - focus moved: both elements were read, the first was editable text, and they are not the same;
  - the text before the caret does not end with what the Deletes would remove — counted only in
    native fields, where the caret is reliable (text fields, search fields, combo boxes, and text
    areas outside terminals).
  When Accessibility tells nothing (no element, a timeout, an unknown role) the guards above decide,
  as before. **Terminals** — iTerm2 (`com.googlecode.iterm2`), Terminal (`com.apple.Terminal`), Ghostty
  (`com.mitchellh.ghostty`), kitty (`net.kovidgoyal.kitty`), WezTerm (`com.github.wez.wezterm`),
  Alacritty (`org.alacritty`), Warp (`dev.warp.Warp-Stable`), Hyper (`co.zeit.hyper`) — report the
  terminal's cursor as the caret (in a TUI such as Claude Code it is not after our text) and
  box-drawn, wrapped text, so their caret and text never count as evidence — and are not even read
  (their value is the whole scrollback). Nothing is deleted while Secure Event Input
  is on (the event tap cannot see the user's typing then). Otherwise the stream's text stays and the
  log says why (lengths and reasons only, never the text). With hold-to-talk the key is held while
  you speak, so in practice nothing interferes. Accessibility calls wait at most 0.25 s for the
  target app (a hung app reads as "cannot tell": nothing deleted), so they cannot stall the event
  tap.
- **Limits.** One Delete is assumed to remove one Character (grapheme cluster: "ё", a flag or a
  ZWJ emoji family count as one), as NSTextView-based fields (TextEdit, Notes, most Cocoa apps) do.
  An app that deletes per code point, autocorrects or auto-completes what is typed into it, or
  moves the caret by itself can end up with wrong text after a correction. A key press that lands in
  the few milliseconds between the guard check and the Delete presses is not caught. Turn the fix
  off in Settings › Corrections where that matters (a terminal, a chat field with autocomplete).

Threading: the AVAudioEngine tap converts to 16 kHz mono (AVAudioConverter) and only enqueues onto
one serial engine queue; that queue packetizes into 320-sample packets and makes every C API call
(`stream_push`, the drained `stream_next_event`, `finish`, `reset`); deltas go to the main queue
in order and are typed there. The model and the streaming session are created once at launch,
warmed with a second of silence, and reused (`audiocpp_stream_start` resets between dictations).
A device change (headset, Bluetooth) restarts the tap with the new format mid-dictation.

## Command line: `say` and `asr`

The app binary also runs two commands without its interface. They are detected in the entry point
before anything of the app is set up — no NSApplication, so no menu-bar item, window, Dock icon,
hotkey tap or permission prompt (they need neither the microphone nor Accessibility) — and a running
copy of the app keeps its hotkey and menu. Status: 0 done, 1 failed, 2 a usage mistake, 130 stopped
with Ctrl-C. `live-dictate --help` (or `help`, `-h`) prints the commands; any other argument that is
not one of them (a typo) prints the usage to stderr with status 2 — only no arguments, or what macOS
adds itself (`-psn_…`, `-NS…`/`-Apple…` defaults), start the app. Started again while it runs, the
same copy brings the running one forward and exits; another copy (a fresh build while the
installed one runs) asks "Another copy of Live Dictate is running (path). Quit it and start this
one?" and, on **Quit It and Continue**, quits that one (waiting up to 5 s) and starts. A lock on
`app.lock` in Application Support, held while the app runs, stops two copies started at once.
An alias for the shell:

```bash
alias live-dictate='"/Applications/Live Dictate.app/Contents/MacOS/live-dictate"'
```

**`say`** (alias `tts`) speaks Russian with GigaEdge TTS — the same text reading, splitter and
synthesis loop as Read Aloud — with the arguments of macOS `say(1)`:

```bash
live-dictate say Привет, это проверка.                       # played on the default output, sentence by sentence
echo Привет | live-dictate say                               # no message and no -f: standard input
live-dictate say -v male -o out.m4a -f book.docx             # saved: .m4a (AAC), .wav, .aiff/.aif, .caf
live-dictate say -r 220 --progress -f notes.txt              # faster; progress on stderr ("3/12  2.4 s …")
live-dictate say -v '?'                                      # the voices, as say lists them
```

- `message …` (joined by spaces), or `-f FILE` / `--input-file=FILE`: .docx, .rtf and .odt as
  documents, any other file (any extension or none, a pipe such as `-f <(…)`) as strict UTF-8 text
  (a folder is an error);
  `-` is standard input; neither, or a lone `-` message, reads standard input. (The window opens
  only .txt, .text, .md, .docx, .rtf and .odt.)
- `-o FILE` / `--output-file=FILE` saves instead of playing; the format follows `--file-format` when
  given (say's codes `AIFF`, `AIFC`, `WAVE`, `caff`, `m4af`), else the extension; a name without an
  extension is AIFF, as with say (an AIFF is written as AIFF-C with 16-bit big-endian PCM, which Core
  Audio and say read); any other extension (mp3 included) is an error. The audio is written as it is
  synthesized to a temporary file in the system's "item replacement" folder on the target's volume
  (never next to the target), which replaces the target only at the end. Refused before the model
  loads: a folder at that path, a missing or read-only folder, an existing target that is not
  writable. A symbolic link is followed link by link (also when it points to a file that does not
  exist yet, which is then created; a loop is an error) and the checks apply to the file it points
  to: that file is replaced and the link stays.
- Without `-o` each sentence plays as soon as it is synthesized, with synthesis at most 60 s ahead.
  Ctrl-C silences it at once (the player is closed: nothing synthesized afterwards is played) and
  exits with 130 after the sentence in flight; with `-o` the partial file is removed. The signals are
  watched from the start, so this holds during the model's load too. A second Ctrl-C, SIGTERM or
  SIGHUP (a closed terminal) removes the partial file and exits at once (130, 143, 129). A signal
  the command inherits as ignored stays ignored: `nohup live-dictate say -o book.m4a -f book.txt &`
  survives a closed terminal, and a background job of a script ignores Ctrl-C, as they would with say.
- `-v VOICE` / `--voice=`: `voice_1` (female, default) or `voice_2` (male), also `female`/`male`,
  `f`/`m`, and the interface's «Женский»/«Мужской»; `-v '?'` lists them.
- `--markdown` / `--no-markdown`: read the text as Markdown (see "Read Aloud › Markdown") or not;
  by default a `-f` file named `.md` or `.markdown` is Markdown and anything else is not.
- `-r WPM` / `--rate=`: words per minute, mapped to the model's `speed` as WPM / 175 (175 = the
  voice's own tempo), clamped to 0.25–4.
- Quiet on success, like say; `--progress` prints the model and session times and one line per
  sentence on stderr. Errors (with audio.cpp's message) go to stderr.
- say's options that do not apply here (`--data-format`, `--channels`, `--bit-rate`, `--quality`,
  `-a`, `-i`, `-n`, and `--file-format` without `-o`) are accepted and ignored with a warning.
- If the model refuses every sentence, nothing is said or written and the status is 1.
- Extra: `--backend metal|cpu` (default metal), `--threads N`, and `--download`: without it a missing
  model is never downloaded from the command line — the command says where the model and its
  dictionaries are expected and to download them in Settings › Models. A download (from the app or
  `--download`) holds an exclusive lock (`.<model id>.download.lock` in the models folder, removed
  when released); a second download, or a Delete in Settings › Models, at the same time stops with
  "being downloaded by another process" instead of touching the `.part` files.

**`asr`** transcribes a whole file as Transcribe a File does, with the same code and the same text:

```bash
live-dictate asr meeting.m4a                                 # "[mm:ss.s – mm:ss.s] text" to stdout
live-dictate asr meeting.m4a --speakers -o meeting.txt       # "[mm:ss] A: …" replicas (Nemotron 3 Diarization)
live-dictate asr lecture.mp3 --model multilingual --language es --progress
cat note.wav | live-dictate asr -                            # standard input (the format is told by its bytes)
```

- Input: anything Core Audio decodes (wav, m4a, aiff, mp3, caf, flac…), converted to 16 kHz mono.
- `--model v4|multilingual` (default: the model selected in the app, else the one downloaded);
  `--language CODE` (Multilingual-v2's hint: `auto`, `ru-en`, `ru`, `es`, …; default the app's);
  the app's output mode and hotwords apply as in the window. `--speakers` needs the speaker model;
  if diarization fails the transcript is still written and the status is 1. `--words` adds the word
  lines; `-o FILE` writes the text there instead of stdout; `--progress`, `--backend`, `--threads`.
- A missing model: the command says where it is expected and to download it in Settings › Models.
- `-o FILE` is refused if FILE is a folder, its folder is missing or either is not writable; it is
  written atomically.
- Run from a new place (a fresh build path), the first one or two Metal sessions take about 18 s,
  as the app's first launch does (see "Known issues").

## Headless probe

`live-dictate-probe` drives the same `LiveDictateCore` code without UI. The examples use the
English test clip that ships with audio.cpp (cloned by `scripts/build-audiocpp.sh`):

```bash
B=$(swift build -c release --show-bin-path)
WAV=.build-deps/audio.cpp/assets/resources/sample_16k.wav
$B/live-dictate-probe models                               # the catalog and what is on disk
$B/live-dictate-probe download [--model-id gigaam-multilingual-v2] [--abort-after-mb 40]  # resumable, verified
$B/live-dictate-probe stream  "$WAV" [--context 320] [--realtime] [--head raw] [--fix-phrases]
$B/live-dictate-probe offline "$WAV" [--words]
$B/live-dictate-probe bench   "$WAV"                       # 160/320/640 + offline, warm
$B/live-dictate-probe download --model-id nemotron-3-diarization   # the Speakers model (107 MB)
$B/live-dictate-probe diarize  "$WAV" [--diar-mode streaming|offline] [--threads N]   # turns, cold + warm
$B/live-dictate-probe speakers "$WAV" [--words]            # offline GigaAM + diarization → "[mm:ss] A: …"
$B/live-dictate-probe download --model-id gigaedge-tts     # the Read Aloud model + its two dictionaries (212 MB)
$B/live-dictate-probe tts --text "Встреча назначена на 25 ноября в 14:30." --voice voice_2 \
    --backend metal --out out.wav                          # or --text-file book.docx, --backend cpu --threads 4
```

`tts` splits the text as the app does (`--max-chars N`, default 300), synthesizes one request per
sentence on one session, writes the audio with the app's pauses (`--out x.wav`, or `.m4a`), and
prints the model load and session-create times, then per sentence and in total the wall time, the
audio seconds and the RTF. `--model PATH` and `--text-data DIR` override the app's downloaded model
and dictionaries; `--no-text-data` runs the text stage without them (its soft mode). audio.cpp's
warnings (e.g. an op a backend does not support) go to stderr; on an error it prints audio.cpp's
message and exits non-zero (a sentence the model refuses is reported and skipped, and the exit code
is then 1 too).

Common options: `--model-id gigaam-v4|gigaam-multilingual-v2` (a catalog model in the app's models
directory; default GigaAM-v4), `--model PATH` (any GGUF), `--language CODE` (Multilingual-v2's
hint, e.g. `es` or `ru-en`), `--vad PATH` / `--no-vad`, `--backend metal|cpu`, `--log`; for
`diarize` and `speakers`: `--diar-model PATH` (default: the app's downloaded model), `--threads N`.

`replay <recording-dir>` is the re-eval tool for a kept recording: it streams the saved WAV with the
recording's settings (phrase fix replayed when it was on, or with `--fix-phrases`), runs it offline as a
whole, and prints each phrase's recorded and replayed stream and offline text side by side with
`same`/`DIFFERENT`, then the typed text against the replayed screen, the final transcripts, the
saved re-runs, the dropped finish tail (recorded and replayed), low-confidence words and the speech
starts (`--words` lists every word). The model is
the recorded one unless `--model-id`/`--model` names another (phrases are then compared by position):

```bash
$B/live-dictate-probe replay ~/Library/Application\ Support/live-dictate/recordings/20261201-153012-345-a1b2c3
$B/live-dictate-probe replay <dir> --model-id gigaam-multilingual-v2
```

`session-memory [--backend metal|cpu]` prints the process footprint as the model and each warm session
(streaming, the no-streaming offline session, the Metal phrase-fix session) are made.

`phrase-bench <audio>… [--backend metal|cpu] [--threads N] [--repeat N] [--no-vad | --vad PATH]` times
warm offline runs of short clips, as a phrase fix (`--no-vad`) or a no-streaming dictation (with the
VAD) makes them: the median and the fastest of N runs per clip (see "Dictation backend").

`replay` uses the backend the dictation ran on (`--backend` overrides it), runs the phrase fix on Metal
as the app does, and replays a no-streaming recording as its offline pass.

`stream` starts the stream with `return_timestamps=true`, as the app does for every dictation
(`--timestamps` is still accepted and changes nothing). It applies the app's finish-tail rule: a
dropped tail is printed as `[finish] dropped "…": <reason>` instead of `[finish] +"…"`.

`stream --fix-phrases` runs the phrase fix synchronously (offline re-check at each endpoint, guards
passing) and prints each phrase's stream text, offline text and the edit (Delete count, typed text);
the edits are replayed on a simulated text field that must end up equal to the ledger's screen text.

### Expected output

Reference transcripts of `sample_16k.wav` (14 s, English), made with the same model
(`gigaam-v4-rnnt-q8_0.gguf`) and the same audio.cpp code on an x86-64 CPU, head `e2e`:

| Mode | Text |
|---|---|
| stream, 160 ms | `Some call me nature, others call me Mother Nature. I've been here for over 4.5 billion years. 22 500 times longer than you.` |
| stream, 640 ms | `Some call me Nature, others call me Mother Nature. I've been here for over 4.5 billion years. 22 500 times longer than you.` |
| offline | `Some call me Nature. Others call me Mother Nature. I've been here for over 4.5 billion years, 22 500 times longer than you.` |

The **words must match** on a Mac; q8_0 on Metal may differ from the CPU in punctuation and case
at a few places. `scripts/test.sh` checks the words for all three chunk sizes, for each model whose
file is in the app's models directory (a missing model's end-to-end tests are skipped).
Multilingual-v2 gives the same words on this clip; on this M1 (Metal and CPU alike) it streams
`Some call me nature. Others call me Mother Nature. I've been here for over 4.5 billion years. 22 500
times longer than you.` at 160 and 320 ms (`Nature` at 640 ms), and offline `Some call me Nature,
others call me Mother Nature. I've been here for over 4.5 billion years, 22 500 times longer than
you.`

## Known issues

- **The first launch or two take about 18 s** ("Loading model…"): Metal compiles its pipelines from
  the embedded shader source. macOS caches them — apparently per executable path: a rebuild in
  place stayed warm, while a copy of the app at a new path was cold again — and later launches
  take under a second. The same holds for the command line and for each model's first session.
- Only one app can own a hotkey: quit other dictation tools that grab the same key.
- **Three audio.cpp issues are worked around** (details for the fork's maintainer in
  `docs/upstream-bugs.md`): two Silero VAD sessions built at the same time crash the process
  (they share mapped weights that each frees after its upload), so every call that builds one
  runs under one process-wide lock (`SileroGate`); and `exit()` aborts in ggml's Metal teardown
  while any model or session is alive, so Quit refuses new ones, releases them all and waits up to
  3 s (main-thread work already queued, e.g. a finished dictation's recording, still reaches the
  store; a dictation in progress is dropped); a run still in flight at the bound is lost and the
  app leaves with `_exit`. The command-line commands and the probe exit the same way
  (`AudioCppLibrary.exitSafely`). And after a VAD endpoint `stream_finish` decodes the silence
  before the release into a hallucinated word, so a finish tail with no VAD speech is not typed
  (`FinishTail`, see "Design: what gets typed").
- Not covered by automated tests (check by hand): real microphone capture, the permission prompts
  and the Permissions window (the one-model row, its download/cancel), Settings › Models (rows,
  download/cancel/resume, "Use", Delete… and its confirmation, deleting the model in use), the model
  switch in Settings (and a switch requested during a dictation), the Russian interface, the hotkey modes, text appearing in other apps (including Cyrillic and
  emoji), phrase corrections landing correctly in real apps (Delete presses, the race with the next
  phrase, the guards), the Settings and file windows, the My Recordings window (Play/Stop, Save Audio, Show
  in Finder, re-transcription and its Cancel, the layout in both languages), and switching audio
  devices mid-dictation. The recordings' files, retention, permissions, JSON and WAV, the keeper,
  and recording a dictation then replaying it on the real model are tested (`RecordingTests`).
- **Speakers is new:** written and measured on Linux (x86-64 CPU); on the Mac it builds and
  `DiarizationIntegrationTests` (the reference turns on audio.cpp's sample, streaming and offline)
  pass, but runs on real long files in the app and the Transcribe a File layout with speakers are
  checked by hand only (see "Speakers").
- **The command line is new:** `say`/`asr` argument parsing (`SayArgumentsTests`, `AsrArgumentsTests`)
  and the commands in-process (`SayCommandTests`, `AsrCommandTests`: missing models, saving and reading
  back, the same text as the window, standard input) are tested; playback through the speakers and
  Ctrl-C were checked by hand.
- **Read Aloud is new:** the splitter, document reading, saving, the speech model's files and the
  synthesizer (both backends, read back by GigaAM) are tested (`SentenceSplitterTests`,
  `DocumentTextTests`, `SpeechAudioFileTests`, `SpeechModelStoreTests`, `SpeechIntegrationTests`);
  the window, playback, Pause/Stop and the save panels are checked by hand.
- Model deletion is tested at the file and plan level (`ModelStoreTests`: file + `.part` removed,
  the selected model then missing; `ModelCatalogTests`: unload of the selected model, the speaker
  model freed and Speakers switched off, the blocked cases, the speaker model alone does not
  complete onboarding; `SettingsTabTests`: the toolbar order); the Delete button and its
  confirmation in the app are checked by hand.

## Licenses

- Code in this repository: [MIT](LICENSE).
- [audio.cpp](https://github.com/amx-community/audio.cpp) (built from source, linked statically):
  Apache-2.0, with the licenses of its bundled dependencies (ggml, sentencepiece, cJSON, libyaml).
- GigaAM-v4 weights: MIT, by Sber ([ai-sage/GigaAM-v4](https://huggingface.co/ai-sage/GigaAM-v4));
  the GGUF conversion [amx-community/GigaAM-v4-GGUF](https://huggingface.co/amx-community/GigaAM-v4-GGUF)
  keeps the MIT license. GigaAM Multilingual-v2 weights: MIT, by Sber
  ([ai-sage/GigaAM-Multilingual-v2](https://huggingface.co/ai-sage/GigaAM-Multilingual-v2)); the GGUF
  conversion is audio.cpp's ([audio-cpp/audio.cpp-gguf](https://huggingface.co/audio-cpp/audio.cpp-gguf)). The weights are downloaded at first launch, not stored here.
- Nemotron 3 Diarization weights ("Speakers", downloaded on first use, not stored here):
  [OpenMDW-1.1](https://openmdw.ai/license/1-1/), by NVIDIA
  ([nvidia/Nemotron-3-Diarization](https://huggingface.co/nvidia/Nemotron-3-Diarization)); the GGUF
  conversion is audio.cpp's ([audio-cpp/Nemotron-3-Diarization-GGUF](https://huggingface.co/audio-cpp/Nemotron-3-Diarization-GGUF),
  `LICENSE.html` there). OpenMDW-1.1 is permissive: use, modification and redistribution are free;
  a redistribution keeps the license text and the notices of origin; outputs (the speaker turns)
  carry no obligations; rights end for whoever sues over patents or copyright in the model.
- GigaEdge TTS ("Read Aloud", downloaded on first use, not stored here): the model is MIT, by Sber
  ([ai-sage/GigaEdge-Models](https://huggingface.co/ai-sage/GigaEdge-Models), `tts/model`); the GGUF
  conversion [amx-community/GigaEdge-TTS-GGUF](https://huggingface.co/amx-community/GigaEdge-TTS-GGUF)
  keeps it and leaves out the two dictionaries. The dictionaries `tts/model/text/ru/yo.dict` and
  `morph.dict` are **CC BY-SA 4.0** (built from OpenCorpora, Wiktionary, the Russian Hunspell
  dictionary and FrequencyWords; authors and changes in `tts/model/NOTICE` of that repository); the
  app downloads them unchanged from the original repository at first use; this project does not
  bundle or redistribute them.
- Silero VAD weights (bundled into the app from the audio.cpp tree): MIT
  ([snakers4/silero-vad](https://github.com/snakers4/silero-vad)).
