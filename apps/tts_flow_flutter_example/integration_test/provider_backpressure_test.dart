import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter/tts_flow_flutter.dart';
import 'package:tts_flow_gemini/tts_flow_gemini.dart';
import 'package:tts_flow_mimo/tts_flow_mimo.dart';

import 'package:tts_flow_flutter_example/provider_playback_fixture.dart';
import 'support/provider_sse.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test(
    'captured MP3 backpressure releases the source on session stop',
    () async {
      Future<ProviderPlaybackFixture> load(String kind) =>
          ProviderPlaybackFixture.load(
            manifestAsset: 'assets/fixtures/mimo_mp3/$kind/manifest.json',
          );

      final source = _Mp3Source(
        await load('long_continuous'),
        await load('continuous'),
      );
      final output = StreamAudioOutput();
      final flow = TtsFlow(
        engine: FileTtsEngine(
          engineId: 'captured-mp3',
          provider: source,
          chunkSizeBytes: 8192,
        ),
        defaultOutput: output,
      );
      await flow.init();
      addTearDown(flow.dispose);
      final started = output.playbackPositionEvents.first;
      final done = output.playbackCompletedEvents.first;
      final first = flow.speak('blocked');
      var accepted = 0;
      final closed = first.chunks.forEach((_) => accepted++);
      expect((await started).requestKey, first.requestKey);
      await first.pausePlayback();
      // 即使最后一块的原始到达时间已过，暂停也应阻止源继续交付。
      await Future<void>.delayed(source.long.chunks.last.arrivalOffset);
      final reads = source.reads;
      expect(reads, inExclusiveRange(0, source.long.chunks.length));
      expect(source.released.isCompleted, isFalse);
      // 一个块在等待设备写入，FileTtsEngine 另预读一个块以判断末块。
      expect(reads - accepted, 2);
      await flow.stopSession();
      await source.released.future;
      await closed;
      expect(await first.synthesisResult, isA<TtsSynthesisStoppedResult>());
      final next = flow.speak('recovery');
      expect(await next.synthesisResult, isA<TtsSynthesisCompletedResult>());
      final played = await done;
      expect(played.requestKey, next.requestKey);
      expect(
        played.playedDuration?.inMilliseconds,
        inInclusiveRange(2600, 3000),
      );
      expect(source.reads, reads);
      debugPrint(
        'MP3 reads=$reads accepted=$accepted recovery=${played.playedDuration}',
      );
    },
  );
  for (final gemini in [false, true]) {
    final name = gemini ? 'Gemini' : 'MiMo';
    test('$name native PCM backpressure, cancel and recovery', () async {
      final output = StreamAudioOutput();
      final feed = Completer<void>();
      final released = Completer<void>();
      var requests = 0;
      var reads = 0;
      Stream<List<int>> body(bool first) async* {
        if (!first) {
          yield audioEvent(gemini, Uint8List(9600));
          if (gemini) yield geminiStop;
          return;
        }
        try {
          // 两个短事件足以打开设备。只暂停播放器，保持合成端可读。
          yield audioEvent(gemini, Uint8List(480));
          yield audioEvent(gemini, Uint8List(480));
          await feed.future;
          final packet = audioEvent(gemini, Uint8List(48000));
          for (var i = 0; i < 128; i++) {
            reads++;
            yield packet;
          }
          if (gemini) yield geminiStop;
        } finally {
          released.complete();
        }
      }

      final client = MockClient.streaming((_, _) async {
        return http.StreamedResponse(body(++requests == 1), 200);
      });
      final flow = TtsFlow(
        engine: gemini
            ? GeminiTtsEngine(apiKey: 'fake', httpClient: client)
            : MimoTtsEngine(apiKey: 'fake', httpClient: client),
        defaultOutput: output,
      );
      await flow.init();
      addTearDown(() async {
        if (!feed.isCompleted) feed.complete();
        await flow.dispose();
      });
      final firstWrite = flow.requestEvents.firstWhere(
        (event) => event.type == TtsRequestEventType.requestChunkReceived,
      );
      final handle = flow.speak('blocked');
      await firstWrite;
      await handle.pausePlayback();
      final full = output.playbackStates.where(
        (event) =>
            event.snapshot.state.name == 'paused' &&
            event.snapshot.buffered >= const Duration(milliseconds: 500),
      );
      final saturated = full.first;
      feed.complete();
      final snapshot = (await saturated).snapshot;
      final pausedAt = reads;
      final next = (await full.first).snapshot;
      expect(next.buffered, snapshot.buffered);
      expect(reads, pausedAt);
      expect(reads, inInclusiveRange(1, 127));
      expect(released.isCompleted, isFalse);
      await flow.stopSession();
      await released.future;
      expect(await handle.synthesisResult, isA<TtsSynthesisStoppedResult>());
      expect(reads, pausedAt);
      final finished = output.playbackCompletedEvents.first;
      final recovery = flow.speak('recovery');
      expect(
        await recovery.synthesisResult,
        isA<TtsSynthesisCompletedResult>(),
      );
      final played = await finished;
      expect(played.requestKey, recovery.requestKey);
      expect(played.playedDuration, const Duration(milliseconds: 200));
      debugPrint(
        '$name buffered=${snapshot.buffered} pulls=$reads recovery=${played.playedDuration}',
      );
    });
  }
}

// 同一次请求的全部事件共用一个解码器。记录源读取次数，区分预读和设备确认。
final class _Mp3Source implements FileContentProvider {
  _Mp3Source(this.long, this.short);
  final ProviderPlaybackFixture long, short;
  final released = Completer<void>();
  int reads = 0;
  @override
  TtsAudioSpec get audioSpec => long.audioSpec;
  @override
  Set<AudioCapability> get supportedCapabilities => const {Mp3Capability()};

  @override
  Stream<Uint8List> readChunks(int chunkSizeBytes) async* {
    final first = !released.isCompleted;
    final clock = Stopwatch()..start();
    try {
      for (final chunk in (first ? long : short).chunks) {
        expect(chunk.bytes.length, lessThanOrEqualTo(chunkSizeBytes));
        final wait = chunk.arrivalOffset - clock.elapsed;
        if (wait > Duration.zero) await Future<void>.delayed(wait);
        if (first) reads++;
        yield chunk.bytes;
      }
    } finally {
      if (first) released.complete();
    }
  }
}
