import 'dart:async';
import 'dart:typed_data';

import 'package:tts_flow_dart/src/core/audio_capability.dart';
import 'package:tts_flow_dart/src/core/audio_spec.dart';
import 'package:tts_flow_dart/src/core/synthesis_control.dart';
import 'package:tts_flow_dart/src/core/tts_chunk.dart';
import 'package:tts_flow_dart/src/core/tts_engine.dart';
import 'package:tts_flow_dart/src/core/tts_errors.dart';
import 'package:tts_flow_dart/src/core/tts_request.dart';
import 'package:tts_flow_dart/src/core/tts_voice.dart';
import 'package:tts_flow_dart/src/engine/file/file_content_provider.dart';

/// A deterministic engine that streams bytes from a [FileContentProvider]
/// regardless of request text.
final class FileTtsEngine with TtsEngineDefaults implements TtsEngine {
  FileTtsEngine({
    required this.engineId,
    required this.provider,
    this.chunkSizeBytes = 4096,
    this.maxBytesPerSecond,
    this.supportsStreaming = true,
    List<TtsVoice>? voices,
  }) : assert(chunkSizeBytes > 0),
       _voices = List.unmodifiable(
         (voices == null || voices.isEmpty)
             ? const [
                 TtsVoice(
                   voiceId: 'file-engine-default',
                   locale: 'und',
                   displayName: 'File Engine Default',
                   isDefault: true,
                 ),
               ]
             : voices,
       ) {
    final bytesPerSecond = maxBytesPerSecond;
    if (bytesPerSecond != null && bytesPerSecond <= 0) {
      throw ArgumentError.value(
        maxBytesPerSecond,
        'maxBytesPerSecond',
        'Must be greater than zero when provided.',
      );
    }
  }

  @override
  final String engineId;

  @override
  final int maxInputCharacterCount = 0;

  final FileContentProvider provider;

  TtsAudioSpec get audioSpec => provider.audioSpec;

  final int chunkSizeBytes;
  final int? maxBytesPerSecond;

  @override
  final bool supportsStreaming;

  final List<TtsVoice> _voices;

  @override
  Set<AudioCapability> get outAudioCapabilities =>
      provider.supportedCapabilities;

  @override
  Future<List<TtsVoice>> getAvailableVoices({String? locale}) async {
    if (locale == null || locale.trim().isEmpty) {
      return _voices;
    }
    final normalized = _normalizeLocale(locale);
    return _voices
        .where((voice) {
          return _localeMatches(voice.locale, normalized);
        })
        .toList(growable: false);
  }

  @override
  Future<TtsVoice> getDefaultVoice() async {
    return _voices.firstWhere(
      (voice) => voice.isDefault,
      orElse: () => _voices.first,
    );
  }

  @override
  Future<TtsVoice> getDefaultVoiceForLocale(String locale) async {
    final normalized = _normalizeLocale(locale);
    final scoped = await getAvailableVoices(locale: normalized);
    if (scoped.isNotEmpty) {
      return scoped.firstWhere(
        (voice) => voice.isDefault,
        orElse: () => scoped.first,
      );
    }
    return getDefaultVoice();
  }

  @override
  Stream<TtsChunk> synthesize(
    TtsRequest request,
    SynthesisControl control,
    TtsAudioSpec resolvedFormat,
  ) async* {
    if (!supportsSpec(resolvedFormat)) {
      throw TtsError(
        code: TtsErrorCode.unsupportedFormat,
        message:
            'Resolved audio spec is not supported by this provider: '
            '$resolvedFormat',
        requestKey: request.requestKey,
      );
    }

    if (control.isCanceled) return;
    final stopwatch = Stopwatch()..start();
    var sequence = 0;
    var sentBytes = 0;
    Uint8List? pendingChunk;

    final realAudioSpec = provider.audioSpec;

    final source = StreamIterator(provider.readChunks(chunkSizeBytes));
    Completer<void>? pacing;
    // 只注册一次，避免每次限速都向同一个取消信号追加回调。
    control.whenCanceled.then((_) {
      final wait = pacing;
      if (wait != null && !wait.isCompleted) wait.complete();
      return source.cancel();
    }).ignore();
    try {
      while (!control.isCanceled && await source.moveNext()) {
        if (control.isCanceled) return;
        final chunkBytes = source.current;

        final bytesPerSecond = maxBytesPerSecond;
        if (bytesPerSecond != null) {
          final afterChunkBytes = sentBytes + chunkBytes.length;
          final expectedElapsedMicros =
              ((afterChunkBytes * Duration.microsecondsPerSecond) /
                      bytesPerSecond)
                  .ceil();
          final waitMicros =
              expectedElapsedMicros - stopwatch.elapsedMicroseconds;
          if (waitMicros > 0) {
            final wait = pacing = Completer<void>();
            final timer = Timer(
              Duration(microseconds: waitMicros),
              wait.complete,
            );
            await wait.future;
            timer.cancel();
            pacing = null;
            if (control.isCanceled) return;
          }
        }

        if (pendingChunk != null) {
          yield TtsAudioChunk(
            requestKey: request.requestKey,
            sequenceNumber: sequence,
            bytes: pendingChunk,
            audioSpec: realAudioSpec,
            isLastChunk: false,
            timestamp: DateTime.now().toUtc(),
          );
          sequence += 1;
        }

        pendingChunk = chunkBytes;
        sentBytes += chunkBytes.length;
      }
    } finally {
      await source.cancel();
    }

    if (pendingChunk != null && !control.isCanceled) {
      yield TtsAudioChunk(
        requestKey: request.requestKey,
        sequenceNumber: sequence,
        bytes: pendingChunk,
        audioSpec: realAudioSpec,
        isLastChunk: true,
        timestamp: DateTime.now().toUtc(),
      );
    }
  }

  @override
  Future<void> init() async {}

  @override
  Future<void> dispose() async {}

  String _normalizeLocale(String locale) {
    return locale.trim().replaceAll('_', '-').toLowerCase();
  }

  bool _localeMatches(String? voiceLocale, String normalizedLocale) {
    if (voiceLocale == null || voiceLocale.isEmpty) {
      return false;
    }
    final normalizedVoiceLocale = _normalizeLocale(voiceLocale);
    if (normalizedVoiceLocale == normalizedLocale) {
      return true;
    }
    final language = normalizedLocale.split('-').first;
    return normalizedVoiceLocale == language ||
        normalizedVoiceLocale.startsWith('$language-');
  }
}
