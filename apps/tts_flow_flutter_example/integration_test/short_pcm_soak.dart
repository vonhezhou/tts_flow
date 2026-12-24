import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter/tts_flow_flutter.dart';

import 'support/playback_test_host.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const total = int.fromEnvironment('FLOW_REQUESTS', defaultValue: 600);
  const ms = int.fromEnvironment('FLOW_SHORT_MS', defaultValue: 24);
  const nodeClock = bool.fromEnvironment('SEQUENCE_NODE_CLOCK');
  // 独立诊断进程由宿主直接读取 Swift stderr，退出码保留测试结果。
  if (nodeClock && Platform.environment['FLOW_NODE_STANDALONE'] == '1') {
    binding.allTestsPassed.future.then((passed) => exit(passed ? 0 : 1));
  }
  const channels = nodeClock ? 1 : 2;
  final chunkBytes = nodeClock
      ? int.parse(Platform.environment['FLOW_CHUNK_BYTES'] ?? '997')
      : 997;
  for (final slots in [2, 3]) {
    playbackTest('short PCM with $slots playback slots', () async {
      expect(total, greaterThanOrEqualTo(3));
      expect(ms, greaterThan(0));
      expect(chunkBytes, greaterThan(0));
      final output = StreamAudioOutput(prefetchThirdPcm: slots == 3);
      final flow = TtsFlow(
        engine: FileTtsEngine(
          engineId: 'short',
          provider: RawBytesContentProvider(
            bytes: Uint8List(ms * 48 * channels * 2),
            audioSpec: const TtsAudioSpec.pcm(
              PcmDescriptor(
                sampleRateHz: 48000,
                bitsPerSample: 16,
                channels: channels,
              ),
            ),
          ),
          chunkSizeBytes: chunkBytes,
        ),
        defaultOutput: output,
        config: const TtsFlowConfig(
          synthesisAdmissionPolicy: TtsBoundedPlaybackBacklogPolicy(
            maxOutstandingPlaybackRequests: 3,
          ),
        ),
      );
      addTearDown(flow.dispose);
      await flow.init();
      flow.sampleRateHz = 48000;
      final expected = <String>[];
      final sealed = <String>{};
      final depths = [0, 0, 0, 0];
      var completed = 0;
      final buffering = {'startup': 0, 'boundary': 0, 'rebuffer': 0};
      final playing = <String>{};
      String? firstKey;
      var started = false;
      final states = output.playbackStates.listen((event) {
        final snapshot = event.snapshot;
        if (snapshot.state.name == 'playing' ||
            snapshot.state.name == 'draining') {
          started = true;
          playing.add(event.requestKey);
        }
        if (snapshot.state.name != 'buffering') return;
        final startup =
            !started &&
            completed == 0 &&
            event.requestKey == firstKey &&
            snapshot.position == Duration.zero;
        final String phase;
        if (startup) {
          phase = 'startup';
        } else if (playing.contains(event.requestKey) ||
            snapshot.position > Duration.zero) {
          phase = 'rebuffer';
        } else {
          phase = 'boundary';
        }
        buffering[phase] = buffering[phase]! + 1;
        if (nodeClock) {
          final index = expected.indexOf(event.requestKey);
          final data = jsonEncode({
            'slots': slots,
            'completed': completed,
            'phase': phase,
            'request': index < 0 ? null : completed + index + 1,
            'positionUs': event.snapshot.position.inMicroseconds,
          });
          // ignore: avoid_print
          print('FLOW_BUFFER $data');
        }
      });
      addTearDown(states.cancel);
      final ends = output.playbackCompletedEvents.listen((event) {
        expect(event.requestKey, expected.removeAt(0));
        playing.remove(event.requestKey);
        sealed.remove(event.requestKey);
        completed++;
      });
      addTearDown(ends.cancel);
      final clock = Stopwatch()..start();
      Future<void> submit() async {
        final item = flow.speak('short');
        firstKey ??= item.requestKey;
        expected.add(item.requestKey);
        final end = item.events.last;
        expect(await item.synthesisResult, isA<TtsSynthesisCompletedResult>());
        // 仅统计封口后尚未收到播放完成通知的请求。
        if (expected.contains(item.requestKey)) sealed.add(item.requestKey);
        depths[sealed.length]++;
        final event = await end;
        expect(event.type, TtsRequestEventType.requestPlaybackCompleted);
        expect(event.playedDuration, const Duration(milliseconds: ms));
        expect(item.hasActivePlayback, isFalse);
      }

      final pending = List.generate(3, (_) => submit());
      for (var n = 1; n <= total; n++) {
        await pending.removeAt(0).timeout(const Duration(seconds: 5));
        if (n <= total - 3) pending.add(submit());
        if (n % 100 == 0 || n == total) {
          final sample = jsonEncode({
            'slots': slots,
            'ms': ms,
            'chunkBytes': chunkBytes,
            'completed': completed,
            'elapsedMs': clock.elapsedMilliseconds,
            'depths': depths,
            'bufferingSnapshots': buffering.values.reduce((a, b) => a + b),
            'bufferingByPhase': buffering,
            'rssBytes': ProcessInfo.currentRss,
          });
          // ignore: avoid_print
          print('FLOW_SHORT $sample');
        }
      }
      expect(completed, total);
      expect(expected, isEmpty);
      expect(sealed, isEmpty);
      expect(depths[slots], greaterThan(0));
      if (slots == 2) expect(depths[3], 0);
    }, timeout: const Timeout(Duration(milliseconds: total * ms * 2 + 60000)));
  }
}
