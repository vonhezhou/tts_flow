# Changelog

## 0.4.0

- Deliver subsequent PCM packets promptly to reduce playback underruns.

## 0.3.1

- Add `tts_flow.dart` to import the matching core API and adapter together.
- Resolve tts_flow_dart from the same Git checkout as the engine, without a hosted dependency or an app override.

## 0.3.0

- Add opt-in `requireDone` and `bodyIdleTimeout` for detecting interrupted
  or stalled synthesis streams.

- Add optional `onStage` diagnostics for HTTP submission, response headers,
  initial body data and the first decoded PCM event.

- Start streaming aligned multi-sample PCM from the first audio event without
  waiting for another event. Preserve sample order and the final chunk marker.

- Limit SSE events to 1 MiB by default with `maxSseEventBytes` and bound HTTP
  error body processing to 16 KiB. Preserve status-based errors.
- Release the response on `[DONE]` and report malformed SSE payloads as
  `unsupportedFormat`.

- Cancel in-flight synthesis while waiting for headers or SSE data. Keep the shared HTTP client available for subsequent requests.

- Update `http` to 1.6 and refresh test/lint constraints without changing the
  transport or synthesis API.

## 0.2.0

- Updated the core dependency to `tts_flow_dart ^0.2.0`.
- Documented transport timeout ownership and a runnable setup example.
