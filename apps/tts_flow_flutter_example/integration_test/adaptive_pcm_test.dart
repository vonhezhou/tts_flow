import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter/tts_flow_flutter.dart';

import 'support/playback_test_host.dart';

final class _Segments implements FileContentProvider {
  _Segments(List<int> lengths) : durations = lengths.iterator;
  final Iterator<int> durations;

  @override
  TtsAudioSpec get audioSpec => const TtsAudioSpec.pcm(
    PcmDescriptor(sampleRateHz: 48000, bitsPerSample: 16, channels: 2),
  );

  @override
  Set<AudioCapability> get supportedCapabilities => {
    PcmCapability.fixed(audioSpec.pcm!),
  };

  @override
  Stream<Uint8List> readChunks(int chunkSizeBytes) {
    if (!durations.moveNext()) throw StateError('Unexpected synthesis');
    return RawBytesContentProvider(
      bytes: Uint8List(durations.current * 48 * 4),
      audioSpec: audioSpec,
    ).readChunks(chunkSizeBytes);
  }
}

Future<TtsFlow> _open(StreamAudioOutput output, List<int> lengths) async {
  final flow = TtsFlow(
    engine: FileTtsEngine(
      engineId: 'adaptive',
      provider: _Segments(lengths),
      chunkSizeBytes: 4096,
    ),
    defaultOutput: output,
  );
  addTearDown(flow.dispose);
  await flow.init();
  flow.sampleRateHz = 48000;
  return flow;
}

void report(Map<String, Object?> sample) {
  // ignore: avoid_print
  print(
    'FLOW_ADAPTIVE ${jsonEncode({...sample, 'rssBytes': ProcessInfo.currentRss})}',
  );
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  for (final ms in [12, 24, 30, 60, 300, 0]) {
    final label = ms == 0 ? 'mixed' : '${ms}ms';
    playbackTest('default PCM lookahead $label', () async {
      final lengths = ms == 0
          ? [
              ...List.filled(12, 24),
              ...List.filled(6, 120),
              ...List.filled(12, 24),
            ]
          : List.filled(ms >= 60 ? 8 : 24, ms);
      final output = StreamAudioOutput();
      final flow = await _open(output, lengths);
      final watch = Stopwatch()..start();
      final sealed = <String>{};
      final finished = <String>[];
      final playing = <String>{};
      final peaks = List.filled(ms == 0 ? 3 : 1, 0);
      int? firstPlaying;
      var startup = 0, boundary = 0, rebuffer = 0;
      final ends = output.playbackCompletedEvents.listen((event) {
        finished.add(event.requestKey);
        sealed.remove(event.requestKey);
      });
      addTearDown(ends.cancel);
      final items = [for (final length in lengths) flow.speak('$length')];
      final states = output.playbackStates.listen((event) {
        final state = event.snapshot.state.name;
        if (state == 'playing' || state == 'draining') {
          firstPlaying ??= watch.elapsedMicroseconds;
          playing.add(event.requestKey);
        } else if (state == 'buffering') {
          if (playing.contains(event.requestKey) ||
              event.snapshot.position > Duration.zero) {
            rebuffer++;
          } else if (event.requestKey == items.first.requestKey) {
            startup++;
          } else {
            boundary++;
          }
        }
      });
      addTearDown(states.cancel);
      await Future.wait(
        items.indexed.map((entry) async {
          final (index, item) = entry;
          final last = item.events.last;
          expect(
            await item.synthesisResult,
            isA<TtsSynthesisCompletedResult>(),
          );
          if (!finished.contains(item.requestKey)) sealed.add(item.requestKey);
          // 混合序列按本次封口所在的区间计数。长段可作为第三段加入短段尾部。
          final block = ms != 0 || index < 12
              ? 0
              : index < 18
              ? 1
              : 2;
          if (block != 1 || finished.length >= 12) {
            peaks[block] = max(peaks[block], sealed.length);
          }
          final end = await last;
          expect(end.type, TtsRequestEventType.requestPlaybackCompleted);
          expect(end.playedDuration, Duration(milliseconds: lengths[index]));
          expect(item.hasActivePlayback, isFalse);
        }),
      ).timeout(const Duration(seconds: 20));
      report({
        'case': label,
        'completed': finished.length,
        'peaks': peaks,
        'elapsedUs': watch.elapsedMicroseconds,
        'firstPlayingUs': firstPlaying,
        'startup': startup,
        'boundary': boundary,
        'rebuffer': rebuffer,
      });
      expect(finished, items.map((item) => item.requestKey));
      expect(sealed, isEmpty);
      expect(peaks, everyElement(lessThanOrEqualTo(Platform.isMacOS ? 6 : 3)));
      if (ms >= 60) {
        expect(peaks.single, 2);
      } else {
        if (ms == 0) expect(peaks[1], 2);
        expect(peaks.first, greaterThanOrEqualTo(3));
        expect(peaks.last, greaterThanOrEqualTo(3));
      }
    });
  }

  playbackTest('pause, cancel prefetch and replay', () async {
    final output = StreamAudioOutput();
    final flow = await _open(output, List.filled(10, 30));
    final items = List.generate(8, (_) => flow.speak('short'));
    final ends = Future.wait(items.map((item) => item.events.last));
    await items[2].synthesisResult;
    await flow.pauseSession();
    expect(flow.isSessionPaused, isTrue);
    expect(output.canPrefetchPcm(_Segments([]).audioSpec), isFalse);
    await flow.stopSession();
    final events = await ends.timeout(const Duration(seconds: 5));
    expect(items.any((item) => item.hasActivePlayback), isFalse);
    expect(
      events.map((e) => e.type),
      contains(TtsRequestEventType.requestPlaybackStopped),
    );
    await flow.resumeSession();
    final replay = await flow
        .speak('replay')
        .events
        .last
        .timeout(const Duration(seconds: 5));
    expect(replay.type, TtsRequestEventType.requestPlaybackCompleted);
    expect(replay.playedDuration, const Duration(milliseconds: 30));
    report({'case': 'cancel', 'released': events.length, 'replay': true});
  });
}
