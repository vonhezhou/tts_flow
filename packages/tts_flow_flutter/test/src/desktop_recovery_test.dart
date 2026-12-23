import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio_desktop/stream_audio_desktop.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter/tts_flow_flutter.dart';

// 只替换声卡，保持桌面 worker 与请求队列之间的真实交互。
final class _Device implements PcmOutput, PcmRoute {
  new({
    this.exitOnSubmit = false,
    this.loseDevice = false,
    this.hold = false,
    this.routeIdentity,
  });

  @override
  final int? routeIdentity;

  final bool hold;
  final bool exitOnSubmit;
  final bool loseDevice;
  int pending = 0;

  @override
  void submit(Uint8List bytes) {
    if (exitOnSubmit) Isolate.exit();
    if (loseDevice) throw const AudioException('routeChanged', 'Device lost');
    pending += bytes.length;
  }

  @override
  int collect() {
    if (hold) return 0;
    final bytes = pending;
    pending = 0;
    return bytes;
  }

  @override
  void pause(bool paused) {}
  @override
  void close() {
    if (loseDevice) throw const AudioException('nativeFailure', 'Reset failed');
  }
}

void _healthy(SendPort port) => runWorker(port, (_) => _Device(), null);
void _broken(SendPort port) =>
    runWorker(port, (_) => _Device(exitOnSubmit: true), null);

void _lost(SendPort port) =>
    runWorker(port, (_) => _Device(loseDevice: true), null);

void _failReopen(SendPort port) {
  var opens = 0;
  runWorker(port, (_) {
    if (++opens == 2) {
      throw const AudioException('nativeFailure', 'Reopen failed');
    }
    return _Device(hold: opens == 1);
  }, null);
}

// 只延迟第二次开流的成功回执。等停止命令到达后再交付，避免依赖定时器。
void Function(SendPort) _switchDuringRecovery(SendPort opened) => (client) {
  final commands = ReceivePort();
  var opens = 0;
  int? opening;
  Reply? held;
  final worker = Worker(
    (message) {
      if (message is Reply && message.$1 == opening) {
        held = message;
        opened.send(message.$2);
      } else {
        client.send(message);
      }
    },
    (_) {
      opens++;
      return _Device(hold: opens == 1, routeIdentity: opens <= 2 ? 1 : 2);
    },
  );
  client.send(commands.sendPort);
  commands.cast<Request>().listen((request) {
    if (request.$2 == 'open' && opens == 1) opening = request.$1;
    worker.handle(request);
    if (request.$2 == 'stop' && held != null) {
      client.send(held);
      opening = null;
      held = null;
    }
    if (request.$2 == 'dispose') commands.close();
  });
};

final class _Desktop extends DesktopAudio {
  new(void Function(SendPort) entry) : super('test', entry, () => true);
}

final class _Platform extends StreamAudioPlatform {
  new(this.first);
  final void Function(SendPort) first;
  int created = 0;

  @override
  Future<AudioCapabilities> capabilities() async => AudioCapabilities(
    platform: 'test',
    osVersion: '1',
    inputs: ['pcm'],
    systemDecoders: [],
  );

  @override
  Future<AudioConnection> create() =>
      _Desktop(++created == 1 ? first : _healthy).create();
}

void main() {
  for (final switchRoute in [false, true]) {
    test(
      switchRoute
          ? 'stop during reopen only fails the survivor on a new route'
          : 'failed PCM recovery releases both survivors for fresh speech',
      () async {
        final opened = ReceivePort();
        addTearDown(opened.close);
        final platform = _Platform(
          switchRoute ? _switchDuringRecovery(opened.sendPort) : _failReopen,
        );
        final original = StreamAudioPlatform.instance;
        StreamAudioPlatform.instance = platform;
        addTearDown(() => StreamAudioPlatform.instance = original);
        final output = StreamAudioOutput(
          prefetchThirdPcm: true,
          buffers: AudioBufferLimits(
            decodedCapacity: const Duration(seconds: 2),
          ),
        );
        final flow = TtsFlow(
          engine: SineTtsEngine(engineId: 'fixture', supportsStreaming: true),
          defaultOutput: output,
          config: const TtsFlowConfig(
            synthesisAdmissionPolicy: TtsBoundedPlaybackBacklogPolicy(
              maxOutstandingPlaybackRequests: 3,
            ),
          ),
        );
        await flow.init();
        addTearDown(flow.dispose);
        final failures = <(String, String)>[];
        final subscription = output.playbackFailedEvents.listen(
          (event) => failures.add((
            event.requestKey,
            (event.error.cause! as AudioException).code,
          )),
        );
        addTearDown(subscription.cancel);
        final events = <TtsRequestEvent>[];
        final requests = flow.requestEvents.listen(events.add);
        addTearDown(requests.cancel);
        final played = output.playbackCompletedEvents.first;
        final done = flow.requestEvents.firstWhere(
          (event) => event.type == TtsRequestEventType.requestPlaybackCompleted,
        );
        final first = flow.speak('one');
        final second = flow.speak('two');
        final third = flow.speak('three');
        final fresh = flow.speak('four');
        expect(await third.synthesisResult, isA<TtsSynthesisCompletedResult>());
        expect(fresh.hasActivePlayback, isFalse);
        await third.stopPlayback();
        if (switchRoute) {
          expect(await opened.first, isNull);
          await first.stopPlayback();
        }
        expect((await played).requestKey, fresh.requestKey);
        expect((await done).requestKey, fresh.requestKey);
        expect(
          events
              .where(
                (e) => e.type == TtsRequestEventType.requestPlaybackStopped,
              )
              .map((e) => e.requestKey),
          unorderedEquals([
            third.requestKey,
            if (switchRoute) first.requestKey,
          ]),
        );
        expect(
          events
              .where((e) => e.type == TtsRequestEventType.requestPlaybackFailed)
              .map((e) => e.requestKey),
          unorderedEquals([
            if (!switchRoute) first.requestKey,
            second.requestKey,
          ]),
        );
        for (final item in [first, second, third, fresh]) {
          expect(item.hasActivePlayback, isFalse);
        }
        expect(
          failures,
          unorderedEquals([
            if (!switchRoute) (first.requestKey, 'nativeFailure'),
            (second.requestKey, switchRoute ? 'routeChanged' : 'nativeFailure'),
          ]),
        );
        expect(platform.created, 1);
      },
    );
  }

  for (final (entry, code) in [
    (_broken, 'backendDisconnected'),
    (_lost, 'routeChanged'),
  ]) {
    test('TtsFlow recovers after PCM submit fails with $code', () async {
      final platform = _Platform(entry);
      final original = StreamAudioPlatform.instance;
      StreamAudioPlatform.instance = platform;
      addTearDown(() => StreamAudioPlatform.instance = original);
      final output = StreamAudioOutput(
        buffers: AudioBufferLimits(maxWriteBytes: 1024),
      );
      final flow = TtsFlow(
        engine: SineTtsEngine(engineId: 'fixture', supportsStreaming: true),
        defaultOutput: output,
      );
      await flow.init();
      addTearDown(flow.dispose);

      final failures = <String>[];
      final subscription = output.playbackFailedEvents.listen(
        (event) => failures.add(event.requestKey),
      );
      addTearDown(subscription.cancel);
      final failure = output.playbackFailedEvents.first;
      final first = flow.speak('one two');
      expect(await first.synthesisResult, isA<TtsSynthesisFailedResult>());
      final event = await failure;
      expect(event.requestKey, first.requestKey);
      expect((event.error.cause! as AudioException).code, code);

      final done = output.playbackCompletedEvents.first;
      final next = flow.speak('one');
      expect(await next.synthesisResult, isA<TtsSynthesisCompletedResult>());
      final played = await done;
      expect(played.requestKey, next.requestKey);
      expect(played.playedDuration, const Duration(milliseconds: 300));
      expect(platform.created, 2);
      expect(failures, [first.requestKey]);
    });
  }
}
