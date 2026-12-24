import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:http/http.dart' as http;
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart'
    show AudioException;
import 'package:tts_flow_gemini/tts_flow_gemini.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter/tts_flow_flutter.dart';

import 'support/playback_test_host.dart';

import 'package:tts_flow_flutter_example/provider_playback_fixture.dart';

const _sampleAudioAsset = 'assets/audio/test_audio_yanfei.wav';
const _utteranceId = 'stream-audio-jitter-regression';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  group('Fragmented encoded stream', () {
    for (final provider in ['derived_aac', 'derived_opus']) {
      for (final gap in [Duration.zero, const Duration(milliseconds: 2500)]) {
        playbackTest(
          '$provider gap=${gap.inMilliseconds}ms completes',
          () async {
            final source = await ProviderPlaybackFixture.load(
              manifestAsset:
                  'assets/fixtures/$provider/continuous/manifest.json',
            );
            final result = await _runReplay(
              engine: ProviderPlaybackFixtureEngine(
                source.fragmented(supplyGap: gap),
              ),
            );
            expect(result.playbackFailedEvents, isEmpty);
            expect(result.playbackCompletedEvents, hasLength(1));
            // 必须播放完整语音，不能仅解码到第一帧/页就报告成功。
            expect(
              result
                  .playbackCompletedEvents
                  .single
                  .playedDuration
                  ?.inMilliseconds,
              inInclusiveRange(2600, 3000),
            );
            expect(
              result.waitingEvents,
              gap == Duration.zero ? isEmpty : isNotEmpty,
            );
            for (final event in result.waitingEvents) {
              expect(event.requestKey, result.requestKey);
            }
          },
          timeout: const Timeout(Duration(seconds: 30)),
        );
      }
      playbackTest('$provider corrupt fragmented payload fails once', () async {
        final fixture = await ProviderPlaybackFixture.load(
          manifestAsset: 'assets/fixtures/$provider/invalid/manifest.json',
        );
        await _expectCorruptInput(fixture);
      }, timeout: const Timeout(Duration(seconds: 30)));
    }
  });

  group('Encoded speech fixtures', () {
    playbackTest('edge_mp3 underflow after confirmed playback', () async {
      final fixture = await ProviderPlaybackFixture.load(
        manifestAsset: 'assets/fixtures/edge_mp3/continuous/manifest.json',
      );
      final playing = Completer<void>();
      final result = await _runReplay(
        playingSignal: playing,
        engine: ProviderPlaybackFixtureEngine(
          fixture,
          beforeChunk: (index) async {
            if (index != 10) return;
            await playing.future;
            await Future<void>.delayed(const Duration(milliseconds: 2510));
          },
        ),
      );
      expect(result.waitingEvents, isNotEmpty);
      for (final waiting in result.waitingEvents) {
        expect(waiting.requestKey, result.requestKey);
      }
      expect(result.playbackFailedEvents, isEmpty);
      expect(result.playbackCompletedEvents, hasLength(1));
      expect(
        result.playbackCompletedEvents.single.playedDuration?.inMilliseconds,
        inInclusiveRange(7500, 8100),
      );
    }, timeout: const Timeout(Duration(seconds: 30)));

    for (final provider in [
      'edge_mp3',
      'mimo_mp3',
      'derived_aac',
      'derived_opus',
    ]) {
      for (final kind in ['continuous', 'jitter', 'invalid']) {
        playbackTest('$provider $kind native playback', () async {
          final fixture = await ProviderPlaybackFixture.load(
            manifestAsset: 'assets/fixtures/$provider/$kind/manifest.json',
          );
          if (kind == 'invalid') return _expectCorruptInput(fixture);
          if (kind == 'jitter' && provider.startsWith('derived_')) {
            // 两个独立文件各有自己的编码头和尾部，仍按清单延迟供应第二段。
            await _replayPlaylist(fixture);
            return;
          }
          final edgeGap = provider == 'edge_mp3' && kind == 'jitter';
          final playing = Completer<void>();
          bool? playingBeforeSecond;
          final result = await _runReplay(
            playingSignal: playing,
            engine: ProviderPlaybackFixtureEngine(
              fixture,
              beforeChunk: edgeGap
                  ? (index) async {
                      if (index == 1) playingBeforeSecond = playing.isCompleted;
                    }
                  : null,
            ),
          );
          expect(
            result.playbackFailedEvents,
            isEmpty,
            reason: _describeRequestFailures(result.playbackFailedEvents)
                .join('; '),
          );
          expect(result.playbackCompletedEvents, hasLength(1));
          if (provider == 'edge_mp3') {
            // 防止只播放前几个分片便误报整句完成。
            expect(
              result
                  .playbackCompletedEvents
                  .single
                  .playedDuration
                  ?.inMilliseconds,
              inInclusiveRange(7500, 8100),
            );
          }
          for (final waiting in result.waitingEvents) {
            expect(waiting.requestKey, result.requestKey);
          }
          if (edgeGap) {
            // 首包仅含 120 ms，部分解码器需要第二包才能起播。
            expect(playingBeforeSecond, isNotNull);
            expect(playing.isCompleted, isTrue);
            debugPrint(
              'EDGE_GAP playingBeforeSecond=$playingBeforeSecond waits=${result.waitingEvents.length}',
            );
          }
          if (kind == 'jitter' && playingBeforeSecond != false) {
            expect(result.waitingEvents, isNotEmpty);
          }
        }, timeout: const Timeout(Duration(seconds: 30)));
      }
    }
  });

  group('Captured Gemini PCM', () {
    playbackTest('long fixture plays to completion', () async {
      final fixture = await ProviderPlaybackFixture.load(
        manifestAsset: 'assets/fixtures/gemini/long_continuous/manifest.json',
      );
      final byteCount = fixture.chunks.fold<int>(
        0,
        (sum, chunk) => sum + chunk.bytes.length,
      );
      expect(byteCount / (24000 * 2), inInclusiveRange(30, 60));
      final result = await _runReplay(
        engine: ProviderPlaybackFixtureEngine(fixture),
        playbackTimeout: const Duration(seconds: 75),
      );
      expect(result.playbackFailedEvents, isEmpty);
      expect(result.playbackCompletedEvents, hasLength(1));
      for (final waiting in result.waitingEvents) {
        expect(waiting.requestKey, result.requestKey);
      }
    }, timeout: const Timeout(Duration(seconds: 100)));

    for (final kind in ['continuous', 'jitter']) {
      playbackTest(
        '$kind replays recorded timing and completes once',
        () async {
          final fixture = await ProviderPlaybackFixture.load(
            manifestAsset: 'assets/fixtures/gemini/$kind/manifest.json',
          );
          final result = await _runReplay(
            engine: ProviderPlaybackFixtureEngine(fixture),
          );
          expect(result.playbackFailedEvents, isEmpty);
          expect(result.playbackCompletedEvents, hasLength(1));
          // 录制中的短间隔是否触发等待取决于原生启动时机，不能固定次数。
          // 每个等待都必须归属本次请求，且最终恢复到唯一的播放完成事件。
          for (final waiting in result.waitingEvents) {
            expect(waiting.requestKey, result.requestKey);
          }
          if (kind == 'jitter') {
            expect(result.waitingEvents, isNotEmpty);
          }
        },
        timeout: const Timeout(Duration(seconds: 30)),
      );
    }
    playbackTest(
      'invalid arrival metadata is rejected before playback',
      () async {
        await expectLater(
          ProviderPlaybackFixture.load(
            manifestAsset: 'assets/fixtures/gemini/invalid/manifest.json',
          ),
          throwsFormatException,
        );
      },
    );
  });

  playbackTest(
    'Gemini SDK mock transport plays existing PCM through TtsFlow',
    () async {
      // This is a transport simulation using the captured MiMo PCM bytes.
      // It is deliberately not represented as a live Gemini fixture.
      final fixture = await ProviderPlaybackFixture.load(
        manifestAsset: 'assets/fixtures/mimo/continuous/manifest.json',
      );
      final client = _GeminiFixtureClient(fixture);
      addTearDown(client.close);
      final result = await _runReplay(
        engine: GeminiTtsEngine(apiKey: 'offline-test-key', httpClient: client),
      );
      expect(result.playbackFailedEvents, isEmpty);
      expect(result.playbackCompletedEvents, hasLength(1));
      // mock 固定传输内容；原生播放的欠载次数仍取决于平台调度。
      for (final waiting in result.waitingEvents) {
        expect(waiting.requestKey, result.requestKey);
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  group('Synthetic MP3 (offline)', () {
    for (final kind in ['continuous', 'jitter', 'invalid']) {
      playbackTest('$kind MP3 replay', () async {
        final fixture = await ProviderPlaybackFixture.load(
          manifestAsset: 'assets/fixtures/synthetic_mp3/$kind/manifest.json',
        );
        if (kind == 'invalid') return _expectCorruptInput(fixture);
        final result = await _runReplay(
          engine: ProviderPlaybackFixtureEngine(fixture),
        );
        expect(result.playbackFailedEvents, isEmpty);
        expect(result.playbackCompletedEvents, hasLength(1));
        expect(result.waitingEvents, kind == 'jitter' ? isNotEmpty : isEmpty);
      }, timeout: const Timeout(Duration(seconds: 30)));
    }
  });

  group('Captured MiMo PCM', () {
    playbackTest('long fixture plays to completion', () async {
      final fixture = await ProviderPlaybackFixture.load(
        manifestAsset: 'assets/fixtures/mimo/long_continuous/manifest.json',
      );
      final bytes = fixture.chunks.fold<int>(
        0,
        (sum, chunk) => sum + chunk.bytes.length,
      );
      expect(bytes / (24000 * 2), inInclusiveRange(30, 60));
      final result = await _runReplay(
        engine: ProviderPlaybackFixtureEngine(fixture),
        playbackTimeout: const Duration(seconds: 75),
      );
      expect(result.playbackFailedEvents, isEmpty);
      expect(result.playbackCompletedEvents, hasLength(1));
      for (final waiting in result.waitingEvents) {
        expect(waiting.requestKey, result.requestKey);
      }
    }, timeout: const Timeout(Duration(seconds: 100)));

    for (final kind in ['continuous', 'jitter']) {
      playbackTest('$kind fixture completes with attributed waiting', () async {
        final fixture = await ProviderPlaybackFixture.load(
          manifestAsset: 'assets/fixtures/mimo/$kind/manifest.json',
        );
        final result = await _runReplay(
          engine: ProviderPlaybackFixtureEngine(fixture),
        );
        expect(result.playbackFailedEvents, isEmpty);
        expect(result.playbackCompletedEvents, hasLength(1));
        // continuous 的录制间隔也可能耗尽原生播放列表。
        for (final waiting in result.waitingEvents) {
          expect(waiting.requestKey, result.requestKey);
        }
        if (kind == 'jitter') {
          expect(result.waitingEvents, isNotEmpty);
        }
      }, timeout: const Timeout(Duration(seconds: 30)));
    }
    playbackTest(
      'invalid arrival metadata is rejected before playback',
      () async {
        await expectLater(
          ProviderPlaybackFixture.load(
            manifestAsset: 'assets/fixtures/mimo/invalid/manifest.json',
          ),
          throwsFormatException,
        );
      },
    );
  });

  group('StreamAudioOutput controlled jitter', () {
    playbackTest('a complete PCM/WAV source plays to completion', () async {
      final sample = await _loadSample();
      final result = await _runReplay(
        sample: sample,
        firstChunkBytes: sample.audioBytes.length,
        delayAfterReady: Duration.zero,
      );

      expect(result.waitingEvents, isEmpty);
      expect(result.playbackFailedEvents, isEmpty);
      expect(result.playbackCompletedEvents, hasLength(1));
    }, timeout: const Timeout(Duration(seconds: 30)));

    playbackTest(
      'continuous supply completes without stream underflow',
      () async {
        final sample = await _loadSample();
        final result = await _runReplay(
          sample: sample,
          firstChunkBytes: 32 * 1024,
          delayAfterReady: const Duration(milliseconds: 30),
        );

        expect(result.waitingEvents, isEmpty);
        expect(result.playbackFailedEvents, isEmpty);
        expect(result.playbackCompletedEvents, hasLength(1));
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );

    playbackTest(
      'controlled stream underflow recovers and completes once',
      () async {
        final sample = await _loadSample();
        final result = await _runReplay(
          sample: sample,
          firstChunkBytes: 4 * 1024,
          delayAfterReady: const Duration(milliseconds: 500),
        );

        expect(result.waitingEvents, hasLength(1));
        expect(result.waitingEvents.single.requestKey, result.requestKey);
        expect(result.playbackFailedEvents, isEmpty);
        expect(result.playbackCompletedEvents, hasLength(1));
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );
  });
}

Future<void> _replayPlaylist(ProviderPlaybackFixture fixture) async {
  final service = TtsFlow(
    engine: ProviderPlaybackFixtureEngine.playlist(fixture),
    defaultOutput: StreamAudioOutput(),
  );
  addTearDown(service.dispose);
  await service.init();
  final terminal = service.requestEvents
      .where(
        (event) =>
            event.type == TtsRequestEventType.requestPlaybackCompleted ||
            event.type == TtsRequestEventType.requestPlaybackFailed,
      )
      .take(2)
      .toList();
  final first = service.speak('first file');
  final next = service.speak('second file');
  final events = await terminal.timeout(const Duration(seconds: 15));
  expect(events.map((e) => e.requestKey), [first.requestKey, next.requestKey]);
  for (final event in events) {
    expect(
      event.type,
      TtsRequestEventType.requestPlaybackCompleted,
      reason: event.error.toString(),
    );
  }
  final padding = fixture.audioSpec.format == TtsAudioFormat.opus ? 0 : 100;
  expect(
    events.first.playedDuration?.inMilliseconds,
    inInclusiveRange(1000, 1000 + padding),
  );
  expect(
    events.last.playedDuration?.inMilliseconds,
    inInclusiveRange(1720, 1720 + padding),
  );
}

// 写入阶段识别的坏帧会使请求失败。封口后识别的坏帧只使播放失败。
// 等请求事件流关闭后核对唯一终态，避免在首个错误到达时漏掉重复通知。
Future<void> _expectCorruptInput(ProviderPlaybackFixture fixture) async {
  final service = TtsFlow(
    engine: ProviderPlaybackFixtureEngine(fixture),
    defaultOutput: StreamAudioOutput(),
  );
  try {
    await service.init();
    final request = service.speak('corrupt fixture');
    final events = request.events.toList();
    TtsError? writeError;
    try {
      await request.chunks.drain<void>();
    } on TtsError catch (error) {
      writeError = error;
    }
    final terminal = (await events)
        .where(
          (event) =>
              event.type == TtsRequestEventType.requestSynthesisFailed ||
              event.type == TtsRequestEventType.requestPlaybackFailed ||
              event.type == TtsRequestEventType.requestPlaybackCompleted,
        )
        .single;
    expect(terminal.requestKey, request.requestKey);
    if (writeError != null) {
      expect(terminal.type, TtsRequestEventType.requestSynthesisFailed);
      expect(terminal.error, same(writeError));
      expect(writeError.code, TtsErrorCode.outputWriteFailed);
      expect(
        writeError.cause,
        isA<AudioException>().having(
          (cause) => cause.code,
          'code',
          'malformedInput',
        ),
      );
    } else {
      expect(terminal.type, TtsRequestEventType.requestPlaybackFailed);
      expect(terminal.error?.code, TtsErrorCode.outputPlaybackFailed);
    }
  } finally {
    await service.dispose();
  }
}

Future<_ReplayResult> _runReplay({
  Duration playbackTimeout = const Duration(seconds: 15),
  _PcmSample? sample,
  int firstChunkBytes = 0,
  Duration delayAfterReady = Duration.zero,
  TtsEngine? engine,
  Completer<void>? playingSignal,
}) async {
  final backend = StreamAudioOutput();
  final firstPlaying = playingSignal ?? Completer<void>();
  final waitingEvents = <({String requestKey})>[];
  final playbackCompletedEvents = <TtsRequestEvent>[];
  final playbackFailedEvents = <TtsRequestEvent>[];
  late String requestKey;
  var started = false;
  final stateSub = backend.playbackStates.listen((event) {
    final state = event.snapshot.state.name;
    if (state == 'playing') {
      if (!firstPlaying.isCompleted) firstPlaying.complete();
      started = true;
    } else if (started && state == 'buffering') {
      waitingEvents.add((requestKey: event.requestKey));
      started = false;
    }
  });
  final service = TtsFlow(
    engine:
        engine ??
        _GatedReplayEngine(
          audioBytes: sample!.audioBytes,
          audioSpec: sample.audioSpec,
          firstChunkBytes: firstChunkBytes,
          delayAfterReady: delayAfterReady,
          firstPlaying: firstPlaying.future,
        ),
    defaultOutput: backend,
  );
  final requestSub = service.requestEvents.listen((event) {
    if (event.utteranceId != _utteranceId) {
      return;
    }
    switch (event.type) {
      case TtsRequestEventType.requestPlaybackCompleted:
        playbackCompletedEvents.add(event);
      case TtsRequestEventType.requestPlaybackFailed:
        playbackFailedEvents.add(event);
      default:
        break;
    }
  });

  try {
    await service.init();
    final request = service.speak(
      'controlled local audio replay',
      utteranceId: _utteranceId,
    );
    requestKey = request.requestKey;
    await request.chunks.drain<void>().timeout(playbackTimeout);
    await _waitForPlaybackTerminalEvent(
      timeout: playbackTimeout,
      playbackCompletedEvents: playbackCompletedEvents,
      playbackFailedEvents: playbackFailedEvents,
    );
    return _ReplayResult(
      requestKey: requestKey,
      waitingEvents: List.unmodifiable(waitingEvents),
      playbackCompletedEvents: List.unmodifiable(playbackCompletedEvents),
      playbackFailedEvents: List.unmodifiable(playbackFailedEvents),
    );
  } finally {
    await requestSub.cancel();
    await stateSub.cancel();
    await service.dispose();
  }
}

List<String> _describeRequestFailures(List<TtsRequestEvent> events) {
  return events
      .map(
        (event) =>
            '${event.error?.code}:${event.error?.message ?? '-'}:'
            'cause=${event.error?.cause ?? '-'}',
      )
      .toList(growable: false);
}

Future<void> _waitForPlaybackTerminalEvent({
  required Duration timeout,
  required List<TtsRequestEvent> playbackCompletedEvents,
  required List<TtsRequestEvent> playbackFailedEvents,
}) async {
  final stopwatch = Stopwatch()..start();
  while (playbackCompletedEvents.isEmpty && playbackFailedEvents.isEmpty) {
    if (stopwatch.elapsed > timeout) {
      throw TimeoutException('Timed out waiting for physical playback end.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<_PcmSample> _loadSample() async {
  final assetData = await rootBundle.load(_sampleAudioAsset);
  final wavBytes = Uint8List.fromList(
    assetData.buffer.asUint8List(
      assetData.offsetInBytes,
      assetData.lengthInBytes,
    ),
  );
  final header = WavHeader.parse(Uint8List.fromList(wavBytes.sublist(0, 44)));
  return _PcmSample(
    audioBytes: Uint8List.fromList(wavBytes.sublist(44)),
    audioSpec: TtsAudioSpec.pcm(header.toPcmDescriptor()),
  );
}

final class _GeminiFixtureClient extends http.BaseClient {
  _GeminiFixtureClient(this.fixture);
  final ProviderPlaybackFixture fixture;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      http.StreamedResponse(
        _body(),
        200,
        headers: {'content-type': 'text/event-stream'},
      );

  Stream<List<int>> _body() async* {
    final clock = Stopwatch()..start();
    for (final chunk in fixture.chunks) {
      final remaining = chunk.arrivalOffset - clock.elapsed;
      if (remaining > Duration.zero) await Future<void>.delayed(remaining);
      yield utf8.encode(
        'data: ${jsonEncode({
          'candidates': [
            {
              'content': {
                'role': 'model',
                'parts': [
                  {
                    'inlineData': {'mimeType': 'audio/L16;codec=pcm;rate=24000', 'data': base64Encode(chunk.bytes)},
                  },
                ],
              },
            },
          ],
        })}\n\n',
      );
    }
    yield utf8.encode('data: {"candidates":[{"finishReason":"STOP"}]}\n\n');
  }
}

final class _PcmSample {
  const _PcmSample({required this.audioBytes, required this.audioSpec});

  final Uint8List audioBytes;
  final TtsAudioSpec audioSpec;
}

final class _ReplayResult {
  const _ReplayResult({
    required this.requestKey,
    required this.waitingEvents,
    required this.playbackCompletedEvents,
    required this.playbackFailedEvents,
  });

  final String requestKey;
  final List<({String requestKey})> waitingEvents;
  final List<TtsRequestEvent> playbackCompletedEvents;
  final List<TtsRequestEvent> playbackFailedEvents;
}

final class _GatedReplayEngine with TtsEngineDefaults implements TtsEngine {
  _GatedReplayEngine({
    required Uint8List audioBytes,
    required this.audioSpec,
    required this.firstChunkBytes,
    required this.delayAfterReady,
    required this.firstPlaying,
  }) : _audioBytes = Uint8List.fromList(audioBytes);

  final Uint8List _audioBytes;
  final TtsAudioSpec audioSpec;
  final int firstChunkBytes;
  final Duration delayAfterReady;
  final Future<void> firstPlaying;

  @override
  String get engineId => 'controlled-local-replay';

  @override
  int get maxInputCharacterCount => 0;

  @override
  bool get supportsStreaming => true;

  @override
  Set<AudioCapability> get outAudioCapabilities {
    final descriptor = audioSpec.requirePcm;
    return {
      PcmCapability(
        sampleRatesHz: {descriptor.sampleRateHz},
        bitsPerSample: {descriptor.bitsPerSample},
        channels: {descriptor.channels},
        encodings: {descriptor.encoding},
      ),
    };
  }

  @override
  Future<List<TtsVoice>> getAvailableVoices({String? locale}) async {
    return const [TtsVoice(voiceId: 'controlled-replay', isDefault: true)];
  }

  @override
  Future<TtsVoice> getDefaultVoice() async {
    return const TtsVoice(voiceId: 'controlled-replay', isDefault: true);
  }

  @override
  Future<TtsVoice> getDefaultVoiceForLocale(String locale) => getDefaultVoice();

  @override
  Future<void> init() async {}

  @override
  Stream<TtsChunk> synthesize(
    TtsRequest request,
    SynthesisControl control,
    TtsAudioSpec resolvedFormat,
  ) async* {
    if (audioSpec != resolvedFormat) {
      throw StateError('The replay engine received an unexpected audio spec.');
    }
    final split = firstChunkBytes.clamp(1, _audioBytes.length).toInt();
    yield TtsAudioChunk(
      requestKey: request.requestKey,
      sequenceNumber: 0,
      bytes: Uint8List.fromList(_audioBytes.sublist(0, split)),
      audioSpec: audioSpec,
      isLastChunk: split == _audioBytes.length,
      timestamp: DateTime.now().toUtc(),
    );

    if (split == _audioBytes.length) {
      return;
    }

    await firstPlaying;
    if (control.isCanceled) {
      return;
    }
    await Future<void>.delayed(delayAfterReady);
    if (control.isCanceled) {
      return;
    }

    yield TtsAudioChunk(
      requestKey: request.requestKey,
      sequenceNumber: 1,
      bytes: Uint8List.fromList(_audioBytes.sublist(split)),
      audioSpec: audioSpec,
      isLastChunk: true,
      timestamp: DateTime.now().toUtc(),
    );
  }

  @override
  Future<void> dispose() async {}
}
