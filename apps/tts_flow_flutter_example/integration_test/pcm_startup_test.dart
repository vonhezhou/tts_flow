import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter/tts_flow_flutter.dart';
import 'package:tts_flow_mimo/tts_flow_mimo.dart';

import 'support/playback_test_host.dart';
import 'support/provider_sse.dart';

const _early = bool.fromEnvironment('MIMO_EARLY_PCM', defaultValue: true);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  playbackTest('first PCM arrival and device startup', () async {
    // 每次独立启动，保持 SSE 分块、等待时间、采样数和输出参数一致。
    final packet = audioEvent(false, Uint8List(7680));
    final clock = Stopwatch();
    int now() => clock.elapsedMicroseconds;
    final data = <String, int>{};
    final waiting = Completer<void>();
    var requests = 0;
    final client = MockClient.streaming((request, _) async {
      if (++requests == 2) {
        waiting.complete();
        await (request as http.Abortable).abortTrigger;
        throw http.RequestAbortedException(request.url);
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
      return http.StreamedResponse(
        Stream.fromIterable([packet, packet, packet]),
        200,
      );
    });
    final engine = MimoTtsEngine(apiKey: 'fake', httpClient: client);
    final output = StreamAudioOutput();
    final flow = TtsFlow(
      engine: engine,
      defaultOutput: output,
      config: const TtsFlowConfig(openPcmPlaybackEarly: _early),
    );
    await flow.init();
    addTearDown(() async {
      await flow.dispose();
      client.close();
    });
    engine.onStage = (_, stage) => data.putIfAbsent(stage.name, now);
    final writes = flow.requestEvents.listen((event) {
      if (event.audioByteCount != null) data.putIfAbsent('write', now);
    });
    final states = output.playbackStates.listen((event) {
      if (event.snapshot.state.name == 'playing') {
        data.putIfAbsent('playing', now);
      }
    });
    final progress = output.playbackPositionEvents.listen((event) {
      data.putIfAbsent('progress', now);
      data.putIfAbsent('firstPosition', () => event.position.inMicroseconds);
    });
    addTearDown(states.cancel);
    addTearDown(writes.cancel);
    addTearDown(progress.cancel);
    // 首次可见快照在原生 open 确认之后。轮询只用于本地探针，有调度误差。
    final poll = Timer.periodic(const Duration(milliseconds: 2), (timer) {
      if (output.currentSnapshot == null) return;
      data['snapshot'] = now();
      timer.cancel();
    });
    addTearDown(poll.cancel);
    final done = output.playbackCompletedEvents.first;
    clock.start();
    final first = flow.speak('first');
    expect(await first.synthesisResult, isA<TtsSynthesisCompletedResult>());
    final end = await done;
    expect(end.playedDuration, const Duration(milliseconds: 480));
    expect(data['progress'], isNotNull);
    expect(data['firstPosition'], greaterThan(0));
    data['writeToProgress'] = data['progress']! - data['write']!;
    if (data['playing'] case final playing?) {
      data['playingToProgress'] = data['progress']! - playing;
    }
    data['pcmToWrite'] = data['write']! - data['firstPcm']!;
    data['pcmToProgress'] = data['progress']! - data['firstPcm']!;
    debugPrint('PCM_STARTUP ${jsonEncode({'early': _early, 'us': data})}');
    if (!_early) {
      expect(data['snapshot'], greaterThanOrEqualTo(data['firstPcm']!));
      return;
    }
    expect(data['snapshot'], lessThan(data['firstPcm']!));

    final stopped = flow.speak('cancel before audio');
    await waiting.future;
    await flow.stopSession();
    expect(await stopped.synthesisResult, isA<TtsSynthesisStoppedResult>());
    expect(output.currentSnapshot, isNull);
    final recovered = output.playbackCompletedEvents.first;
    final next = flow.speak('recover');
    expect(await next.synthesisResult, isA<TtsSynthesisCompletedResult>());
    expect((await recovered).requestKey, next.requestKey);
  });
}
