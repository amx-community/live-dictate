# Upstream bugs (audio.cpp, amx branch)

Found from macOS crash reports of Live Dictate, its test runs and real kept recordings.
Found at the pin `amx` @ `9ca896f4` (tag `amx-2026-12-02-45773b1`; the same code is in `602172b9`,
tag `amx-2026-12-01b-9c105c0`); the app now pins `dd52d2f1` (tag `amx-2026-12-02-97bf100`), where
bug 3 still reproduces (the « ...» and «Right.» repros below, 2026-12-02); bugs 1 and 2 were not
re-checked there. All are worked around in this app (see "Workaround" in each).
The notes are for the fork's maintainer.

## 1. Concurrent Silero VAD session creation unmaps shared weight storage

**What happens.** Two Silero VAD sessions built at the same time, from the same
`silero_vad_16k.safetensors`, crash the process. Builds that come one after another work. Crash
reports:

- `EXC_GUARD` / `GUARD_TYPE_VIRT_MEMORY`, flavor `DEALLOC_GAP` (SIGKILL), in `munmap`.
- `EXC_BAD_ACCESS` (`KERN_INVALID_ADDRESS`) in `memmove`.

**Why.** `load_silero_weights_cached` (`src/models/silero_vad/assets.cpp`) shares one
`SileroWeights`, and so one `SafeTensorSource`, between all sessions through a process-wide
`weak_ptr` cache. Each `SileroRuntime` constructor goes through `load_backend_weights`
(`src/models/silero_vad/runtime.cpp`):

1. It calls `store.load_tensor(source, …)` for each tensor and then `store.upload()`, which copies
   from the source's mapped bytes.
2. It then calls `weights.source->release_storage()`. That replaces the source's `BinaryBlob`
   (munmap), and `discard_data_range` gives ranges back as it goes.

`lock_storage()` guards each tensor access and the release on their own, but not the whole
upload. So runtime A can release (unmap) the storage while runtime B is between tensors of its
upload, or inside one. B then copies from unmapped memory (the `memmove` crash), or both unmap
overlapping ranges (the `DEALLOC_GAP` guard).

**Stack: `DEALLOC_GAP`** (`swiftpm-testing-helper-2026-12-02-003023`, `-180826`):

```
__munmap
engine::io::BinaryBlob::operator=(engine::io::BinaryBlob&&)
engine::assets::(anonymous namespace)::SafeTensorSource::release_storage() const
engine::models::silero_vad::SileroRuntime::SileroRuntime(std::shared_ptr<const SileroWeights>, core::ExecutionContext&, …)
engine::models::silero_vad::SileroVADSession::SileroVADSession(runtime::TaskSpec, runtime::SessionOptions, …)
engine::models::silero_vad::SileroVADLoadedModel::create_task_session(…) const
engine::models::gigaam_asr::(anonymous namespace)::GigaAMSession::run(const runtime::TaskRequest&)   // vad_session(), audio_chunk_mode=vad
audiocpp_session_run
```

**Stack: `EXC_BAD_ACCESS`** (`swiftpm-testing-helper-2026-12-02-003125`):

```
_platform_memmove
engine::assets::(anonymous namespace)::SafeTensorSource::set_backend_tensor(ggml_tensor*, std::string_view, …)
engine::core::BackendWeightStore::upload()
engine::models::silero_vad::SileroRuntime::SileroRuntime(…)
engine::models::silero_vad::SileroVADSession::SileroVADSession(…)
engine::models::silero_vad::SileroVADLoadedModel::create_task_session(…) const
engine::models::gigaam_asr::(anonymous namespace)::GigaAMSession::run(…)
audiocpp_session_run
```

**Where GigaAM builds a Silero session.**

- **Offline:** lazily, on the first `session_run` with `audio_chunk_mode=vad`
  (`GigaAMSession::vad_session()`, `src/models/gigaam_asr/session.cpp`).
- **Streaming:** in `stream_start` when `endpoint_silence_ms > 0` (`start_stream_vad()`). It is
  built again when that value changes.

**How to reproduce.** Build GigaAM sessions with `gigaam_asr.vad_model_path` from 4 threads at
once: two offline sessions with a `session_run` in VAD chunking mode, and two streaming sessions
with `stream_start` and an endpoint. Each thread uses its own model. In this repository that is
`SileroConcurrencyTests` with `SileroGate` made a no-op: it crashed in 4 of 4 runs (signal 11).

**Suggested fix.** Hold the source's storage lock across the whole load-and-upload of one runtime.
Better, have the cached `SileroWeights` keep their own uploaded copy, or the host bytes, so a
release by one consumer cannot invalidate another. At the least, make `release_storage` count
references (release only when the last runtime that is uploading has finished).

**Workaround here.** `SileroGate` (`Sources/LiveDictateCore/AudioCpp.swift`) is one process-wide
lock:

- Every `audiocpp_stream_start` with an endpoint VAD runs under it.
- `OfflineTranscriber` builds its VAD session up front, under the same lock, with a 0.1 s run
  of silence. Its later long runs never build one.

## 2. `exit()` aborts while any Metal buffer is alive

**What happens.** The app aborted on every Quit when a model or a session was still loaded:
9 reports, `live-dictate-2026-12-01-*.ips` and `-12-02-*.ips`. `exit()` runs the destructor of
ggml's static Metal device list, and that destructor asserts that no residency set holds a buffer:

```
abort
ggml_abort
ggml_metal_rsets_free                       // GGML_ASSERT([rsets->data count] == 0), ggml-metal-device.m:659
ggml_metal_device_free
std::vector<std::unique_ptr<ggml_metal_device, ggml_metal_device_deleter>>::~vector
__cxa_finalize_ranges
exit
-[NSApplication terminate:]
```

**Why it matters.** It is documented in ggml ("most likely you haven't deallocated all Metal
resources before exiting"), but a C API client cannot always free everything before `exit()`.
A `session_run` may still be running on another thread when the user quits. Aborting turns a
normal quit into a crash report.

**Suggested fix (upstream).** Either skip the assert during process teardown, or have the C API
offer an `audiocpp_shutdown()` that frees or detaches the Metal devices before static destruction.

**Workaround here.**

- `AudioCppHandles` (`Sources/LiveDictateCore/AudioCpp.swift`) registers every live model and
  session wrapper; each is admitted before its first handle is created.
- On quit (`AppModel.prepareToQuit`) the registry is closed first, so a background job (a queued
  re-transcription, a speaker model about to load) can open nothing new. Everything is released
  on its own queue, and the app waits up to 3 s while spinning the main run loop, so main-thread
  work already queued (a finished dictation's recording, a phrase fix's record) still reaches the
  recordings store. Then it waits for the store's queued writes and flushes the settings.
- Closed and empty, the normal exit is safe. If a run is still in flight at the bound, the app
  leaves with `_exit(0)`, and that run's result is lost.
- A dictation still in progress at quit is dropped, not kept, and nothing more is typed.
- The command-line commands and the probe exit through `AudioCppLibrary.exitSafely`: it closes
  the registry, then calls `exit()` when nothing is alive and `_exit()` otherwise.

## 3. gigaam_asr streaming with VAD: `stream_finish` decodes the post-endpoint silence tail from a fresh decoder state and emits a hallucinated low-confidence word; hotwords amplify it

**What happens.** With a Silero VAD (`gigaam_asr.vad_model_path`, `endpoint_silence_ms` 500), an
endpoint commits the phrase and the decoder restarts for the next segment. When the stream ends,
`audiocpp_stream_finish` decodes whatever audio came after the endpoint — usually a few hundred
milliseconds of near-silence before the key is released — from that fresh state, and often emits
one word with low confidence. In real recordings: «Right.», «Шахман.», «Шапок.»,
«Железный.», «0.», «...», confidence 0.06–0.25, the word ending exactly at the release. A short
tap on noise with no endpoint at all does the same («Right.», «0.»). CPU and Metal alike.

**Reproduce.** From a real dictation (Russian, GigaAM-v4 q8_0, 160 ms chunk, hotwords
"Ruby, Claude"):

```
[audio 39.72 s] +"."
[audio 39.72 s] -- endpoint at 39.71 s --
[finish] +" Сбер."
```

Synthetic, with audio.cpp's own `assets/resources/sample_16k.wav` and the probe
(`live-dictate-probe stream <wav> --context 160 --backend cpu`, before the workaround):

- the whole sample + 0.7 s of digital silence, `--hotwords "Ruby, Claude"`: endpoint at 14.40 s,
  then `[finish] +" ..."`. Without hotwords, or with 0.6 / 0.9 / 1.2 s of silence: no tail.
- 0.8 s of Gaussian noise (σ = 300 of 32768): no VAD event at all, then `[finish] +"Okay."`; with
  the hotwords `[finish] +"Right."`.
- the sample cut at 5.8 s (an endpoint at 5.60 s, then 0.2 s of breath before the next word):
  `[finish] +" Okay."`, confidence 0.49.

Clean: the same audio with `--no-vad` (no endpoint, so no fresh state: «22 500 times longer than
you.» with nothing after it); and the dictation padded with 1 s of silence before the finish.

**Why it matters.** The tail is typed as the last word of the dictation. It is decoded from the
silence after the speaker stopped, so a client cannot tell it apart from a real last word except
by its low confidence, and confidence alone does not separate it (0.49 above).

**Suggested fix (upstream).** `stream_finish` should not decode a tail in which the VAD saw no
speech since the last endpoint (no `SPEECH_START` after the last `SPEECH_SEGMENT`, or none in the
stream): return the committed transcript as it is. A decoder restarted at an endpoint has no
context to recognise a lone short tail with anyway.

**Workaround here.** `FinishTail` (`Sources/LiveDictateLogic/FinishTail.swift`) follows the
stream's voice-activity events in order. At stop, if the VAD reported no speech start after the
last endpoint (or none in the whole dictation), the text `stream_finish` adds is not typed, the
phrase is not re-checked (its offline run says «Right.» too), and `record.json` keeps it as
`dropped_tail` (text, the highest word confidence, reason). Without a VAD the app drops the tail
only when every word of it is below 0.3 confidence. Two cases keep the tail anyway: it continues
the last streamed word (no space between them — after an endpoint GigaAM always starts the new
segment with one), and a deaf VAD (no speech start in the whole dictation although the stream typed
text: quiet speech, a distant microphone), where the tail is judged by confidence as without a VAD.
And when the VAD reported no event at all and nothing was streamed (a quiet one-word dictation that
fits entirely in the finish), the tail is kept when its highest word confidence is at least 0.6:
real one-word dictations measured 0.69–0.99, hallucinations with no VAD event at most 0.52. This is
why every dictation now asks for `return_timestamps`.
Replaying all 28 kept streaming recordings with the VAD: 10 tails dropped, all of them junk
(confidence 0.06–0.25), none of the real last words.
