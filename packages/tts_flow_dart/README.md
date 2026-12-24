# tts_flow_dart

tts_flow_dart is a clean, extensible TTS framework for Dart.

Core design choices in this repository:

- Fixed engine wiring: each TtsFlow instance uses one engine. It may have a
  default output, while individual requests may provide their own single or
  composite output.
- Service-scoped defaults: voice/options/format are configured once per service.
- Unified API: `speak(text, utteranceId: ...)` returns a `TtsRequestHandle`.
  Its explicit, single-subscription `chunks` stream is the application-owned
  custom-consumer handoff; `synthesisResult` reports the terminal synthesis
  outcome.
- FIFO queue semantics with halt-on-failure behavior.

For one `TtsFlow`, a `TtsOutput` has exactly one active write. The next
request starts writing only after the previous write finishes or is canceled.
Physical speaker playback may still be observable after a write finishes, but
this does not imply concurrent mixing or concurrent output writes.

The default `TtsAdaptivePlaybackBacklogPolicy` lets B begin synthesis while A
plays. For short PCM, the same output may implement `TtsPcmPrefetchOutput`
to admit one more compatible request at a time, up to six including A.
The hint is checked at queue admission. An output change, unknown PCM
descriptor or missing hint keeps the two-request limit. To pin a fixed limit
(for example, to control billable synthesis), use the following configuration.

```dart
const TtsFlowConfig(
  synthesisAdmissionPolicy: TtsBoundedPlaybackBacklogPolicy(
    maxOutstandingPlaybackRequests: 2,
  ),
)
```

This allows A to play while B is synthesized, then waits before C until one of
those playback requests reaches a physical terminal state. The limit applies
only to outputs that retain controllable playback associations; unsynthesized
text remains in the normal FIFO queue. Custom policies receive a snapshot and
can call `flow.refreshSynthesisAdmission()` after their own state changes.

Calling `dispose()` immediately rejects new work. Concurrent callers share the
same cleanup. If initialization is still pending, shutdown waits for it to
settle so a late output can be released. The original caller receives any
initialization error. A paused event subscription receives its remaining events
and completion when resumed and does not delay shutdown.

When disposing a flow, active synthesis is first cancelled. The flow waits up
to five seconds for the engine stream to end, then invokes `engine.dispose()`
as the escalation step. It never releases an Output until the active stream has
actually exited. Configure `TtsFlowConfig.activeSynthesisShutdownTimeout` to
use a different pre-escalation grace period, or `null` to wait indefinitely
before asking the engine to dispose.

The shutdown order is fixed: cancel active synthesis, wait for the configured
grace period, dispose the engine, confirm that the active stream has exited,
then dispose managed outputs. An engine must make `SynthesisControl`
cancellation observable promptly and must not complete `dispose()` while its
stream can still write. The timeout is a pre-escalation grace period, not a
request-level network timeout. If cleanup fails, the flow attempts the remaining
cleanup steps after the stream exits, then reports the first cleanup error.

## Input limits and request deadlines

`TtsEngine.maxInputCharacterCount` is measured in user-perceived characters
(extended grapheme clusters), not UTF-16 code units or UTF-8 bytes. A value of
`0` means that the engine imposes no framework-level limit. Provider adapters
may still enforce their own documented provider limits.

`TtsOptions` deliberately has no `timeout` field. A synthesis deadline belongs
to the transport that can actually cancel it: configure the adapter's own
`requestTimeout` (`MimoTtsEngine` or `GeminiTtsEngine`) instead. Use `TtsRequestHandle.stopSynthesis()` for explicit
request cancellation.

## Audio Negotiation

Audio negotiation is capability-based and request-scoped.

- Engines expose `outAudioCapabilities`.
- Outputs expose `inAudioCapabilities`.
- `TtsFormatNegotiator` resolves a `TtsAudioSpec` for each request.
- For PCM, negotiation intersects sample rates, bit depth, channels, and
  encoding, then applies deterministic selection rules.

Resolution priority:

1. Service-level preferred format (`TtsFlow.preferredFormat`) if compatible.
2. Service preferred order (`TtsFlowConfig.preferredFormatOrder`).
3. For PCM descriptors, service options sample rate (`TtsOptions.sampleRateHz`)
  when compatible, otherwise a deterministic fallback.

When negotiation fails, `TtsErrorCode.formatNegotiationFailed` now includes
diagnostic context in the message (shared formats/capabilities and preference
inputs) to speed up integration debugging.

### Opening idle PCM playback early

With `TtsFlowConfig(openPcmPlaybackEarly: true)`, Flow calls `startWrite` before
synthesis when the negotiated format is PCM, the output supports playback
control and this Flow has no outstanding playback. Use this only for engines
that honor the negotiated PCM descriptor. A different first audio format
fails the request and cancels the open write.

This can overlap device setup with network synthesis if the output starts
the device asynchronously. Flow still awaits `startWrite` before synthesis,
so a blocking output will delay the request. The device may stay open while
waiting for the first audio event. The default is false. Other formats and
requests queued behind active playback keep their first-chunk behavior.

## Current Feature Set

- Pluggable engine contract via TtsEngine.
- Pluggable output contract via TtsOutput.
- Built-in outputs:
  - NullOutput (/dev/null-style sink)
  - MemoryOutput
  - Mp3/Wav/AacFileOutput
  - MulticastOutput (fanout to multiple outputs)
  - PrioritizedOutput (low-latency primary output with non-blocking observers)
  - PlaybackControllableOutput (optional playback contract)
- Built-in utilities:
  - TtsFormatNegotiator
  - NonStreamingBridge
- Queue orchestration and controls:
  - init
  - speak
  - pauseSession / resumeSession / stopSession / isSessionPaused
  - pauseQueue / resumeQueue
  - stopActiveSynthesis
  - request-handle playback controls
  - clearQueue
- Voice discovery helpers:
  - getAvailableVoices
  - getDefaultVoice
  - getDefaultVoiceForLocale

Use `pauseSession()` to pause active playback and hold new requests and
chunk delivery across all outputs on this flow. In-flight operations can
still finish. Use `resumeSession()` to continue or `stopSession()` to clear
pending requests, cancel synthesis and stop playback, including prefetched
audio. Both preserve a separate `pauseQueue()`. Custom engines and outputs
must honor cancellation so that stop can finish.

If a device rejects a pause, the session keeps holding new requests and
chunk delivery. `isSessionPaused` reports this hold. Retry `pauseSession()`
to send the command to active players again, or call `resumeSession()` to
release the hold. Once all active players acknowledge a pause, repeated
pause calls are idempotent. Multicast players receive pause and resume
commands independently. When playback completes or fails, the flow stops
waiting for that player's pending pause or resume reply. It still waits for
active siblings. Errors received after a terminal event are ignored. If a
resume fails before the terminal event, the session stays on hold until
you retry the resume or stop the session.

An output whose queue stays paused during `startWrite` can implement
`PendingPlaybackResume`. When a session resumes while a request is still
opening, release that request's hold without waiting for admission. This
keeps a queued request playable after the previous device fails. The
request only gains playback controls once playback is associated with it.
During multicast startup, a session resume reaches the opening branch and
active branches independently. A failed resume keeps the session on hold.
A branch that finishes during startup releases its control wait immediately,
even if another branch is still opening.

Session stop supersedes pending session pause and resume commands. An
interrupted command can return before its device reply. Await `stopSession()`
for shutdown and cleanup errors. Outputs may implement `PlaybackSessionStop`
to discard all their requests together, including a pending write. Other
outputs receive per-request stops after the writer has exited. A request
handle always stops just its own playback.

`PrioritizedOutput` forwards the primary's playback capabilities.
`MulticastOutput` tracks each controllable child until it finishes. A session
stop reaches each shared player once, even through nested wrappers. Retrying
a failed stop targets the remaining players. Storage-only wrappers preserve
chunks for late listeners and consume no playback slots. If only storage
succeeds under `bestEffort`, the request releases its slot on finalization.
A `failFast` rollback also stops already finalized playback for that request.
Cancellation visits every active writer before reporting the first cleanup
error under `failFast`. A single-request stop attempts every player for that
request. A retry only targets players that have yet to stop.

## Voice Discovery

Use service-level helper methods to inspect engine voices and locale defaults.
```dart
import 'package:tts_flow_dart/tts_flow_dart.dart';

Future<void> inspectVoices(TtsFlow service) async {
  final voices = await service.getAvailableVoices();
  final defaultVoice = await service.getDefaultVoice();
  final usDefault = await service.getDefaultVoiceForLocale('en-US');

  print('voices: ${voices.map((voice) => voice.voiceId).toList()}');
  print('default: ${defaultVoice.voiceId}');
  print('en-US default: ${usDefault.voiceId}');
}
```

## Quick Start

```dart
import 'package:tts_flow_dart/tts_flow_dart.dart';

Future<void> main() async {
 final service = TtsFlow(
  engine: SineTtsEngine(
   engineId: 'fake-engine',
   supportsStreaming: true,
   chunkCount: 3,
  ),
  defaultOutput: NullOutput(),
 );
 
 await service.init();
 service.preferredFormat = TtsAudioFormat.pcm;
 service.sampleRateHz = 24000;

 final request = service.speak(
   'Hello from flutter uni tts',
   utteranceId: 'hello-1',
 );
 final chunks = await request.chunks.toList();

 print('Received ${chunks.length} chunks.');
 await service.dispose();
}
```

## FileTtsEngine Providers

Use `FileTtsEngine` when you want deterministic playback from pre-existing
audio content instead of synthesizing text dynamically.

### 1) In-memory bytes (`RawBytesContentProvider`)

```dart
import 'dart:typed_data';

import 'package:tts_flow_dart/tts_flow_dart.dart';

Future<void> playFixedBytes() async {
  final payload = Uint8List.fromList([1, 2, 3, 4, 5, 6]);

  final engine = FileTtsEngine(
    engineId: 'fixed-bytes',
    provider: RawBytesContentProvider(
      bytes: payload,
      audioSpec: const TtsAudioSpec.mp3(),
    ),
    chunkSizeBytes: 3,
    maxBytesPerSecond: 8000,
  );

  final chunks = await engine
      .synthesize(
        const TtsRequest(requestKey: 'raw-1', utteranceId: 'raw', text: 'ignored input text'),
        SynthesisControl(),
        const TtsAudioSpec.mp3(),
      )
      .toList();

  print('chunks: ${chunks.length}');
}
```

### 2) MP3 file provider (`Mp3FileContentProvider`)

`Mp3FileContentProvider` strips ID3v2 header bytes and trailing ID3v1 footer
bytes (`TAG`) before streaming audio payload.

```dart
import 'package:tts_flow_dart/tts_flow_dart.dart';

Future<void> playMp3File() async {
  final engine = FileTtsEngine(
    engineId: 'file-mp3',
    provider: Mp3FileContentProvider('assets/prompt.mp3'),
    chunkSizeBytes: 4096,
    maxBytesPerSecond: 32000,
  );

  final stream = engine.synthesize(
    const TtsRequest(requestKey: 'mp3-1', utteranceId: 'mp3', text: 'ignored input text'),
    SynthesisControl(),
    const TtsAudioSpec.mp3(),
  );

  await stream.drain();
}
```

### 3) WAV provider (`WavFileContentProvider`)

Each emitted chunk is wrapped as a self-contained WAV blob
`[44-byte WAV header][chunk PCM bytes]`.

```dart
import 'package:tts_flow_dart/tts_flow_dart.dart';

Future<void> playWavOrPcm() async {
  const wavDescriptor = PcmDescriptor(
    sampleRateHz: 16000,
    bitsPerSample: 16,
    channels: 1,
  );

  final wavEngine = FileTtsEngine(
    engineId: 'file-wav',
    provider: WavFileContentProvider.fromWav('assets/voice.wav'),
    chunkSizeBytes: 2048,
  );

  final pcmEngine = FileTtsEngine(
    engineId: 'file-pcm',
    provider: WavFileContentProvider.fromPcm(
      'assets/raw_16k_mono.pcm',
      const PcmDescriptor(
        sampleRateHz: 16000,
        bitsPerSample: 16,
        channels: 1,
      ),
    ),
    chunkSizeBytes: 2048,
  );

  await wavEngine
      .synthesize(
        const TtsRequest(requestKey: 'wav-1', utteranceId: 'wav', text: 'ignored'),
        SynthesisControl(),
        const TtsAudioSpec.pcm(wavDescriptor),
      )
      .drain();

  await pcmEngine
      .synthesize(
        const TtsRequest(requestKey: 'pcm-1', utteranceId: 'pcm', text: 'ignored'),
        SynthesisControl(),
        const TtsAudioSpec.pcm(wavDescriptor),
      )
      .drain();
}
```

## Example

See the [Dart example guide](../../apps/tts_flow_dart_example/README.md) and
[source](../../apps/tts_flow_dart_example/lib/main.dart). The example subscribes
to each request's chunks immediately, checks `synthesisResult`, and reports the
negotiated format. Its offline smoke test runs as part of workspace Dart tests.
By default it uses `SineTtsEngine`; setting `MIMO_API_KEY` opts into a real
MiMo request. From `apps/tts_flow_dart_example`, run:

```sh
dart run lib/main.dart
```

## MulticastOutput (Multi-output Fanout)

Use `MulticastOutput` when you want one synthesis request to write to multiple
outputs such as null and file at the same time.

```dart
import 'dart:io';

import 'package:tts_flow_dart/tts_flow_dart.dart';

Future<void> main() async {
  final tempDir = await Directory.systemTemp.createTemp('uni_tts_fanout_');

  final output = MulticastOutput(
    outputs: [
      NullOutput(outputId: 'null'),
      WavFileOutput('${tempDir.path}/speech.wav', outputId: 'file'),
    ],
    errorPolicy: MulticastOutputErrorPolicy.bestEffort,
  );

  final service = TtsFlow(
    engine: SineTtsEngine(
      engineId: 'fake-engine',
      supportsStreaming: true,
      chunkCount: 3,
    ),
    defaultOutput: output,
  );

  await service.init();
  service.preferredFormat = TtsAudioFormat.pcm;

  final request = service.speak('hello fanout', utteranceId: 'fanout-1');
  await request.synthesisResult;

  await service.dispose();
}
```

Policy options:

- `MulticastOutputErrorPolicy.bestEffort` (default): failing outputs are
  dropped and remaining outputs continue.
- `MulticastOutputErrorPolicy.failFast`: first output failure aborts the
  request and surfaces a `TtsOutputFailure`.

Tip: use `failFast` when all outputs are required for correctness. Use
`bestEffort` for resilient production fanout where partial output is acceptable.

## PrioritizedOutput (Playback-First Fanout)

Use `PrioritizedOutput` when a latency-critical output, typically a speaker,
must not wait for recording, analytics, or application-owned processing:

```dart
final output = PrioritizedOutput(
  primary: StreamAudioOutput(),
  auxiliaries: [
    appRecorder,
    playbackMetrics,
  ],
);
```

`primary` is the only child whose lifecycle futures are awaited and whose
capabilities take part in format negotiation. Each auxiliary implements
`TtsAuxiliaryOutput`, whose methods are synchronous notifications. It must
start any asynchronous work itself and own its ordering, buffering, error
handling, and finalization. `PrioritizedOutput` intentionally has no auxiliary
queue or drop policy.

Use `MulticastOutput` instead when every output must receive a complete,
backpressure-coupled stream. For a full external processing pipeline, consume
`TtsRequestHandle.chunks` in the application rather than expanding this
package into a media graph.

For a complete Flutter example with `StreamAudioOutput` as the primary and a
bounded, asynchronous file auxiliary that drops remaining work after its first
failure, see
[`auxiliary_output_example.dart`](../../apps/tts_flow_flutter_example/lib/auxiliary_output_example.dart).
It demonstrates the essential ownership rule: an auxiliary queues copied audio
bytes, reports its own asynchronous errors, and never makes player latency or
the request result depend on its file I/O.

## TtsRequestHandle.chunks (Application Processing Handoff)

`TtsRequestHandle.chunks` is the request handle's only single-subscription
audio stream. Attach its one consumer immediately after `speak()` when
transferring a request to an application-owned realtime processing system.

This is intentionally not a broadcast or implicit fanout API. If that system
needs multiple downstream consumers, it owns their buffering, ordering, drop,
retry, and failure policy. Prefer `MulticastOutput` for core-managed,
backpressure-coupled outputs and `PrioritizedOutput` for a primary output with
non-blocking observers.

## TtsRequestHandle.synthesisResult (Output Artifact)

`synthesisResult` completes once synthesis and the primary output's writing
lifecycle reach a terminal state. It always resolves to one of:

- `TtsSynthesisCompletedResult`, containing the `AudioArtifact` returned by
  `TtsOutput.finishWrite()`;
- `TtsSynthesisStoppedResult`, containing why the request ended without an
  artifact;
- `TtsSynthesisFailedResult`, containing the request error.

If cancellation interrupts `finishWrite()` before it returns an artifact,
the request stops and the queue can continue after cleanup. A successfully
returned artifact still counts as completed when a stop races finalization.
An output error without cancellation follows the configured failure policy.

It does not wait for physical speaker playback. A `PlaybackAudioArtifact`
therefore means that audio was handed to the playback backend, not that the
device has finished playing it. Use request playback events for device-level
completion or failure.

## Playback outputs

Implement TtsOutput and PlaybackControllableOutput for independent playback.
Expose PlaybackTimelineReporter for request-scoped progress. Observe writeContext.control?.whenCanceled
to unblock pending writes. For controllable outputs, audio produced before subscription
or while the listener is paused is discarded from the observation stream. Request
events report audioByteCount and audioSequenceNumber without retaining audio bytes.

## Development Commands

```bash
dart pub get
dart analyze
dart test
```

## Milestone Tags

Repository checkpoints are tagged as m1 through m6.
