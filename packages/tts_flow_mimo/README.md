# tts_flow_mimo

Optional Xiaomi MiMo V2.5 TTS adapter for `tts_flow_dart`.

For Git installs, use the bundled core entry point. The engine and core resolve
from one commit, without a separate hosted dependency or an override.

```yaml
dependencies:
  tts_flow_mimo:
    git:
      url: https://github.com/vonhezhou/tts_flow.git
      ref: v0.4.0
      path: packages/tts_flow_mimo
```

```dart
import 'package:tts_flow_mimo/tts_flow.dart';

Future<void> synthesize(String apiKey) async {
  final flow = TtsFlow(
    engine: MimoTtsEngine(apiKey: apiKey),
    defaultOutput: WavFileOutput('speech.wav'),
  );
  try {
    await flow.init();
    flow.preferredFormat = TtsAudioFormat.pcm;
    final request = flow.speak('你好，TtsFlow。');
    await request.chunks.drain<void>();
  } finally {
    await flow.dispose();
  }
}
```

The adapter uses `https://api.xiaomimimo.com/v1/chat/completions` with
`stream: true` and `audio.format: pcm16`. It exposes 24 kHz, 16-bit, mono PCM.

When the first SSE audio event contains at least two complete PCM16 samples
and no partial sample, the adapter immediately emits all but its last sample.
For PCM16 events aligned to complete samples, each subsequent event releases
the previous sample and all but its own last sample in one chunk. The adapter
retains just one sample for the final marker, so the second packet can play
before the third arrives. Concatenate chunks in order and use `isLastChunk`
for completion. Chunk boundaries can differ from SSE events.

For client-side measurements, set `engine.onStage` before starting synthesis.
The synchronous observer receives the request key and a `MimoStage` enum.
It reports submission to the HTTP client, response headers, the presence of
a Server-Timing header if supplied, the first nonempty body block (possibly
SSE metadata), and the first decoded PCM event. It exposes no header values,
credentials, text or audio. Keep the observer fast. Its exceptions are ignored.
The send-to-headers interval includes transport and service work.

Cancellation stops waiting for response headers or SSE data and signals the
individual HTTP request. Shared clients remain open. An injected HTTP client
must support `http.Abortable` to interrupt the underlying network operation.

Set `requireDone: true` when a consumer needs to distinguish a complete
stream from a clean EOF after partial audio. Missing `[DONE]` or a completed
stream without audio yields a network error. Set `bodyIdleTimeout` to bound
the wait between response body events, including the wait for the first one.
An idle timeout yields `TtsErrorCode.timeout`. Both checks are opt-in.

The constructor option `maxSseEventBytes` defaults to 1 MiB per SSE event.
It counts UTF-8 bytes including field names and normalized line endings,
excluding the terminating blank line. A larger event fails the request with
`TtsErrorCode.unsupportedFormat`. Error response processing stops at 16 KiB
and preserves HTTP status classification. These limits do not bound transport
buffers or total process memory.

Use `TtsRequest.params` for MiMo-specific controls:

- `mimoInstruction` (`String`): natural-language style control.
- `mimoVoiceDesignPrompt` (`String`): voice-design prompt when model is
  `mimo-v2.5-tts-voicedesign`.
- `mimoOptimizeTextPreview` (`bool`): MiMo text optimization switch.

For voice cloning, use a `TtsVoice` whose `voiceId` is the documented
`data:audio/...;base64,...` value.

`MimoTtsEngine.requestTimeout` controls the response header deadline (30 seconds
by default). Cancel an active request through its `TtsRequestHandle`.
