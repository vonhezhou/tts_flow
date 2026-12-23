import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter/tts_flow_flutter.dart';

import 'support/playback_test_host.dart';
import 'package:tts_flow_flutter_example/provider_playback_fixture.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  for (final independent in [false, true]) {
    final mode = independent ? 'per-event' : 'continuous';
    playbackTest('MiMo captured MP3 replay: $mode', () async {
      final fixture = await ProviderPlaybackFixture.load(
        manifestAsset: 'assets/fixtures/mimo_mp3/long_continuous/manifest.json',
      );
      final output = StreamAudioOutput();
      final flow = TtsFlow(
        engine: independent
            ? ProviderPlaybackFixtureEngine.playlist(fixture)
            : ProviderPlaybackFixtureEngine(fixture),
        defaultOutput: output,
      );
      addTearDown(flow.dispose);
      await flow.init();

      final count = independent ? fixture.chunks.length : 1;
      final completed = <String>[];
      final done = Completer<void>();
      var played = Duration.zero;
      var bytes = 0;
      var chunks = 0;
      var buffering = 0;
      var running = false;
      final states = output.playbackStates.listen((event) {
        final state = event.snapshot.state.name;
        if (state == 'playing' || state == 'draining') {
          running = true;
        } else if (state == 'buffering' && running) {
          buffering++;
          running = false;
        }
      });
      addTearDown(states.cancel);
      final events = flow.requestEvents.listen((event) {
        final size = event.audioByteCount;
        if (size != null) {
          bytes += size;
          chunks++;
        }
        if (event.type == TtsRequestEventType.requestPlaybackCompleted) {
          completed.add(event.requestKey);
          final duration = event.playedDuration;
          if (duration == null || duration <= Duration.zero) {
            fail('Missing audio for ${event.requestKey}');
          }
          played += duration;
          if (completed.length == count) done.complete();
        } else if (event.type == TtsRequestEventType.requestPlaybackFailed ||
            event.type == TtsRequestEventType.requestSynthesisFailed) {
          fail('${event.requestKey}: ${event.type} ${event.error}');
        }
      });
      addTearDown(events.cancel);
      // 两组沿用同一条到达时间轴。设备背压可以推迟交付，不主动插入断供。
      final clock = Stopwatch()..start();
      final keys = [
        for (var i = 0; i < count; i++)
          flow.speak('offline capture').requestKey,
      ];
      await done.future;
      expect(completed, keys);
      expect(chunks, 137);
      expect(bytes, 448032);
      // 逐事件裁剪与整段解码有不同的时长，不能把其中一种当作所有平台的基准。
      expect(played.inMilliseconds, inInclusiveRange(43000, 58000));
      final metrics = {
        'platform': defaultTargetPlatform.name,
        'mode': mode,
        'requests': completed.length,
        'audioEvents': chunks,
        'bytes': bytes,
        'playedUs': played.inMicroseconds,
        'elapsedMs': clock.elapsedMilliseconds,
        'bufferingTransitions': buffering,
      };
      debugPrint('MIMO_REPLAY ${jsonEncode(metrics)}');
      // 独立短段封口后可能一直上报 draining，不能用它证明没有断供。
      if (!independent) {
        expect(running, isTrue, reason: 'No playback observed');
        expect(buffering, 0, reason: 'Continuous replay ran out of audio');
      }
    }, timeout: const Timeout(Duration(seconds: 90)));
  }
}
