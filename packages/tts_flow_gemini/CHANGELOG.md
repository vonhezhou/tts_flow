# Changelog

## 0.4.0

- Align the Git distribution with tts_flow_dart 0.4.0.

## 0.3.1

- Add `tts_flow.dart` to import the matching core API and adapter together.
- Resolve tts_flow_dart from the same Git checkout as the engine, without a hosted dependency or an app override.

## 0.3.0

- Reject non-mono audio and conflicting sample rates on every SSE audio part.

- Limit SSE events to 1 MiB by default with `maxSseEventBytes` and bound HTTP
  error body processing to 16 KiB. Preserve status-based errors.

- Cancel in-flight synthesis while waiting for headers or SSE data. Keep the shared HTTP client available for subsequent requests.

- Refresh test and lint dependency constraints for the updated workspace SDK.
- Require `googleai_dart` 13.1.0 or newer within 13.x without changing the synthesis API.
- Raise the minimum Dart version to 3.12 to match the SDK requirement.

## 0.2.0

- Added streaming Gemini 3.1 Flash TTS through `googleai_dart`.
- Added offline protocol tests and an opt-in TtsFlow live contract/capture tool.
