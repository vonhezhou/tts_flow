import 'dart:convert';
import 'dart:typed_data';

import 'package:tts_flow_dart/tts_flow_dart.dart';

// 每个请求只选一个完整文件，文件内的分块仍由 FileTtsEngine 交付。
final class MixedFiles with TtsEngineDefaults implements TtsEngine {
  new(Map<String, dynamic> files, {Uint8List? interrupted}) {
    for (final entry in const {
      'MP3': TtsAudioSpec.mp3(),
      'ADTS': TtsAudioSpec.aac(),
      'OGG': TtsAudioSpec.opus(),
    }.entries) {
      _engines[entry.value.format.name] = FileTtsEngine(
        engineId: entry.key,
        chunkSizeBytes: 997,
        provider: RawBytesContentProvider(
          bytes: base64Decode(files[entry.key] as String),
          audioSpec: entry.value,
        ),
      );
    }
    if (interrupted != null) {
      _engines['interrupted'] = FileTtsEngine(
        engineId: 'interrupted',
        chunkSizeBytes: 997,
        provider: RawBytesContentProvider(
          bytes: interrupted,
          audioSpec: const TtsAudioSpec.opus(),
        ),
      );
    }
  }

  new providers(List<FileContentProvider> providers) {
    for (final provider in providers) {
      final key = provider.audioSpec.format.name;
      _engines[key] = FileTtsEngine(
        engineId: key,
        chunkSizeBytes: 997,
        provider: provider,
      );
    }
  }

  final _engines = <String, FileTtsEngine>{};
  @override
  String get engineId => 'mixed-files';
  @override
  int get maxInputCharacterCount => 0;
  @override
  bool get supportsStreaming => true;
  @override
  Set<AudioCapability> get outAudioCapabilities => {
    for (final engine in _engines.values) ...engine.outAudioCapabilities,
  };
  @override
  Future<List<TtsVoice>> getAvailableVoices({String? locale}) =>
      _engines.values.first.getAvailableVoices(locale: locale);
  @override
  Future<TtsVoice> getDefaultVoice() => _engines.values.first.getDefaultVoice();
  @override
  Future<TtsVoice> getDefaultVoiceForLocale(String locale) =>
      _engines.values.first.getDefaultVoiceForLocale(locale);
  @override
  Future<void> init() async {
    for (final engine in _engines.values) {
      await engine.init();
    }
  }

  @override
  Future<void> dispose() async {
    for (final engine in _engines.values) {
      await engine.dispose();
    }
  }

  @override
  Stream<TtsChunk> synthesize(
    TtsRequest request,
    SynthesisControl control,
    TtsAudioSpec resolvedFormat,
  ) {
    final expected = request.text == 'interrupted'
        ? TtsAudioFormat.opus.name
        : request.text;
    if (resolvedFormat.format.name != expected) {
      throw StateError('Unexpected negotiated format: $resolvedFormat');
    }
    return _engines[request.text]!.synthesize(request, control, resolvedFormat);
  }
}

Future<void> playRequests(
  TtsFlow flow, {
  required int total,
  required bool mixed,
  required void Function(int completed, int elapsedMs) sample,
  int formatOffset = 0,
  List<int>? completionTimes,
}) async {
  final durationMs = mixed ? 384 : 300;
  flow.sampleRateHz = 48000;
  // 只保留当前和后继句柄，不监听 chunks，也不保存历史事件。
  TtsRequestHandle enqueue(int index) {
    if (!mixed) return flow.speak('next');
    const formats = [
      TtsAudioFormat.mp3,
      TtsAudioFormat.aac,
      TtsAudioFormat.opus,
    ];
    flow.preferredFormat = formats[(index + formatOffset) % formats.length];
    return flow.speak(flow.preferredFormat.name);
  }

  final pending = [enqueue(0), enqueue(1)];
  final clock = Stopwatch()..start();
  for (var count = 1; count <= total; count++) {
    final item = pending.removeAt(0);
    final end = await item.events.last.timeout(const Duration(seconds: 5));
    completionTimes?.add(DateTime.now().microsecondsSinceEpoch);
    // 直接核对终态，减少首次检查与后继音频回执争用应用线程的时间。
    if (end.type != TtsRequestEventType.requestPlaybackCompleted ||
        end.requestKey != item.requestKey ||
        end.playedDuration != Duration(milliseconds: durationMs) ||
        item.hasActivePlayback) {
      throw StateError(
        '$count expected ${item.requestKey} completed at ${durationMs}ms, '
        'got ${end.requestKey} ${end.type} ${end.playedDuration}, '
        'active=${item.hasActivePlayback}',
      );
    }
    final synthesis = await item.synthesisResult;
    if (synthesis is! TtsSynthesisCompletedResult) {
      throw StateError(
        'Request $count synthesis ended with ${synthesis.runtimeType}',
      );
    }
    completionTimes?.add(DateTime.now().microsecondsSinceEpoch);
    if (count < total - 1) pending.add(enqueue(count + 1));
    completionTimes?.add(DateTime.now().microsecondsSinceEpoch);
    if (count % 20 == 0 || count == total) {
      sample(count, clock.elapsedMilliseconds);
    }
  }
}
