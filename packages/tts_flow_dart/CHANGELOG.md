# Changelog

## Unreleased

- Use adaptive admission for short PCM on compatible outputs. Fixed backlog policies keep their configured limits.
- Negotiate the actual sample rate, channel count, bit depth and encoding of fixed PCM sources.

## 0.3.1

- Align Git package versions for external provider and Flutter consumers. No core API changes.

## 0.3.0

- Add opt-in `TtsFlowConfig.openPcmPlaybackEarly` for fixed-format PCM on
  idle, controllable playback outputs.

- Interrupt pending file reads and rate-limit waits when `FileTtsEngine`
  synthesis is cancelled.

- Add flow-wide pause, resume and stop controls for active synthesis, queued
  requests and prefetched playback.

- Refresh `meta`, test, lint and coverage dependency constraints to the current
  workspace-compatible versions; coverage uses 1.16.

## 0.2.0

- Removed the Azure and OpenAI adapter packages and their example integrations;
  maintained online providers are MiMo and Gemini. Historical entries below
  describe earlier implementations.

- Breaking: `TtsRequestHandle` no longer extends `Stream<TtsChunk>`.
  Consume its sole audio handoff through `handle.chunks`.
- Breaking: `TtsEngine.maxInputByteSize` is now
  `maxInputCharacterCount`. Limits are measured in user-perceived characters,
  not UTF-16 code units or bytes.
- Breaking: removed the unused request-level `TtsOptions.timeout` and
  `TtsFlow.timeout`. Online transport timeouts are configured explicitly by
  the corresponding engine client configuration.
- `TtsFlow.dispose()` now treats `activeSynthesisShutdownTimeout` as a
  pre-engine-dispose grace period. Managed outputs remain alive until the
  active engine stream has actually exited, preventing late callbacks from
  writing to released output resources.
- Added `PrioritizedOutput` and `TtsAuxiliaryOutput` for playback-first
  fanout. Only the primary output participates in backpressure and format
  negotiation; auxiliary observers are synchronous notifications that own any
  asynchronous delivery, buffering, and failure policy themselves.
- Documented and tested `TtsRequestHandle.chunks` as a single-subscription
  application-processing handoff, rather than a core-managed fanout stream.
- Added `TtsRequestHandle.synthesisResult`, which always resolves to a typed
  synthesis terminal result and exposes the `AudioArtifact` returned by a
  successfully finalized primary output without conflating it with physical
  playback completion.
- Clarified the `TtsOutput` contract: a flow drives one output write at a
  time; physical playback observation after writing does not imply concurrent
  output writes or request mixing.
- Breaking: renamed the output lifecycle to make its input-boundary semantics
  explicit: `TtsOutputSession` is now `TtsOutputWriteContext`, and
  `initSession` / `consumeChunk` / `finalizeSession` / `onCancelSession` are
  now `startWrite` / `writeChunk` / `finishWrite` / `cancelWrite`.
- Breaking: `speak(text, utteranceId: ...)` now returns a `TtsRequestHandle`.
  The flow generates an opaque `requestKey` for all engine/output/playback
  routing; application-supplied `utteranceId` is retained for event correlation
  and may be reused safely.
- Breaking: request-specific synthesis and playback controls are available only
  from `TtsRequestHandle`; `TtsFlow` retains queue-level controls only.
- Breaking: `TtsPauseBufferPolicy` and the pause-buffer settings were removed.
  `pauseQueue()` now only prevents the next request from starting; active audio
  is never buffered by the flow.

- Breaking: `TtsAudioFormat.wav` has been removed from the enum. Engines that
  previously advertised `wav` output now advertise `pcm` and strip the WAV
  header internally before yielding chunks to the flow.
- Breaking: `WavChunkOutputFormat` enum has been removed from
  `WavFileContentProvider`. Both constructors now always emit raw PCM chunks
  (the `fromWav` constructor skips the 44-byte RIFF header automatically).
- `OpenAiTtsEngine` now exposes a `PcmCapability` for PCM negotiation. When
  the resolved format is `pcm`, the engine buffers the WAV container returned
  by the API, validates the header once, and streams pure PCM bytes.
- `WavFileOutput` has been updated to accept only `PcmCapability` chunks.
  It writes the 44-byte RIFF/WAV header on finalisation and produces a
  valid `.wav` file, but internally the wire format is always `pcm`.
- `MemoryOutput` now advertises explicit `PcmCapability` (descriptor-aware)
  instead of the previous wildcard `SimpleFormatCapability` set. This ensures
  correct PCM descriptor resolution when used inside `MulticastOutput`.

- Breaking: `TtsFlow.speak(TtsRequest)` was replaced by
 `speak(String requestId, String text, [Map<String, Object> params])`.
- Breaking: `TtsFlow` now requires explicit `init()` before `speak` and
 control APIs; `init()` seeds service voice from `engine.getDefaultVoice()`.
- Added persistent service defaults for synthesis behavior:
 `voice`, `options`, and `preferredFormat`.
- Added direct option field accessors on `TtsFlow` for
 `speed`, `pitch`, `volume`, and `sampleRateHz`.
- `speak(...)` now constructs a fresh internal `TtsRequest` snapshot from
 current service defaults on each invocation (call params are per-request only).

- Added engine/service voice discovery APIs: `getAvailableVoices`,
 `getDefaultVoice`, and `getDefaultVoiceForLocale`.
- Expanded `TtsVoice` with optional metadata (`locale`, `displayName`,
 `isDefault`).
- `OpenAiTtsEngine` resolves available voices from a built-in model-scoped
 catalog (`tts-1`, `tts-1-hd`, `gpt-4o-mini-tts`) with deterministic locale
 fallback. Per-model overrides can be supplied via `voiceCatalogOverrides`.

## 0.1.0

- M1: Added core contracts, models, and fake engine/output for validation.
- M2: Added TtsFlow FIFO queue orchestration, request/queue events, and control APIs.
- M3: Added request-scoped format negotiation and OpenAI non-streaming engine adapter.
- M4: Added production MemoryOutput and (Wav/Mp3/Aac)FileOutput with request-scoped session isolation.
- M5: Added SpeakerOutput baseline with backend abstraction and playback session artifact.
- M6: Added integration-style service tests, improved docs, and example application flow.
