import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter/tts_flow_flutter.dart';

import '../../../packages/tts_flow_flutter/tool/mixed_playback.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const total = int.fromEnvironment('FLOW_REQUESTS', defaultValue: 12);
  if (const bool.fromEnvironment('FLOW_PROFILE')) {
    tearDownAll(() async {
      // 等单测的订阅和 Flow 清理完毕，再给宿主留出采集回收后对象的时间。
      // ignore: avoid_print
      print('FLOW_DISPOSED $pid');
      await Future<void>.delayed(const Duration(seconds: 5));
    });
  }
  test('play complete mixed files through the registered platform', () async {
    expect(total, greaterThanOrEqualTo(3));
    expect(total % 3, 0);
    const files = {
      'MP3': String.fromEnvironment('SILENT_MP3'),
      'ADTS': String.fromEnvironment('SILENT_ADTS'),
      'OGG': String.fromEnvironment('SILENT_OGG'),
    };
    expect(files.values, everyElement(isNotEmpty));
    final output = StreamAudioOutput();
    final flow = TtsFlow(engine: MixedFiles(files), defaultOutput: output);
    addTearDown(flow.dispose);
    await flow.init();
    final counts = <String, int>{};
    var started = false;
    var buffering = 0;
    var peakUs = 0;
    final states = output.playbackStates.listen((event) {
      final snapshot = event.snapshot;
      if (snapshot.buffered.inMicroseconds > peakUs) {
        peakUs = snapshot.buffered.inMicroseconds;
      }
      final state = snapshot.state.name;
      counts[state] = (counts[state] ?? 0) + 1;
      // 短文件可能在首个进度回调前封口，直接进入 draining。
      if (snapshot.position > Duration.zero && state != 'completed') {
        started = true;
      }
      if (started && state == 'buffering') buffering++;
    });
    addTearDown(states.cancel);
    await playRequests(
      flow,
      total: total,
      mixed: true,
      sample: (count, elapsedMs) {
        final sample = jsonEncode({
          'pid': pid,
          'states': counts,
          'completed': count,
          'elapsedMs': elapsedMs,
          'rssBytes': ProcessInfo.currentRss,
          'bufferingSnapshots': buffering,
          'peakBufferedUs': peakUs,
        });
        // iOS integration_test 只转发测试区的 print，stdout 不进入宿主日志。
        // ignore: avoid_print
        print('FLOW_SAMPLE $sample');
      },
    );
    expect(started, isTrue);
    expect(buffering, 0);
  }, timeout: const Timeout(Duration(milliseconds: total * 384 + 60000)));
}
