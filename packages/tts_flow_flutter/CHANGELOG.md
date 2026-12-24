# Changelog

## Unreleased

- Replace `SpeakerOutput`, `SpeakerBackend` and the just_audio dependency with
  `StreamAudioOutput` backed by `stream_audio.AudioSequence`.
- Pin stream_audio to public Git commit `54bd194` and resolve the core from the same tts_flow checkout. Publishing to pub.dev remains disabled.
- Upgrade `audio_decoder` to 0.8.1; keep the complete-payload conversion API.
- Add native MP3 decoding and 24/16 kHz PCM resampling regressions.
- Upgrade development lint rules to `very_good_analysis` 11 (Dart 3.13 tooling).
  Require Flutter 3.47 and Dart 3.13.

## 0.2.0

- Declared `tts_flow_flutter` as a publishable public Flutter adapter package.
- Documented encoded-audio direct playback, explicit Decoder conversion, and
  the JustAudioBackend platform contract.
- Updated the core dependency to `tts_flow_dart ^0.2.0`.
