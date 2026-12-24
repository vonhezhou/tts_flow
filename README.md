# tts_flow

[Default playback acceptance results](docs/default_playback_acceptance.md)

[Android and iOS device acceptance](docs/mobile_acceptance.md)

`tts_flow` is an extensible online-TTS streaming framework for Dart and
Flutter. It keeps provider audio encoded on the low-latency playback path
whenever the target player supports that format.

for dart: [tts_flow_dart](./packages/tts_flow_dart/README.md)

for flutter: [tts_flow_flutter](./packages/tts_flow_flutter/README.md)

Architecture, scope, and extension boundaries: [architecture](./docs/architecture.md).
Migration and release baseline: [migrating to 0.2](./docs/migrating_to_0_2.md).
Provider stream-fixture policy: [provider playback fixtures](./docs/provider_playback_fixtures.md).

Provider setup and offline validation: [tts_flow_mimo](./packages/tts_flow_mimo/README.md) and
[tts_flow_gemini](./packages/tts_flow_gemini/README.md).

Run `flutter pub get` at the root. Pub fetches all seven stream_audio packages from the same pinned public Git revision over HTTPS. No sibling checkout is required. See the [standalone Flutter setup](packages/tts_flow_flutter/README.md). See the [playback migration plan](./docs/stream_audio_migration.md).

The maintained online adapters are MiMo and Gemini. Azure and OpenAI adapters
are no longer included; third-party providers can implement `TtsEngine`.
Ordinary checks use committed fixtures and do not consume provider quota.

The [Flutter example](./apps/tts_flow_flutter_example/README.md) can switch
sources in the UI and save development MiMo/Gemini keys locally. It also has
an experimental Edge source, restricted to the demonstration app.

## Automated checks

Workspace development requires Dart 3.13 / Flutter 3.47 or newer because
`very_good_analysis 11` requires Dart 3.13. Local development and CI share the
Flutter 3.47.8 pin in [`.fvmrc`](./.fvmrc) (Dart 3.13.7).
The Flutter adapter now requires Flutter 3.47 and Dart 3.13. The Gemini adapter separately requires Dart 3.12 for
`googleai_dart 13`.

Use `fvm flutter pub get` and `fvm dart run melos run check` in this workspace.
Install the pinned SDK with `fvm install` first. CI reads `.fvmrc` through
`flutter-action`; it does not require installing FVM. The shared workspace
resolution uses Melos 8.10 and coverage 1.16. Flutter SDK-pinned dependencies
remain on the compatible versions reported by `fvm flutter pub outdated`.
If a configured artifact mirror has not synchronized this patch yet, install
with `FLUTTER_STORAGE_BASE_URL=https://storage.flutter-io.cn fvm install`.

- `CI` runs static analysis, package unit tests, and example asset/reader tests
  plus Python fixture-tool tests on pull requests and pushes to `main`.
  It uploads Dart-core and Flutter-adapter LCOV reports as a workflow artifact
  and rejects either report below the current 76% line-coverage baseline.
- `macOS playback regression` provides manually triggered native stream_audio
  jitter and playback-control diagnostics.
- [Desktop playback](.github/workflows/desktop-playback.yml) runs on demand
  on Windows and Linux. It checks the pinned plugin and example with virtual
  outputs, local audio fixtures and native decoders. Linux also captures the
  PulseAudio monitor. See the [test guide](docs/playback_regression.md).
  Deterministic playback regressions run with a controlled `AudioConnection` in `CI`.
  Test boundaries, target coverage and the remaining device evidence are
  recorded in [platform verification](./docs/platform_verification.md).
- `Provider live contracts` runs weekly only when the MiMo GitHub Actions
  secret is configured. It sends a short fixed text and checks that the audio
  stream is non-empty, complete, and in the expected format. Configure
  `MIMO_API_KEY` only when you intend to run the MiMo live check.
- Git tag `v0.4.0` versions all four packages together. The Flutter adapter
  uses the stream_audio v0.2.0 tag. CI checks the resolved commit. See the [Git installation guide](packages/tts_flow_flutter/README.md).
  CI checks standalone consumers and builds the example in release mode on
  Android, iOS (unsigned), Windows and Linux. These builds do not test playback.
- `Release validation` is available manually for the Dart core. The three adapters currently use Git distribution. A
  pub.dev validation tag must identify exactly one package — for example
  `tts_flow_dart-v0.2.1` — and must match that package's `pubspec.yaml` version
  and top-level changelog entry before its publish dry-run begins.
