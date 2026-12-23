import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter/tts_flow_flutter.dart';

final class _Platform extends StreamAudioPlatform {
  new(this.connection, {this.createGate});
  final _Connection connection;
  final Completer<void>? createGate;
  final creating = Completer<void>();
  @override
  Future<AudioConnection> create() async {
    creating.complete();
    await createGate?.future;
    return connection;
  }

  @override
  Future<AudioCapabilities> capabilities() async => AudioCapabilities(
    platform: 'test',
    osVersion: '1',
    inputs: ['pcm', 'mp3'],
    systemDecoders: [],
  );
}

final class _SharedConnection extends _Connection
    implements SequenceDecoderFactory, PcmBoundaryCapacity {
  @override
  int get maxPendingPcmBoundaries => 3;

  bool rejectStop = false;
  @override
  Future<void> stop(int generation) {
    if (rejectStop) throw const AudioException('nativeFailure', 'stop');
    return super.stop(generation);
  }

  final pendingDecoder = Completer<SequenceDecoder>();
  @override
  bool get supportsDecoding => true;
  @override
  Future<SequenceDecoder> createDecoder(DecodedBlock receive) =>
      pendingDecoder.future;

  final freezing = Completer<void>();
  final cursor = Completer<int>();
  @override
  Future<bool> markPcm(int generation) async => true;
  @override
  Future<int> freezePcm(int generation) {
    freezing.complete();
    return cursor.future;
  }
}

final class _HeldDecoderDevice extends _SharedConnection {
  final creating = Completer<void>();
  final release = Completer<void>();
  final starts = <bool>[];
  int count = 0;

  @override
  Future<SequenceDecoder> createDecoder(DecodedBlock receive) async {
    if (++count == 3) {
      creating.complete();
      await release.future;
    }
    return _DecodedInput(receive);
  }

  @override
  Future<void> open(int generation, AudioStreamConfig config) async {
    starts.add(config.startPaused);
    await super.open(generation, config);
  }
}

final class _DecodedInput extends _Connection implements SequenceDecoder {
  new(this.receive);
  final DecodedBlock receive;

  @override
  Future<void> write(int generation, Uint8List bytes) =>
      receive(PcmInput(sampleRate: 24000, channels: 1), 4800);

  @override
  Future<void> submit(int generation, int offset, int length) async {}

  @override
  Future<void> endInput(int generation) async {
    controller.add(
      AudioPlatformEvent(generation: generation, state: AudioState.completed),
    );
  }
}

final class _DelayedResume extends _SharedConnection {
  final sent = Completer<void>();
  final reply = Completer<void>();

  @override
  Future<void> resume(int generation) async {
    await super.resume(generation);
    if (generation == 1) {
      sent.complete();
      await reply.future;
    }
  }
}

final class _DelayedOpen extends _SharedConnection {
  new({this.delayGeneration = 1});

  final int delayGeneration;
  final opening = Completer<void>();
  final reply = Completer<void>();

  @override
  Future<void> open(int generation, AudioStreamConfig config) async {
    await super.open(generation, config);
    if (generation == delayGeneration) {
      opening.complete();
      await reply.future;
    }
  }
}

final class _DelayedOpenAndPause extends _DelayedOpen {
  final pausing = Completer<void>();
  final paused = Completer<void>();

  @override
  Future<void> pause(int generation) async {
    await super.pause(generation);
    pausing.complete();
    await paused.future;
  }
}

final class _DelayedSecondMark extends _SharedConnection {
  bool holdSecondWrite = false;

  @override
  Future<void> write(int generation, Uint8List bytes) async {
    await super.write(generation, bytes);
    if (holdSecondWrite && generation == 1 && marks.length == 1) {
      sealing.complete();
      await reply.future;
    }
  }

  AudioException? reopenError;
  AudioException? replacementMarkError;
  @override
  Future<void> open(int generation, AudioStreamConfig config) async {
    await super.open(generation, config);
    if (generation == 2 && reopenError != null) throw reopenError!;
  }

  final marks = <int>[];
  final sealing = Completer<void>();
  final reply = Completer<bool>();

  @override
  Future<bool> markPcm(int generation) async {
    marks.add(generation);
    if (generation == 2 && replacementMarkError != null) {
      throw replacementMarkError!;
    }
    if (holdSecondWrite || marks.length != 2) return true;
    sealing.complete();
    return await reply.future;
  }
}

final class _DelayedEnd extends _Connection {
  final sealing = Completer<void>();
  final reply = Completer<void>();

  @override
  Future<void> endInput(int generation) async {
    await super.endInput(generation);
    if (generation == 1) {
      sealing.complete();
      await reply.future;
    }
  }
}

final class _DelayedDispose extends _Connection {
  final disposing = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> dispose() async {
    disposing.complete();
    await release.future;
    await super.dispose();
  }
}

final class _Connection extends AudioConnection {
  final controller = StreamController<AudioPlatformEvent>.broadcast();
  final writes = <int>[];
  final started = Completer<void>();
  Completer<void>? gate;
  int generation = 0;
  late AudioInput input;
  final ended = <int>[];
  final firstEnd = Completer<void>();
  final controls = <String>[];
  @override
  Stream<AudioPlatformEvent> get events => controller.stream;
  @override
  Future<void> open(int generation, AudioStreamConfig config) async {
    this.generation = generation;
    input = config.input;
  }

  @override
  Future<void> write(int generation, Uint8List bytes) async {
    writes.add(bytes.length);
    if (!started.isCompleted) started.complete();
    await gate?.future;
  }

  @override
  Future<void> writePackets(int generation, List<Uint8List> packets) =>
      throw UnimplementedError();
  @override
  Future<void> stop(int generation) async {
    controls.add('stop');
  }

  @override
  Future<void> pause(int generation) async {
    controls.add('pause');
  }

  @override
  Future<void> resume(int generation) async {
    controls.add('resume');
  }

  @override
  Future<void> endInput(int generation) async {
    ended.add(generation);
    if (!firstEnd.isCompleted) firstEnd.complete();
  }

  @override
  Future<void> dispose() => controller.close();
}

void main() {
  final original = StreamAudioPlatform.instance;
  late StreamAudioOutput output;
  late _Connection connection;
  late TtsFlow flow;
  Future<void> initialize(
    _Connection device, {
    TtsFlowConfig config = const TtsFlowConfig(),
    TtsOutput Function(StreamAudioOutput)? wrap,
    bool prefetchThirdPcm = false,
    bool prefetchDecoderAfterPcm = false,
  }) async {
    connection = device;
    StreamAudioPlatform.instance = _Platform(device);
    output = StreamAudioOutput(
      buffers: AudioBufferLimits(maxWriteBytes: 1024),
      prefetchThirdPcm: prefetchThirdPcm,
      prefetchDecoderAfterPcm: prefetchDecoderAfterPcm,
    );
    flow = TtsFlow(
      config: config,
      engine: SineTtsEngine(engineId: 'fixture', supportsStreaming: true),
      defaultOutput: wrap?.call(output) ?? output,
    );
    await flow.init();
  }

  Future<void> finishReplacementPlayback() async {
    // 设备先报告跨过段末的游标，收到 endInput 后才确认播放完成。
    connection.controller.add(
      const AudioPlatformEvent(
        generation: 2,
        state: AudioState.playing,
        position: Duration(milliseconds: 300),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(connection.ended, [2]);
    connection.controller.add(
      const AudioPlatformEvent(
        generation: 2,
        state: AudioState.completed,
        position: Duration(milliseconds: 300),
      ),
    );
    await Future<void>.delayed(Duration.zero);
  }

  tearDown(() async {
    await flow.dispose();
    StreamAudioPlatform.instance = original;
  });
  test(
    'one cursor crossing two requests keeps the next on the output',
    () async {
      await initialize(_SharedConnection());
      final events = <TtsRequestEvent>[];
      final sub = flow.requestEvents.listen(events.add);
      addTearDown(sub.cancel);
      final terminals = <String>[];
      final states = output.playbackStates
          .where((event) => event.snapshot.state == AudioState.completed)
          .listen((event) => terminals.add(event.requestKey));
      addTearDown(states.cancel);
      final first = flow.speak('one');
      final second = flow.speak('two');
      final next = flow.speak('three');
      await second.synthesisResult;
      expect(next.hasActivePlayback, isFalse);
      void advance(int ms, AudioState state) {
        connection.controller.add(
          AudioPlatformEvent(
            generation: 1,
            state: state,
            position: Duration(milliseconds: ms),
          ),
        );
      }

      advance(600, AudioState.playing);
      await Future<void>.delayed(Duration.zero);
      expect(connection.ended, isEmpty);
      expect(await next.synthesisResult, isA<TtsSynthesisCompletedResult>());
      expect(connection.generation, 1);
      expect(connection.ended, isEmpty);
      advance(900, AudioState.playing);
      await Future<void>.delayed(Duration.zero);
      expect(connection.ended, [1]);
      advance(900, AudioState.completed);
      await Future<void>.delayed(Duration.zero);
      expect(
        terminals,
        unorderedEquals([first.requestKey, second.requestKey, next.requestKey]),
      );
      final completed = events.where(
        (event) => event.type == TtsRequestEventType.requestPlaybackCompleted,
      );
      expect(completed.map((event) => event.requestKey), [
        first.requestKey,
        second.requestKey,
        next.requestKey,
      ]);
      expect(
        completed.map((event) => event.playedDuration),
        List.filled(3, const Duration(milliseconds: 300)),
      );
    },
  );

  test(
    'route failure during sibling pause keeps remaining output controllable',
    () async {
      final lost = _SharedConnection();
      StreamAudioPlatform.instance = _Platform(lost);
      final secondary = StreamAudioOutput(outputId: 'secondary');
      await secondary.init();
      final healthy = _DelayedOpenAndPause();
      healthy.reply.complete();
      await initialize(
        healthy,
        wrap: (speaker) => PrioritizedOutput(
          primary: MulticastOutput(outputs: [speaker, secondary]),
        ),
      );
      final events = <TtsRequestEvent>[];
      final sub = flow.requestEvents.listen(events.add);
      addTearDown(sub.cancel);
      final one = flow.speak('one');
      await one.synthesisResult;
      final pause = flow.pauseSession();
      await healthy.pausing.future;
      lost.controller.add(
        const AudioPlatformEvent(
          generation: 1,
          state: AudioState.failed,
          error: AudioException('routeChanged', 'lost second device'),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      healthy.paused.complete();
      await pause;
      expect(one.hasActivePlayback, isTrue);
      expect(
        events
            .where((e) => e.type == TtsRequestEventType.requestPlaybackFailed)
            .map((e) => e.outputId),
        ['secondary'],
      );
      await flow.resumeSession();
      expect(healthy.controls, ['pause', 'resume']);
      await flow.stopSession();
      expect(one.hasActivePlayback, isFalse);
    },
  );

  test(
    'route loss during pause fails shared requests and holds the queue',
    () async {
      await initialize(_SharedConnection());
      final events = <TtsRequestEvent>[];
      final sub = flow.requestEvents.listen(events.add);
      addTearDown(sub.cancel);
      final terminals = <String>[];
      final states = output.playbackStates
          .where((event) => event.snapshot.state == AudioState.failed)
          .listen((event) => terminals.add(event.requestKey));
      addTearDown(states.cancel);
      final first = flow.speak('one');
      final second = flow.speak('two');
      final queued = flow.speak('three');
      await second.synthesisResult;
      await flow.pauseSession();
      const lost = AudioPlatformEvent(
        generation: 1,
        state: AudioState.failed,
        error: AudioException('routeChanged', 'output changed'),
      );
      connection.controller.add(lost);
      await Future<void>.delayed(Duration.zero);
      expect(terminals, unorderedEquals([first.requestKey, second.requestKey]));
      final failures = events.where(
        (event) => event.type == TtsRequestEventType.requestPlaybackFailed,
      );
      expect(
        failures.map((e) => e.requestKey),
        unorderedEquals([first.requestKey, second.requestKey]),
      );
      for (final event in failures) {
        expect(event.error?.code, TtsErrorCode.outputPlaybackFailed);
        expect((event.error!.cause! as AudioException).code, 'routeChanged');
      }
      expect(flow.isSessionPaused, isTrue);
      expect(queued.hasActivePlayback, isFalse);
      expect(connection.generation, 1);
      await flow.resumeSession();
      expect(await queued.synthesisResult, isA<TtsSynthesisCompletedResult>());
      expect(connection.generation, 2);
      connection.controller.add(lost);
      await finishReplacementPlayback();
      expect(
        events
            .where(
              (e) => e.type == TtsRequestEventType.requestPlaybackCompleted,
            )
            .map((e) => e.requestKey),
        [queued.requestKey],
      );
      expect(failures, hasLength(2));
    },
  );

  test(
    'route failure at the first boundary cannot confirm either request',
    () async {
      await initialize(_SharedConnection());
      final events = <TtsRequestEvent>[];
      final sub = flow.requestEvents.listen(events.add);
      addTearDown(sub.cancel);
      final first = flow.speak('one');
      final second = flow.speak('two');
      await second.synthesisResult;
      // 设备首次上报段末位置的事件本身就是失败，前段尚未确认。
      connection.controller.add(
        const AudioPlatformEvent(
          generation: 1,
          state: AudioState.failed,
          position: Duration(milliseconds: 300),
          error: AudioException('routeChanged', 'lost at first boundary'),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      final failed = events.where(
        (e) => e.type == TtsRequestEventType.requestPlaybackFailed,
      );
      expect(
        failed.map((e) => e.requestKey),
        unorderedEquals([first.requestKey, second.requestKey]),
      );
      for (final event in failed) {
        expect((event.error!.cause! as AudioException).code, 'routeChanged');
      }
      expect(
        events.where(
          (e) => e.type == TtsRequestEventType.requestPlaybackCompleted,
        ),
        isEmpty,
      );
    },
  );

  test('route loss at drain only fails the last shared request', () async {
    await initialize(_SharedConnection());
    final events = <TtsRequestEvent>[];
    final sub = flow.requestEvents.listen(events.add);
    addTearDown(sub.cancel);
    final first = flow.speak('one');
    final last = flow.speak('two');
    await last.synthesisResult;

    const end = Duration(milliseconds: 600);
    void report(AudioState state, [AudioException? error]) {
      connection.controller.add(
        AudioPlatformEvent(
          generation: 1,
          state: state,
          position: end,
          error: error,
        ),
      );
    }

    report(AudioState.playing);
    await connection.firstEnd.future;
    expect(connection.ended, [1]);
    expect(last.hasActivePlayback, isTrue);
    report(AudioState.failed, const AudioException('routeChanged', 'lost'));
    report(AudioState.completed);
    await Future<void>.delayed(Duration.zero);

    final completed = events.where(
      (e) => e.type == TtsRequestEventType.requestPlaybackCompleted,
    );
    expect(completed.map((e) => e.requestKey), [first.requestKey]);
    final failure = events.singleWhere(
      (e) => e.type == TtsRequestEventType.requestPlaybackFailed,
    );
    expect(failure.requestKey, last.requestKey);
    expect((failure.error!.cause! as AudioException).code, 'routeChanged');
    expect(last.hasActivePlayback, isFalse);
  });

  test('cancelling a prefetched decoder keeps both PCM requests', () async {
    final device = _HeldDecoderDevice();
    await initialize(device, prefetchDecoderAfterPcm: true);
    final first = flow.speak('one');
    final second = flow.speak('two');
    expect(await second.synthesisResult, isA<TtsSynthesisCompletedResult>());
    final control = SynthesisControl();
    final opening = output.startWrite(
      TtsOutputWriteContext(
        requestKey: 'third-mp3',
        audioSpec: const TtsAudioSpec.mp3(),
        voice: null,
        options: null,
        control: control,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(device.count, 1);
    await opening;
    await output.cancelWrite(control);
    expect(output.hasActivePlayback('third-mp3'), isFalse);
    expect(first.hasActivePlayback, isTrue);
    expect(second.hasActivePlayback, isTrue);
    expect(device.freezing.isCompleted, isFalse);
    expect(device.generation, 1);
  });

  test('cancel MP3 creation before a late platform reply', () async {
    final device = _SharedConnection();
    await initialize(device);
    final control = SynthesisControl();
    final opening = output.startWrite(
      TtsOutputWriteContext(
        requestKey: 'cancel-mp3',
        audioSpec: const TtsAudioSpec.mp3(),
        voice: null,
        options: null,
        control: control,
      ),
    );
    final rejected = expectLater(
      opening,
      throwsA(isA<AudioException>().having((e) => e.code, 'code', 'cancelled')),
    );
    try {
      control.cancel(CancelReason.stopCurrent);
      await rejected;
      await output.cancelWrite(control);
      expect(output.hasActivePlayback('cancel-mp3'), isFalse);
      final next = flow.speak('after cancel');
      expect(await next.synthesisResult, isA<TtsSynthesisCompletedResult>());
      expect(next.hasActivePlayback, isTrue);
    } finally {
      device.pendingDecoder.completeError(
        const AudioException('nativeFailure', 'late decoder error'),
      );
    }
    await Future<void>.delayed(Duration.zero);
    expect(device.generation, 1);
    expect(device.controls, isEmpty);
  });

  test(
    'cancelWrite aborts pending MP3 creation without a control token',
    () async {
      final device = _SharedConnection();
      await initialize(device);
      final opening = output.startWrite(
        const TtsOutputWriteContext(
          requestKey: 'pending',
          audioSpec: TtsAudioSpec.mp3(),
          voice: null,
          options: null,
        ),
      );
      final rejected = expectLater(
        opening,
        throwsA(
          isA<AudioException>().having((e) => e.code, 'code', 'cancelled'),
        ),
      );
      try {
        await output.cancelWrite(SynthesisControl());
        await rejected.timeout(const Duration(seconds: 2));
        expect(
          await flow.speak('next').synthesisResult,
          isA<TtsSynthesisCompletedResult>(),
        );
      } finally {
        device.pendingDecoder.completeError(
          const AudioException('nativeFailure', 'late decoder error'),
        );
      }
    },
  );

  test(
    'cancelWrite before PCM handoff cannot restore the old writer',
    () async {
      await initialize(_Connection());
      final opening = output.startWrite(
        const TtsOutputWriteContext(
          requestKey: 'old',
          audioSpec: TtsAudioSpec.pcm(
            PcmDescriptor(sampleRateHz: 24000, bitsPerSample: 16, channels: 1),
          ),
          voice: null,
          options: null,
        ),
      );
      final rejected = expectLater(
        opening,
        throwsA(
          isA<AudioException>().having((e) => e.code, 'code', 'cancelled'),
        ),
      );
      await output.cancelWrite(SynthesisControl());
      await rejected;
      expect(output.hasActivePlayback('old'), isFalse);
      expect(
        await flow.speak('next').synthesisResult,
        isA<TtsSynthesisCompletedResult>(),
      );
    },
  );

  test('stop during EOF does not halt the next synthesis', () async {
    final device = _DelayedEnd();
    await initialize(device);
    final first = flow.speak('cancel at EOF');
    final next = flow.speak('continue');
    await device.sealing.future;
    try {
      await first.stopSynthesis();
      expect(await first.synthesisResult, isA<TtsSynthesisStoppedResult>());
      expect(first.hasActivePlayback, isFalse);
      expect(await next.synthesisResult, isA<TtsSynthesisCompletedResult>());
      expect(device.ended, [1, 2]);
    } finally {
      device.reply.completeError(
        const AudioException('nativeFailure', 'late EOF reply'),
      );
    }
    await Future<void>.delayed(Duration.zero);
    expect(next.hasActivePlayback, isTrue);
    expect(device.controls, ['stop']);
  });

  test(
    'cancel a pending PCM boundary and preserve the playing request',
    () async {
      final device = _DelayedSecondMark();
      await initialize(device);
      final head = flow.speak('keep');
      final second = flow.speak('cancel');
      final third = flow.speak('next');
      await device.sealing.future;
      try {
        await second.stopSynthesis();
        await device.freezing.future;
        final pcm = device.input as PcmInput;
        device.cursor.complete(pcm.sampleRate ~/ 10);
        expect(await second.synthesisResult, isA<TtsSynthesisStoppedResult>());
        expect(await third.synthesisResult, isA<TtsSynthesisCompletedResult>());
        expect(device.marks, [1, 1, 2, 2]);
      } finally {
        device.reply.completeError(
          const AudioException('nativeFailure', 'late boundary reply'),
        );
      }
      await Future<void>.delayed(Duration.zero);
      expect(head.hasActivePlayback, isTrue);
      expect(second.hasActivePlayback, isFalse);
      expect(third.hasActivePlayback, isTrue);
      expect(
        output.currentSnapshot?.position,
        const Duration(milliseconds: 100),
      );
    },
  );

  for (final stage in ['freeze', 'open', 'open after old ack', 'mark']) {
    test(
      'failed replacement $stage cannot acknowledge a pending successor seal',
      () async {
        const failure = AudioException('nativeFailure', 'replacement rejected');
        final device = _DelayedSecondMark();
        if (stage.startsWith('open')) {
          device.reopenError = failure;
        } else if (stage == 'mark') {
          device.replacementMarkError = failure;
        }
        await initialize(device);
        final head = flow.speak('withdraw');
        final kept = flow.speak('pending boundary');
        final queued = flow.speak('waiting');
        late TtsRequestHandle fresh;
        await device.sealing.future;
        final generation = stage == 'freeze' ? 1 : 2;
        try {
          final stopping = head.stopPlayback();
          await device.freezing.future;
          if (stage == 'open after old ack') {
            device.reply.complete(true);
            await Future<void>.delayed(Duration.zero);
          }
          if (stage == 'freeze') {
            final checked = expectLater(stopping, throwsA(same(failure)));
            device.cursor.completeError(failure);
            await checked;
          } else {
            device.cursor.complete(0);
            await stopping;
          }
          final result = await kept.synthesisResult;
          expect(result, isA<TtsSynthesisFailedResult>());
          final error = (result as TtsSynthesisFailedResult).error;
          expect(error.code, TtsErrorCode.outputWriteFailed);
          expect(error.cause, same(failure));
          final stopped =
              await queued.synthesisResult as TtsSynthesisStoppedResult;
          expect(stopped.reason, TtsSynthesisStopReason.queueHalted);
          expect(device.generation, generation);
          expect(device.marks, [1, 1, if (stage == 'mark') 2]);
          fresh = flow.speak('after failed withdrawal');
          expect(
            await fresh.synthesisResult,
            isA<TtsSynthesisCompletedResult>(),
          );
          expect(device.marks, [1, 1, if (stage == 'mark') 2, generation + 1]);
        } finally {
          if (!device.reply.isCompleted) {
            device.reply.completeError(
              const AudioException('nativeFailure', 'late boundary reply'),
            );
          }
        }
        await Future<void>.delayed(Duration.zero);
        expect(kept.hasActivePlayback, isFalse);
        expect(device.generation, generation + 1);
        expect(fresh.hasActivePlayback, isTrue);
      },
    );
  }

  for (final method in ['write', 'markPcm']) {
    for (final eventFirst in [true, false]) {
      test('route loss at second $method, event first=$eventFirst', () async {
        final device = _DelayedSecondMark()
          ..holdSecondWrite = method == 'write';
        await initialize(device);
        final events = <TtsRequestEvent>[];
        final sub = flow.requestEvents.listen(events.add);
        addTearDown(sub.cancel);
        final head = flow.speak('one');
        final current = flow.speak('two');
        final queued = flow.speak('three');
        await device.sealing.future;
        const snapshotError = AudioException('routeChanged', 'snapshot');
        const commandError = AudioException('routeChanged', 'command');
        final lost = eventFirst ? snapshotError : commandError;
        const event = AudioPlatformEvent(
          generation: 1,
          state: AudioState.failed,
          error: snapshotError,
        );
        // 让另一条通道的旧回执晚于新流开播，检查旧代不会影响新代。
        void deliver({required bool snapshot}) {
          if (snapshot) {
            device.controller.add(event);
          } else {
            device.reply.completeError(commandError);
          }
        }

        deliver(snapshot: eventFirst);
        try {
          final result =
              await current.synthesisResult as TtsSynthesisFailedResult;
          expect(result.error.code, TtsErrorCode.outputWriteFailed);
          expect(result.error.cause, same(lost));
          final stopped =
              await queued.synthesisResult as TtsSynthesisStoppedResult;
          expect(stopped.reason, TtsSynthesisStopReason.queueHalted);
          final fresh = flow.speak('new');
          expect(
            await fresh.synthesisResult,
            isA<TtsSynthesisCompletedResult>(),
          );
          expect(device.marks, [1, if (method == 'markPcm') 1, 2]);
          deliver(snapshot: !eventFirst);
          await finishReplacementPlayback();
          final failed = events.where(
            (e) => e.type == TtsRequestEventType.requestPlaybackFailed,
          );
          // 已封口的前段只报播放失败，第二段尚在写入，只报合成失败。
          expect(failed.single.requestKey, head.requestKey);
          expect(failed.single.error?.cause, same(lost));
          final writeFailure = events.singleWhere(
            (e) => e.type == TtsRequestEventType.requestSynthesisFailed,
          );
          expect(writeFailure.requestKey, current.requestKey);
          expect(writeFailure.outputError?.cause, same(lost));
          expect(
            events
                .where(
                  (e) => e.type == TtsRequestEventType.requestPlaybackCompleted,
                )
                .map((e) => e.requestKey),
            [fresh.requestKey],
          );
        } finally {
          if (!device.reply.isCompleted) {
            device.reply.completeError(commandError);
          }
        }
      });
    }
  }

  test('EOF failure without a stop still halts the queue', () async {
    final device = _DelayedEnd();
    await initialize(device);
    final failure = flow.requestEvents.firstWhere(
      (event) => event.type == TtsRequestEventType.requestSynthesisFailed,
    );
    final first = flow.speak('failed EOF');
    final next = flow.speak('queued');
    await device.sealing.future;
    const error = AudioException('nativeFailure', 'EOF');
    device.reply.completeError(error);
    final result = await first.synthesisResult as TtsSynthesisFailedResult;
    expect(result.error.code, TtsErrorCode.outputWriteFailed);
    expect(result.error.cause, same(error));
    final event = await failure;
    expect(event.outputId, output.outputId);
    expect(event.outputError?.requestKey, first.requestKey);
    expect(event.outputError?.cause, same(error));
    final stopped = await next.synthesisResult as TtsSynthesisStoppedResult;
    expect(stopped.reason, TtsSynthesisStopReason.queueHalted);
    expect(device.ended, [1]);
  });

  test('session stop releases both requests on native stop error', () async {
    final device = _SharedConnection()..rejectStop = true;
    await initialize(device);
    final first = flow.speak('one');
    final second = flow.speak('two');
    await second.synthesisResult;
    final stopped = <String>[];
    final sub = flow.requestEvents
        .where((e) => e.type == TtsRequestEventType.requestPlaybackStopped)
        .listen((e) => stopped.add(e.requestKey));
    addTearDown(sub.cancel);
    await expectLater(
      flow.stopSession(),
      throwsA(
        isA<AudioException>().having((e) => e.code, 'code', 'nativeFailure'),
      ),
    );
    expect(flow.isSessionPaused, isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(stopped, unorderedEquals([first.requestKey, second.requestKey]));
    device.rejectStop = false;
    await flow.stopSession();
    expect(flow.isSessionPaused, isFalse);
    expect(stopped, hasLength(2));
  });

  test('a rejected freeze releases both slots without replay', () async {
    final device = _SharedConnection();
    await initialize(device);
    final first = flow.speak('one');
    final second = flow.speak('two');
    await second.synthesisResult;
    final events = <TtsRequestEvent>[];
    final sub = flow.requestEvents.listen(events.add);
    addTearDown(sub.cancel);
    final position = output.playbackPositionEvents.first;
    device.controller.add(
      const AudioPlatformEvent(
        generation: 1,
        state: AudioState.playing,
        position: Duration(milliseconds: 100),
      ),
    );
    expect((await position).requestKey, first.requestKey);
    final stopping = expectLater(
      second.stopPlayback(),
      throwsA(isA<AudioException>().having((e) => e.code, 'code', 'protocol')),
    );
    await device.freezing.future;
    device.cursor.complete(0);
    await stopping;
    await Future<void>.delayed(Duration.zero);
    expect(device.generation, 1);
    expect(first.hasActivePlayback, isFalse);
    expect(second.hasActivePlayback, isFalse);
    expect(
      events
          .where((e) => e.type == TtsRequestEventType.requestPlaybackFailed)
          .map((e) => e.requestKey),
      [first.requestKey],
    );
    final third = flow.speak('three');
    final fourth = flow.speak('four');
    expect(await third.synthesisResult, isA<TtsSynthesisCompletedResult>());
    await Future<void>.delayed(Duration.zero);
    expect(fourth.hasActivePlayback, isTrue);
    expect(await fourth.synthesisResult, isA<TtsSynthesisCompletedResult>());
    expect(device.generation, 2);
    expect(
      events
          .where((e) => e.type == TtsRequestEventType.requestPlaybackStopped)
          .map((e) => e.requestKey),
      [second.requestKey],
    );
  });

  for (final routeLost in [false, true]) {
    final fault = routeLost ? 'route loss' : 'a backward cursor';
    test('concurrent stops release the backlog after $fault', () async {
      final device = _SharedConnection();
      await initialize(
        device,
        prefetchThirdPcm: true,
        config: const TtsFlowConfig(
          synthesisAdmissionPolicy: TtsBoundedPlaybackBacklogPolicy(
            maxOutstandingPlaybackRequests: 3,
          ),
        ),
      );
      final first = flow.speak('one');
      final second = flow.speak('two');
      final third = flow.speak('three');
      final fourth = flow.speak('four');
      expect(await third.synthesisResult, isA<TtsSynthesisCompletedResult>());
      expect(fourth.hasActivePlayback, isFalse);
      final outputFailures = <TtsOutputPlaybackFailedEvent>[];
      final failed = output.playbackFailedEvents.listen(outputFailures.add);
      addTearDown(failed.cancel);
      final events = <TtsRequestEvent>[];
      final sub = flow.requestEvents.listen(events.add);
      addTearDown(sub.cancel);
      final position = output.playbackPositionEvents.first;
      device.controller.add(
        const AudioPlatformEvent(
          generation: 1,
          state: AudioState.playing,
          position: Duration(milliseconds: 100),
        ),
      );
      expect((await position).requestKey, first.requestKey);
      final stopping = second.stopPlayback();
      await device.freezing.future;
      final concurrent = first.stopPlayback();
      if (routeLost) {
        device.controller.add(
          const AudioPlatformEvent(
            generation: 1,
            state: AudioState.failed,
            error: AudioException('routeChanged', 'lost during freeze'),
          ),
        );
        await Future.wait([stopping, concurrent]);
      } else {
        final rejected = expectLater(
          stopping,
          throwsA(
            isA<AudioException>().having((e) => e.code, 'code', 'protocol'),
          ),
        );
        device.cursor.complete(0);
        await Future.wait([rejected, concurrent]);
      }
      expect(await fourth.synthesisResult, isA<TtsSynthesisCompletedResult>());
      final writes = device.writes.length;
      if (routeLost) device.cursor.complete(0);
      await Future<void>.delayed(Duration.zero);
      expect(device.writes, hasLength(writes));
      expect(device.generation, 2);
      expect(fourth.hasActivePlayback, isTrue);
      await finishReplacementPlayback();
      expect(
        events
            .where(
              (e) => e.type == TtsRequestEventType.requestPlaybackCompleted,
            )
            .map((e) => e.requestKey),
        [fourth.requestKey],
      );
      for (final item in [first, second, third]) {
        expect(item.hasActivePlayback, isFalse);
      }
      expect(
        events
            .where((e) => e.type == TtsRequestEventType.requestPlaybackStopped)
            .map((e) => e.requestKey),
        unorderedEquals([first.requestKey, second.requestKey]),
      );
      final failures = events.where(
        (e) => e.type == TtsRequestEventType.requestPlaybackFailed,
      );
      expect(failures.map((e) => e.requestKey), [third.requestKey]);
      final code = routeLost ? 'routeChanged' : 'protocol';
      expect((failures.single.error!.cause! as AudioException).code, code);
      expect(
        outputFailures.map((e) => e.requestKey),
        unorderedEquals([
          if (routeLost) ...[first.requestKey, second.requestKey],
          third.requestKey,
        ]),
      );
      for (final failure in outputFailures) {
        expect((failure.error.cause! as AudioException).code, code);
      }
    });
  }

  test('stop reports only the played part of the second request', () async {
    final device = _SharedConnection();
    await initialize(device);
    final first = flow.speak('one');
    final second = flow.speak('two');
    await second.synthesisResult;
    final terminal = output.playbackStates.firstWhere(
      (event) => event.snapshot.state == AudioState.stopped,
    );
    final positions = <TtsPlaybackPositionEvent>[];
    final sub = output.playbackPositionEvents.listen(positions.add);
    addTearDown(sub.cancel);
    final stopping = second.stopPlayback();
    await device.freezing.future;
    // 按协商采样率模拟播完前段 300 ms 和后段 150 ms。
    final pcm = device.input as PcmInput;
    device.cursor.complete(pcm.sampleRate * 450 ~/ 1000);
    await stopping;
    await Future<void>.delayed(Duration.zero);
    expect(first.hasActivePlayback, isFalse);
    expect(second.hasActivePlayback, isFalse);
    expect((await terminal).requestKey, second.requestKey);
    expect(
      (await terminal).snapshot.position,
      const Duration(milliseconds: 150),
    );
    expect(positions.map((e) => (e.requestKey, e.position.inMilliseconds)), [
      (first.requestKey, 300),
      (second.requestKey, 150),
    ]);
  });

  test(
    'session failure before open reply leaves the replacement live',
    () async {
      final device = _DelayedOpen();
      await initialize(device);
      final failures = <TtsOutputPlaybackFailedEvent>[];
      final sub = output.playbackFailedEvents.listen(failures.add);
      addTearDown(sub.cancel);
      final first = flow.speak('one');
      await device.opening.future;
      const lost = AudioPlatformEvent(
        generation: 1,
        state: AudioState.failed,
        error: AudioException('mediaServicesReset', 'reset while opening'),
      );
      device.controller.add(lost);
      await Future<void>.delayed(Duration.zero);
      expect(device.writes, isEmpty);
      expect(failures.single.requestKey, first.requestKey);
      expect(
        (failures.single.error.cause! as AudioException).code,
        'mediaServicesReset',
      );
      final next = flow.speak('two');
      expect(await next.synthesisResult, isA<TtsSynthesisCompletedResult>());
      expect(device.generation, 2);
      expect(device.writes, isNotEmpty);
      final written = device.writes.length;
      device.reply.complete();
      device.controller.add(lost);
      await Future<void>.delayed(Duration.zero);
      expect(device.writes, hasLength(written));
      expect(failures, hasLength(1));
      expect(next.hasActivePlayback, isTrue);
    },
  );

  test(
    'stop during open lets the next request play before a late error',
    () async {
      final device = _DelayedOpen();
      await initialize(device);
      final failures = <TtsOutputPlaybackFailedEvent>[];
      final sub = output.playbackFailedEvents.listen(failures.add);
      addTearDown(sub.cancel);
      final first = flow.speak('one');
      await device.opening.future;
      try {
        await first.stopPlayback();
        expect(device.controls, contains('stop'));
        final next = flow.speak('two');
        expect(await next.synthesisResult, isA<TtsSynthesisCompletedResult>());
        expect(device.generation, 2);
        final written = List.of(device.writes);
        expect(written, isNotEmpty);
        device.reply.completeError(
          const AudioException('nativeFailure', 'stale open'),
        );
        await Future<void>.delayed(Duration.zero);
        expect(device.writes, written);
        expect(failures, isEmpty);
        expect(next.hasActivePlayback, isTrue);
      } finally {
        if (!device.reply.isCompleted) device.reply.complete();
      }
    },
  );

  test('route loss during reopen keeps only successor progress', () async {
    final device = _DelayedOpen(delayGeneration: 2);
    await initialize(device);
    final first = flow.speak('one');
    final second = flow.speak('two');
    await second.synthesisResult;
    final positions = <TtsPlaybackPositionEvent>[];
    final sub = output.playbackPositionEvents.listen(positions.add);
    addTearDown(sub.cancel);
    final failed = output.playbackFailedEvents.first;
    final stopping = first.stopPlayback();
    await device.freezing.future;
    // 设备已播完首段，并进入第二段 150 ms。
    final pcm = device.input as PcmInput;
    device.cursor.complete(pcm.sampleRate * 450 ~/ 1000);
    try {
      await stopping;
      await device.opening.future;
      expect(
        output.currentSnapshot?.position,
        const Duration(milliseconds: 150),
      );
      device.controller.add(
        const AudioPlatformEvent(
          generation: 2,
          state: AudioState.failed,
          error: AudioException('routeChanged', 'lost while reopening'),
        ),
      );
      final failure = await failed;
      expect(failure.requestKey, second.requestKey);
      expect((failure.error.cause! as AudioException).code, 'routeChanged');
      expect(positions.map((e) => (e.requestKey, e.position.inMilliseconds)), [
        (first.requestKey, 300),
        (second.requestKey, 150),
      ]);
      final next = flow.speak('new');
      expect(await next.synthesisResult, isA<TtsSynthesisCompletedResult>());
      expect(device.generation, 3);
      final writes = device.writes.length;
      device.reply.complete();
      await Future<void>.delayed(Duration.zero);
      expect(device.writes, hasLength(writes));
      expect(next.hasActivePlayback, isTrue);
    } finally {
      if (!device.reply.isCompleted) device.reply.complete();
    }
  });

  test(
    'session resume during withdrawal only starts the retained request',
    () async {
      final device = _DelayedOpen(delayGeneration: 2);
      await initialize(device);
      final kept = flow.speak('one');
      final removed = flow.speak('two');
      await removed.synthesisResult;
      await flow.pauseSession();
      final stopping = removed.stopPlayback();
      try {
        await device.freezing.future;
        await flow.resumeSession();
        expect(flow.isSessionPaused, isFalse);
        expect(device.controls, ['pause']);
        device.cursor.complete(0);
        await stopping;
        await device.opening.future;
        expect(device.controls, ['pause', 'stop']);
        device.reply.complete();
        await Future<void>.delayed(Duration.zero);
        expect(kept.hasActivePlayback, isTrue);
        expect(removed.hasActivePlayback, isFalse);
        expect(output.currentSnapshot?.state, AudioState.draining);
      } finally {
        if (!device.cursor.isCompleted) device.cursor.complete(0);
        if (!device.reply.isCompleted) device.reply.complete();
        await stopping;
      }
    },
  );

  test('session resumes while opening pause is unacknowledged', () async {
    final device = _DelayedOpenAndPause();
    await initialize(device);
    final request = flow.speak('one');
    try {
      await device.opening.future;
      await Future<void>.delayed(Duration.zero);
      expect(request.hasActivePlayback, isTrue);
      await flow.pauseSession();
      device.reply.complete();
      await device.pausing.future;
      await flow.resumeSession();
      expect(flow.isSessionPaused, isFalse);
      expect(device.controls, ['pause']);
      expect(device.writes, isEmpty);
      device.paused.complete();
      expect(await request.synthesisResult, isA<TtsSynthesisCompletedResult>());
      expect(device.controls, ['pause', 'resume']);
      expect(device.writes, isNotEmpty);
      expect(output.currentSnapshot?.state, AudioState.draining);
    } finally {
      if (!device.reply.isCompleted) device.reply.complete();
      if (!device.paused.isCompleted) device.paused.complete();
    }
  });

  for (final dispose in [false, true]) {
    test(
      'session shutdown interrupts pending resume, dispose=$dispose',
      () async {
        final device = _DelayedResume();
        await initialize(device);
        final request = flow.speak('one');
        await request.synthesisResult;
        await flow.pauseSession();
        final events = <TtsRequestEvent>[];
        final sub = flow.requestEvents.listen(events.add);
        addTearDown(sub.cancel);
        final resume = flow.resumeSession();
        await device.sent.future;
        final shutdown = dispose ? flow.dispose() : flow.stopSession();
        try {
          await Future.wait([resume, shutdown])
              .timeout(const Duration(seconds: 2));
          expect(device.controls, ['pause', 'resume', 'stop']);
          if (!dispose) {
            expect(request.hasActivePlayback, isFalse);
            final next = flow.speak('next');
            expect(
              await next.synthesisResult,
              isA<TtsSynthesisCompletedResult>(),
            );
            expect(device.generation, 2);
          }
          device.reply.completeError(
            const AudioException('nativeFailure', 'late'),
          );
          await Future<void>.delayed(Duration.zero);
          expect(
            events.where(
              (e) => e.type == TtsRequestEventType.requestPlaybackResumed,
            ),
            isEmpty,
          );
        } finally {
          if (!device.reply.isCompleted) device.reply.complete();
          await shutdown;
        }
      },
    );
  }

  test('session stop discards both shared segments without freezing', () async {
    final device = _SharedConnection();
    await initialize(device);
    final first = flow.speak('one');
    final second = flow.speak('two');
    await second.synthesisResult;
    final stopped = <String>[];
    final sub = flow.requestEvents
        .where((e) => e.type == TtsRequestEventType.requestPlaybackStopped)
        .listen((e) => stopped.add(e.requestKey));
    addTearDown(sub.cancel);
    device.cursor.complete(0);
    await flow.stopSession();
    await Future<void>.delayed(Duration.zero);
    expect(device.freezing.isCompleted, isFalse);
    expect(device.controls, ['stop']);
    expect(stopped, unorderedEquals([first.requestKey, second.requestKey]));
    expect(
      await flow.speak('next').synthesisResult,
      isA<TtsSynthesisCompletedResult>(),
    );
    expect(device.generation, 2);
  });

  for (final policy in MulticastOutputErrorPolicy.values) {
    test(
      'nested session stop unblocks second mark without freezing, $policy',
      () async {
        final device = _DelayedSecondMark();
        late MulticastOutput broadcast;
        await initialize(
          device,
          wrap: (speaker) {
            broadcast = MulticastOutput(
              outputs: [
                PrioritizedOutput(primary: speaker),
                NullOutput(),
              ],
              errorPolicy: policy,
            );
            return PrioritizedOutput(primary: broadcast);
          },
        );
        final head = flow.speak('one');
        final tail = flow.speak('two');
        await device.sealing.future;
        final stopping = flow.stopSession();
        try {
          await stopping.timeout(const Duration(seconds: 2));
          expect(
            await head.synthesisResult,
            isA<TtsSynthesisCompletedResult>(),
          );
          expect(await tail.synthesisResult, isA<TtsSynthesisStoppedResult>());
          expect(device.freezing.isCompleted, isFalse);
          expect(device.controls, ['stop']);
          expect(broadcast.hasActivePlayback(head.requestKey), isFalse);
          expect(broadcast.hasActivePlayback(tail.requestKey), isFalse);
          final next = flow.speak('new');
          expect(
            await next.synthesisResult,
            isA<TtsSynthesisCompletedResult>(),
          );
          expect(device.generation, 2);
          device.reply.completeError(
            const AudioException('nativeFailure', 'old mark'),
          );
          await Future<void>.delayed(Duration.zero);
          expect(next.hasActivePlayback, isTrue);
        } finally {
          if (!device.cursor.isCompleted) device.cursor.complete(0);
          if (!device.reply.isCompleted) device.reply.complete(true);
          await stopping;
        }
      },
    );
  }
  test('session stop interrupts shared second mark without replay', () async {
    final device = _DelayedSecondMark();
    await initialize(device);
    final first = flow.speak('one');
    final second = flow.speak('two');
    await device.sealing.future;
    try {
      await flow.stopSession().timeout(const Duration(seconds: 2));
      expect(await first.synthesisResult, isA<TtsSynthesisCompletedResult>());
      expect(await second.synthesisResult, isA<TtsSynthesisStoppedResult>());
      expect(device.freezing.isCompleted, isFalse);
      expect(device.controls, ['stop']);
      final next = flow.speak('next');
      expect(await next.synthesisResult, isA<TtsSynthesisCompletedResult>());
      device.reply.completeError(
        const AudioException('nativeFailure', 'old mark'),
      );
      await Future<void>.delayed(Duration.zero);
      expect(next.hasActivePlayback, isTrue);
      expect(device.marks, [1, 1, 2]);
    } finally {
      if (!device.reply.isCompleted) device.reply.complete(true);
      if (!device.cursor.isCompleted) device.cursor.complete(0);
    }
  });

  test('paused observers do not block nested playback disposal', () async {
    final device = _DelayedDispose();
    late MulticastOutput group;
    late PrioritizedOutput outer;
    await initialize(
      device,
      wrap: (speaker) {
        group = MulticastOutput(outputs: [speaker, MemoryOutput()]);
        return outer = PrioritizedOutput(primary: group);
      },
    );
    final subscriptions = [
      for (final stream in <Stream<Object>>[
        flow.requestEvents,
        output.playbackStates,
        group.playbackCompletedEvents,
        outer.auxiliaryErrors,
      ])
        stream.listen((_) {})..pause(),
    ];
    final ends = [for (final sub in subscriptions) sub.asFuture<void>()];
    final request = flow.speak('one');
    await request.synthesisResult;
    final closing = flow.dispose();
    try {
      await device.disposing.future;
      device.release.complete();
      await closing.timeout(const Duration(seconds: 2));
      expect(request.hasActivePlayback, isFalse);
      expect(device.controller.isClosed, isTrue);
    } finally {
      for (final sub in subscriptions) {
        sub.resume();
      }
      await closing;
      await Future.wait(ends);
    }
  });

  test('concurrent disposal rejects new requests and shares cleanup', () async {
    final device = _DelayedDispose();
    await initialize(device);
    final first = flow.dispose();
    await device.disposing.future;
    var finished = false;
    final second = flow.dispose().whenComplete(() => finished = true);
    try {
      await Future<void>.delayed(Duration.zero);
      expect(finished, isFalse);
      expect(() => flow.speak('late'), throwsStateError);
    } finally {
      device.release.complete();
      await Future.wait([first, second]);
    }
  });

  test('standalone output releases a late connection on disposal', () async {
    await initialize(_Connection());
    final gate = Completer<void>();
    final device = _Connection();
    final platform = _Platform(device, createGate: gate);
    StreamAudioPlatform.instance = platform;
    final standalone = StreamAudioOutput();
    final opening = standalone.init();
    await platform.creating.future;
    final closing = standalone.dispose();
    gate.complete();
    await expectLater(opening, throwsStateError);
    await closing;
    expect(device.controller.isClosed, isTrue);
    await expectLater(standalone.init(), throwsStateError);
  });

  test('late initialization cannot revive disposed output', () async {
    final gate = Completer<void>();
    final device = _Connection();
    final platform = _Platform(device, createGate: gate);
    StreamAudioPlatform.instance = platform;
    flow = TtsFlow(
      engine: SineTtsEngine(engineId: 'fixture', supportsStreaming: true),
      defaultOutput: StreamAudioOutput(),
    );
    final opening = flow.init();
    await platform.creating.future;
    final closing = flow.dispose();
    await Future<void>.delayed(Duration.zero);
    gate.complete();
    await expectLater(opening, throwsStateError);
    await closing;
    expect(device.controller.isClosed, isTrue);
    expect(flow.isInitialized, isFalse);
  });

  test('device disposal error closes observers and ends the flow', () async {
    final device = _DelayedDispose();
    await initialize(device);
    final states = output.playbackStates.drain<void>();
    final events = flow.requestEvents.drain<void>();
    final request = flow.speak('one');
    await request.synthesisResult;
    final closing = flow.dispose();
    await device.disposing.future;
    const error = AudioException('backendDisconnected', 'cleanup failed');
    device.release.completeError(error);
    await expectLater(closing, throwsA(same(error)));
    expect(flow.isInitialized, isFalse);
    expect(request.hasActivePlayback, isFalse);
    await Future.wait([states, events]).timeout(const Duration(seconds: 2));
  });

  test('dispose interrupts shared second mark without freezing', () async {
    final device = _DelayedSecondMark();
    await initialize(device);
    flow.speak('one');
    final second = flow.speak('two');
    await device.sealing.future;
    final closing = flow.dispose();
    try {
      await closing.timeout(const Duration(seconds: 2));
      expect(await second.synthesisResult, isA<TtsSynthesisStoppedResult>());
      expect(device.freezing.isCompleted, isFalse);
      expect(device.controls, ['stop']);
    } finally {
      if (!device.reply.isCompleted) device.reply.complete(true);
      if (!device.cursor.isCompleted) device.cursor.complete(0);
      await closing;
    }
  });

  test(
    'route loss fails resume and allows retry before old device replies',
    () async {
      final device = _DelayedResume();
      await initialize(device);
      final events = <TtsRequestEvent>[];
      final sub = flow.requestEvents.listen(events.add);
      addTearDown(sub.cancel);
      final first = flow.speak('first');
      await first.synthesisResult;
      await flow.pauseSession();
      final next = flow.speak('queued');
      final resume = flow.resumeSession();
      try {
        await device.sent.future;
        device.controller.add(
          const AudioPlatformEvent(
            generation: 1,
            state: AudioState.failed,
            error: AudioException('routeChanged', 'lost during resume'),
          ),
        );
        await expectLater(
          resume.timeout(const Duration(seconds: 2)),
          throwsA(
            isA<AudioException>().having((e) => e.code, 'code', 'routeChanged'),
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(flow.isSessionPaused, isTrue);
        expect(first.hasActivePlayback, isFalse);
        expect(device.generation, 1);
        await flow.resumeSession();
        expect(flow.isSessionPaused, isFalse);
        expect(
          await next.synthesisResult.timeout(const Duration(seconds: 2)),
          isA<TtsSynthesisCompletedResult>(),
        );
        expect(device.generation, 2);
        device.reply.completeError(
          const AudioException('nativeFailure', 'late'),
        );
        await Future<void>.delayed(Duration.zero);
        expect(
          events
              .where((e) => e.type == TtsRequestEventType.requestPlaybackFailed)
              .map((e) => e.requestKey),
          [first.requestKey],
        );
        expect(
          events.where(
            (e) => e.type == TtsRequestEventType.requestPlaybackResumed,
          ),
          isEmpty,
        );
        expect(next.hasActivePlayback, isTrue);
      } finally {
        if (!device.reply.isCompleted) device.reply.complete();
      }
    },
  );

  test('pending session resume survives shared output replacement', () async {
    final device = _DelayedResume();
    await initialize(device);
    final kept = flow.speak('one');
    final removed = flow.speak('two');
    await removed.synthesisResult;
    await flow.pauseSession();
    final resuming = flow.resumeSession().then<Object?>(
      (_) => null,
      onError: (Object error) => error,
    );
    try {
      await device.sent.future;
      await expectLater(
        kept.pausePlayback(),
        throwsA(isA<AudioException>().having((e) => e.code, 'code', 'busy')),
      );
      final stopping = removed.stopPlayback();
      await device.freezing.future;
      device.cursor.complete(0);
      await stopping;
      expect(await resuming, isNull);
      expect(flow.isSessionPaused, isFalse);
      device.reply.completeError(const AudioException('nativeFailure', 'late'));
      await Future<void>.delayed(Duration.zero);
      expect(device.generation, 2);
      expect(kept.hasActivePlayback, isTrue);
      expect(output.currentSnapshot?.state, AudioState.draining);
      final third = flow.speak('three');
      expect(await third.synthesisResult, isA<TtsSynthesisCompletedResult>());
    } finally {
      if (!device.cursor.isCompleted) device.cursor.complete(0);
      if (!device.reply.isCompleted) device.reply.complete();
    }
  });

  test('route loss unblocks stopPlayback without replaying old PCM', () async {
    final device = _SharedConnection();
    await initialize(device);
    final first = flow.speak('one');
    final second = flow.speak('two');
    final third = flow.speak('three');
    await second.synthesisResult;
    final events = <TtsRequestEvent>[];
    final sub = flow.requestEvents.listen(events.add);
    addTearDown(sub.cancel);
    final failures = <TtsOutputPlaybackFailedEvent>[];
    final failed = output.playbackFailedEvents.listen(failures.add);
    addTearDown(failed.cancel);
    final stopping = second.stopPlayback();
    await device.freezing.future;
    device.controller.add(
      const AudioPlatformEvent(
        generation: 1,
        state: AudioState.failed,
        error: AudioException('routeChanged', 'output changed'),
      ),
    );
    await stopping;
    expect(await third.synthesisResult, isA<TtsSynthesisCompletedResult>());
    expect(first.hasActivePlayback, isFalse);
    expect(second.hasActivePlayback, isFalse);
    expect(third.hasActivePlayback, isTrue);
    final written = device.writes.length;
    device.cursor.complete(0);
    await Future<void>.delayed(Duration.zero);
    expect(device.generation, 2);
    expect(device.writes, hasLength(written));
    expect(
      failures.map((event) => event.requestKey),
      unorderedEquals([first.requestKey, second.requestKey]),
    );
    for (final event in failures) {
      expect((event.error.cause! as AudioException).code, 'routeChanged');
    }
    // 输出层记录两段失效，Flow 对主动撤销的请求只发布停止终态。
    expect(
      events
          .where(
            (event) =>
                event.type == TtsRequestEventType.requestPlaybackFailed ||
                event.type == TtsRequestEventType.requestPlaybackStopped,
          )
          .map((event) => (event.requestKey, event.type)),
      unorderedEquals([
        (first.requestKey, TtsRequestEventType.requestPlaybackFailed),
        (second.requestKey, TtsRequestEventType.requestPlaybackStopped),
      ]),
    );
    expect(third.hasActivePlayback, isTrue);
  });

  test(
    'opted-in PCM queues three on initial and replacement outputs',
    () async {
      await initialize(
        _SharedConnection(),
        prefetchThirdPcm: true,
        config: const TtsFlowConfig(
          synthesisAdmissionPolicy: TtsBoundedPlaybackBacklogPolicy(
            maxOutstandingPlaybackRequests: 3,
          ),
        ),
      );
      Future<void> queueThree() async {
        final items = [
          for (final text in ['one', 'two', 'three']) flow.speak(text),
        ];
        for (final item in items) {
          expect(
            await item.synthesisResult,
            isA<TtsSynthesisCompletedResult>(),
          );
          expect(item.hasActivePlayback, isTrue);
        }
      }

      await queueThree();
      final before = connection.writes.toList();
      final failed = output.playbackFailedEvents.take(3).toList();
      final replacement = _SharedConnection();
      StreamAudioPlatform.instance = _Platform(replacement);
      await connection.controller.close();
      expect(
        (await failed).map((event) => event.requestKey).toSet(),
        hasLength(3),
      );
      await queueThree();
      expect(replacement.writes, before);
      expect(replacement.generation, 1);
    },
  );

  test(
    'cancelling look-ahead preserves both slots and admits the next request',
    () async {
      final device = _SharedConnection();
      await initialize(
        device,
        config: const TtsFlowConfig(
          synthesisAdmissionPolicy: TtsBoundedPlaybackBacklogPolicy(
            maxOutstandingPlaybackRequests: 3,
          ),
        ),
      );
      final first = flow.speak('one');
      await first.synthesisResult;
      final segment = device.writes.toList();
      final second = flow.speak('two');
      final cancelled = flow.speak('discard this');
      final next = flow.speak('four');
      final started = next.events.firstWhere(
        (event) => event.type == TtsRequestEventType.requestStarted,
      );
      await cancelled.events.firstWhere(
        (event) => event.type == TtsRequestEventType.requestStarted,
      );
      await Future<void>.delayed(Duration.zero);
      expect(cancelled.hasActivePlayback, isFalse);
      await cancelled.stopSynthesis();
      expect(await cancelled.synthesisResult, isA<TtsSynthesisStoppedResult>());
      await started;
      await Future<void>.delayed(Duration.zero);
      expect(first.hasActivePlayback, isTrue);
      expect(second.hasActivePlayback, isTrue);
      expect(next.hasActivePlayback, isFalse);
      expect(device.writes, [...segment, ...segment]);
      expect(device.freezing.isCompleted, isFalse);
      expect(device.controls, isEmpty);

      // 只释放第一段，第四段应直接接在第二段之后。
      device.controller.add(
        const AudioPlatformEvent(
          generation: 1,
          state: AudioState.playing,
          position: Duration(milliseconds: 300),
        ),
      );
      expect(await next.synthesisResult, isA<TtsSynthesisCompletedResult>());
      expect(device.generation, 1);
      expect(device.writes, [...segment, ...segment, ...segment]);
      expect(second.hasActivePlayback, isTrue);
      expect(cancelled.hasActivePlayback, isFalse);
      expect(next.hasActivePlayback, isTrue);
    },
  );

  for (final (slots, cancel) in [(2, false), (3, false), (3, true)]) {
    test(
      'paused route holds $slots PCM requests (cancel waiter=$cancel)',
      () async {
        await initialize(
          _SharedConnection(),
          prefetchThirdPcm: slots == 3,
          config: const TtsFlowConfig(
            synthesisAdmissionPolicy: TtsEagerSynthesisAdmissionPolicy(),
          ),
        );
        final active = [for (var i = 0; i < slots; i++) flow.speak('queued')];
        final waiting = flow.speak('waiting');
        await active.last.synthesisResult;
        await waiting.events.firstWhere(
          (event) => event.type == TtsRequestEventType.requestStarted,
        );
        // 零延迟引擎已交出首块，后继的 startWrite 在等待序列名额。
        await Future<void>.delayed(Duration.zero);
        expect(waiting.hasActivePlayback, isFalse);
        await flow.pauseSession();
        final before = connection.writes.length;
        connection.controller.add(
          const AudioPlatformEvent(
            generation: 1,
            state: AudioState.failed,
            error: AudioException('routeChanged', 'output changed'),
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(flow.isSessionPaused, isTrue);
        expect(waiting.hasActivePlayback, isTrue);
        expect(connection.writes, hasLength(before));
        final survivor = cancel ? flow.speak('survivor') : waiting;
        if (cancel) {
          await waiting.stopSynthesis();
          expect(
            await waiting.synthesisResult,
            isA<TtsSynthesisStoppedResult>(),
          );
          expect(connection.writes, hasLength(before));
          expect(flow.isSessionPaused, isTrue);
        }
        await flow.resumeSession();
        expect(
          await survivor.synthesisResult,
          isA<TtsSynthesisCompletedResult>(),
        );
        if (!cancel) expect(connection.generation, 2);
        expect(connection.writes.length, greaterThan(before));
      },
    );
  }

  for (final nested in [false, true]) {
    test('resume during decoder admission, nested=$nested', () async {
      final device = _HeldDecoderDevice();
      StreamAudioPlatform.instance = _Platform(device);
      output = StreamAudioOutput();
      flow = TtsFlow(
        config: const TtsFlowConfig(
          synthesisAdmissionPolicy: TtsEagerSynthesisAdmissionPolicy(),
        ),
        engine: FileTtsEngine(
          engineId: 'fixture',
          provider: RawBytesContentProvider(
            bytes: Uint8List(16),
            audioSpec: const TtsAudioSpec.mp3(),
          ),
        ),
        defaultOutput: nested
            ? PrioritizedOutput(primary: MulticastOutput(outputs: [output]))
            : output,
      );
      await flow.init();
      final first = flow.speak('first');
      final second = flow.speak('second');
      final third = flow.speak('third');
      await second.synthesisResult;
      await third.events.firstWhere(
        (e) => e.type == TtsRequestEventType.requestStarted,
      );
      await Future<void>.delayed(Duration.zero);
      await flow.pauseSession();
      final failures = output.playbackFailedEvents.take(2).toList();
      device.controller.add(
        const AudioPlatformEvent(
          generation: 1,
          state: AudioState.failed,
          error: AudioException('routeChanged', 'sink replaced'),
        ),
      );
      try {
        await device.creating.future;
        expect(
          (await failures).map((e) => e.requestKey),
          unorderedEquals([first.requestKey, second.requestKey]),
        );
        expect(third.hasActivePlayback, isFalse);
        await flow.resumeSession();
      } finally {
        device.release.complete();
      }
      expect(await third.synthesisResult, isA<TtsSynthesisCompletedResult>());
      expect(device.starts, [false, false]);
      expect(device.controls, ['pause']);
    });
  }

  test('transport loss rebuilds only for the waiting request', () async {
    await initialize(
      _SharedConnection(),
      config: const TtsFlowConfig(
        synthesisAdmissionPolicy: TtsEagerSynthesisAdmissionPolicy(),
      ),
    );
    final failures = <TtsOutputPlaybackFailedEvent>[];
    final sub = output.playbackFailedEvents.listen(failures.add);
    addTearDown(sub.cancel);
    final first = flow.speak('one');
    await first.synthesisResult;
    final oneRequest = connection.writes.toList();
    final second = flow.speak('two');
    final third = flow.speak('one');
    await second.synthesisResult;
    await third.events.firstWhere(
      (event) => event.type == TtsRequestEventType.requestStarted,
    );
    await Future<void>.delayed(Duration.zero);
    await flow.pauseSession();
    final replacement = _SharedConnection();
    StreamAudioPlatform.instance = _Platform(replacement);
    await connection.controller.close();
    await Future<void>.delayed(Duration.zero);
    expect(
      failures.map((e) => e.requestKey),
      unorderedEquals([first.requestKey, second.requestKey]),
    );
    expect(flow.isSessionPaused, isTrue);
    expect(replacement.writes, isEmpty);
    await flow.resumeSession();
    expect(await third.synthesisResult, isA<TtsSynthesisCompletedResult>());
    expect(replacement.generation, 1);
    expect(replacement.writes, oneRequest);
    expect(third.hasActivePlayback, isTrue);
  });

  test(
    'stop during disconnected output disposal does not wait for cleanup',
    () async {
      final device = _DelayedDispose();
      await initialize(device);
      await device.controller.close();
      final replacement = _Platform(_Connection());
      StreamAudioPlatform.instance = replacement;
      final request = flow.speak('cancel while disposing');
      await device.disposing.future;
      try {
        await request.stopSynthesis();
        expect(
          await request.synthesisResult.timeout(const Duration(seconds: 2)),
          isA<TtsSynthesisStoppedResult>(),
        );
      } finally {
        device.release.complete();
      }
      await Future<void>.delayed(Duration.zero);
      expect(replacement.creating.isCompleted, isFalse);
      expect(
        await flow.speak('recover').synthesisResult,
        isA<TtsSynthesisCompletedResult>(),
      );
    },
  );

  test(
    'cancelled cleanup cannot stall or fail the replacement request',
    () async {
      final device = _DelayedDispose();
      await initialize(device);
      await device.controller.close();
      final next = _Platform(_Connection());
      StreamAudioPlatform.instance = next;
      final cancelled = flow.speak('lost');
      await device.disposing.future;
      await cancelled.stopSynthesis();
      expect(await cancelled.synthesisResult, isA<TtsSynthesisStoppedResult>());
      final fresh = flow.speak('fresh');
      try {
        expect(
          await fresh.synthesisResult.timeout(const Duration(seconds: 2)),
          isA<TtsSynthesisCompletedResult>(),
        );
      } finally {
        device.release.completeError(
          const AudioException('nativeFailure', 'late release failure'),
        );
        await Future<void>.delayed(Duration.zero);
      }
      expect(fresh.hasActivePlayback, isTrue);
      expect(next.connection.generation, 1);
      await fresh.pausePlayback();
      await fresh.resumePlayback();
      expect(next.connection.controls, ['pause', 'resume']);
    },
  );

  test(
    'cancelled cleanup still holds a slot and delays final disposal',
    () async {
      final first = _DelayedDispose();
      final second = _DelayedDispose();
      await initialize(first);
      final fresh = _Platform(_Connection());
      try {
        for (final device in [first, second]) {
          await device.controller.close();
          StreamAudioPlatform.instance = device == first
              ? _Platform(second)
              : fresh;
          final request = flow.speak('lost');
          await device.disposing.future.timeout(const Duration(seconds: 2));
          await request.stopSynthesis();
          expect(
            await request.synthesisResult,
            isA<TtsSynthesisStoppedResult>(),
          );
          if (device == first) {
            expect(
              await flow.speak('second').synthesisResult,
              isA<TtsSynthesisCompletedResult>(),
            );
          }
        }
        final queued = flow.speak('third');
        await Future<void>.delayed(Duration.zero);
        expect(fresh.creating.isCompleted, isFalse);
        second.release.complete();
        expect(
          await queued.synthesisResult.timeout(const Duration(seconds: 2)),
          isA<TtsSynthesisCompletedResult>(),
        );
        var closed = false;
        final closing = flow.dispose().whenComplete(() => closed = true);
        await Future<void>.delayed(Duration.zero);
        expect(fresh.connection.controller.isClosed, isTrue);
        expect(closed, isFalse);
        first.release.complete();
        await closing.timeout(const Duration(seconds: 2));
      } finally {
        for (final device in [first, second]) {
          if (!device.release.isCompleted) device.release.complete();
        }
      }
    },
  );

  test(
    'failed disposal of a disconnected player does not poison retries',
    () async {
      final device = _DelayedDispose();
      await initialize(device);
      await device.controller.close();
      final next = _Platform(_Connection());
      StreamAudioPlatform.instance = next;
      final failed = flow.speak('lost');
      await device.disposing.future;
      device.release.completeError(
        const AudioException('backendDisconnected', 'cleanup failed'),
      );
      final result = await failed.synthesisResult as TtsSynthesisFailedResult;
      expect(result.error.code, TtsErrorCode.outputWriteFailed);
      expect(next.creating.isCompleted, isFalse);
      expect(
        await flow.speak('recover').synthesisResult,
        isA<TtsSynthesisCompletedResult>(),
      );
      expect(next.connection.generation, 1);
    },
  );

  group('single-stream connection', () {
    setUp(() => initialize(_Connection()));
    test('cancel during reconnect releases the unused replacement', () async {
      await connection.controller.close();
      final gate = Completer<void>();
      final pending = _Platform(_Connection(), createGate: gate);
      StreamAudioPlatform.instance = pending;
      final request = flow.speak('cancel');
      await pending.creating.future;
      await request.stopSynthesis();
      final next = _Connection();
      StreamAudioPlatform.instance = _Platform(next);
      try {
        expect(
          await request.synthesisResult.timeout(const Duration(seconds: 2)),
          isA<TtsSynthesisStoppedResult>(),
        );
        expect(
          await flow.speak('next').synthesisResult,
          isA<TtsSynthesisCompletedResult>(),
        );
      } finally {
        gate.complete();
      }
      await Future<void>.delayed(Duration.zero);
      expect(pending.connection.controller.isClosed, isTrue);
      expect(pending.connection.generation, 0);
      expect(next.writes, isNotEmpty);
    });

    test(
      'cancelled reconnects occupy slots until native cleanup finishes',
      () async {
        await connection.controller.close();
        final stale = _DelayedDispose();
        final first = _Platform(stale, createGate: Completer<void>());
        final second = _Platform(_Connection(), createGate: Completer<void>());
        final fresh = _Platform(_Connection());
        try {
          for (final platform in [first, second]) {
            StreamAudioPlatform.instance = platform;
            final request = flow.speak('cancel creation');
            await platform.creating.future;
            await request.stopSynthesis();
            expect(
              await request.synthesisResult,
              isA<TtsSynthesisStoppedResult>(),
            );
          }
          StreamAudioPlatform.instance = fresh;
          const context = TtsOutputWriteContext(
            requestKey: 'waiting',
            audioSpec: TtsAudioSpec.pcm(
              PcmDescriptor(
                sampleRateHz: 24000,
                bitsPerSample: 16,
                channels: 1,
              ),
            ),
            voice: null,
            options: null,
          );
          for (var i = 0; i < 128; i++) {
            final opening = output.startWrite(
              context.copyWith(requestKey: 'wait-$i'),
            );
            await Future<void>.delayed(Duration.zero);
            expect(fresh.creating.isCompleted, isFalse);
            final cancelled = expectLater(
              opening,
              throwsA(
                isA<AudioException>().having(
                  (e) => e.code,
                  'code',
                  'cancelled',
                ),
              ),
            );
            await output.cancelWrite(SynthesisControl());
            await cancelled;
          }
          final next = flow.speak('next');
          first.createGate!.complete();
          await stale.disposing.future;
          await Future<void>.delayed(Duration.zero);
          expect(fresh.creating.isCompleted, isFalse);
          stale.release.complete();
          expect(
            await next.synthesisResult,
            isA<TtsSynthesisCompletedResult>(),
          );
          expect(stale.controller.isClosed, isTrue);
          expect(stale.generation, 0);
          expect(fresh.connection.writes, isNotEmpty);
          second.createGate!.completeError(
            const AudioException('nativeFailure', 'late'),
          );
          await Future<void>.delayed(Duration.zero);
          expect(next.hasActivePlayback, isTrue);
        } finally {
          for (final gate in [
            first.createGate!,
            second.createGate!,
            stale.release,
          ]) {
            if (!gate.isCompleted) gate.complete();
          }
        }
      },
    );

    test('dispose waits for both abandoned reconnects to settle', () async {
      await connection.controller.close();
      final stale = _DelayedDispose();
      final first = _Platform(stale, createGate: Completer<void>());
      final second = _Platform(_Connection(), createGate: Completer<void>());
      try {
        for (final platform in [first, second]) {
          StreamAudioPlatform.instance = platform;
          final request = flow.speak('disconnected');
          await platform.creating.future;
          await request.stopSynthesis();
          expect(
            await request.synthesisResult.timeout(const Duration(seconds: 2)),
            isA<TtsSynthesisStoppedResult>(),
          );
        }
        var closed = false;
        final closing = flow.dispose().whenComplete(() => closed = true);
        await Future<void>.delayed(Duration.zero);
        expect(closed, isFalse);
        second.createGate!.completeError(
          const AudioException('backendDisconnected', 'offline'),
        );
        first.createGate!.complete();
        await stale.disposing.future;
        await Future<void>.delayed(Duration.zero);
        expect(closed, isFalse);
        stale.release.complete();
        await closing.timeout(const Duration(seconds: 2));
        expect(stale.controller.isClosed, isTrue);
        expect(stale.generation, 0);
      } finally {
        for (final gate in [
          first.createGate!,
          second.createGate!,
          stale.release,
        ]) {
          if (!gate.isCompleted) gate.complete();
        }
      }
    });

    test('dispose reports a late connection release failure', () async {
      await connection.controller.close();
      final stale = _DelayedDispose();
      final gate = Completer<void>();
      final platform = _Platform(stale, createGate: gate);
      StreamAudioPlatform.instance = platform;
      final request = flow.speak('disconnected');
      await platform.creating.future;
      await request.stopSynthesis();
      expect(await request.synthesisResult, isA<TtsSynthesisStoppedResult>());
      gate.complete();
      await stale.disposing.future;
      const error = AudioException('nativeFailure', 'release failed');
      final closing = expectLater(flow.dispose(), throwsA(same(error)));
      await Future<void>.delayed(Duration.zero);
      stale.release.completeError(error);
      await closing;
      expect(flow.isInitialized, isFalse);
    });

    test('failed reconnect leaves the next request free to recover', () async {
      await connection.controller.close();
      final gate = Completer<void>();
      final pending = _Platform(_Connection(), createGate: gate);
      StreamAudioPlatform.instance = pending;
      final request = flow.speak('failed');
      await pending.creating.future;
      gate.completeError(
        const AudioException('backendDisconnected', 'offline'),
      );
      expect(await request.synthesisResult, isA<TtsSynthesisFailedResult>());
      expect(request.hasActivePlayback, isFalse);
      final next = _Connection();
      StreamAudioPlatform.instance = _Platform(next);
      expect(
        await flow.speak('next').synthesisResult,
        isA<TtsSynthesisCompletedResult>(),
      );
      expect(next.generation, 1);
    });

    test('negotiates only available formats and valid PCM rates', () {
      expect(output.acceptsSpec(const TtsAudioSpec.opus()), isFalse);
      expect(output.acceptsSpec(const TtsAudioSpec.mp3()), isTrue);
      expect(
        output.acceptsSpec(
          const TtsAudioSpec.pcm(
            PcmDescriptor(sampleRateHz: 4000, bitsPerSample: 16, channels: 1),
          ),
        ),
        isFalse,
      );
    });
    test('session controls shared playback and clears queued work', () async {
      final terminals = <String>[];
      final states = output.playbackStates
          .where((event) => event.snapshot.state == AudioState.stopped)
          .listen((event) => terminals.add(event.requestKey));
      addTearDown(states.cancel);
      final first = flow.speak('first');
      final second = flow.speak('second');
      final queued = flow.speak('third');
      await second.synthesisResult;
      await Future.wait([
        flow.pauseSession(),
        flow.resumeSession(),
        flow.pauseSession(),
      ]);
      expect(connection.controls, ['pause', 'resume', 'pause']);
      final stopped = <String>[];
      final sub = flow.requestEvents
          .where((e) => e.type == TtsRequestEventType.requestPlaybackStopped)
          .listen((e) => stopped.add(e.requestKey));
      addTearDown(sub.cancel);
      await flow.stopSession();
      await Future<void>.delayed(Duration.zero);
      expect(terminals, unorderedEquals([first.requestKey, second.requestKey]));
      expect(stopped, unorderedEquals([first.requestKey, second.requestKey]));
      expect(queued.hasActivePlayback, isFalse);
      expect(await queued.synthesisResult, isA<TtsSynthesisStoppedResult>());
      expect(connection.controls, ['pause', 'resume', 'pause', 'stop']);
      expect(
        await flow.speak('new').synthesisResult,
        isA<TtsSynthesisCompletedResult>(),
      );
      expect(connection.generation, 2);
    });

    test(
      'stopSession cancels an in-flight blocked write without a resume',
      () async {
        connection.gate = Completer<void>();
        final first = flow.speak('first');
        final waiting = flow.speak('waiting');
        await connection.started.future;
        await flow.pauseSession();
        await flow.stopSession();
        expect(await first.synthesisResult, isA<TtsSynthesisStoppedResult>());
        expect(await waiting.synthesisResult, isA<TtsSynthesisStoppedResult>());
        expect(connection.controls, ['pause', 'stop']);
        expect(connection.writes, hasLength(1));
        // 在新一代已经接收完输入后才放行旧写入，不能续写旧分块或重复 EOF。
        final oldWrite = connection.gate!;
        connection.gate = null;
        final next = flow.speak('next');
        expect(await next.synthesisResult, isA<TtsSynthesisCompletedResult>());
        final writes = connection.writes.length;
        expect(writes, greaterThan(1));
        oldWrite.complete();
        await Future<void>.delayed(Duration.zero);
        expect(connection.writes, hasLength(writes));
        expect(connection.ended, [2]);
        expect(next.hasActivePlayback, isTrue);
      },
    );

    test('EOF preserves playback and failures stay request-scoped', () async {
      final first = flow.speak('first');
      final second = flow.speak('second');
      await first.synthesisResult;
      await second.synthesisResult;
      expect(first.hasActivePlayback, isTrue);
      expect(connection.writes.length, greaterThan(1));
      expect(connection.writes, everyElement(lessThanOrEqualTo(1024)));
      expect(connection.generation, 1);
      final completed = output.playbackCompletedEvents.first;
      connection.controller.add(
        const AudioPlatformEvent(
          generation: 1,
          state: AudioState.completed,
          position: Duration(seconds: 1),
        ),
      );
      final event = await completed;
      expect(event.requestKey, first.requestKey);
      expect(event.playedDuration, const Duration(seconds: 1));
      await Future<void>.delayed(Duration.zero);
      final failed = output.playbackFailedEvents.first;
      connection.controller.add(
        const AudioPlatformEvent(
          generation: 2,
          state: AudioState.failed,
          error: AudioException('decoder', 'invalid'),
        ),
      );
      expect((await failed).requestKey, second.requestKey);
    });
    test(
      'stopSynthesis releases a paused native write without resuming',
      () async {
        connection.gate = Completer<void>();
        final request = flow.speak('cancel');
        await connection.started.future;
        await request.pausePlayback();
        await request.stopSynthesis();
        expect(await request.synthesisResult, isA<TtsSynthesisStoppedResult>());
        expect(request.hasActivePlayback, isFalse);
        connection.gate!.complete();
      },
    );
    test(
      'unobserved playback retains metadata without replaying audio bytes',
      () async {
        final request = flow.speak('metadata');
        await request.synthesisResult;
        expect(await request.chunks.toList(), isEmpty);
        final event = await request.events.firstWhere(
          (event) => event.type == TtsRequestEventType.requestChunkReceived,
        );
        expect(event.chunk, isNull);
        expect(event.audioByteCount, greaterThan(0));
      },
    );
    test(
      'default admission defers a third request until queued playback stops',
      () async {
        final first = flow.speak('one');
        final second = flow.speak('two');
        final third = flow.speak('three');
        await second.synthesisResult;
        await Future<void>.delayed(Duration.zero);
        expect(third.hasActivePlayback, isFalse);
        await second.stopPlayback();
        expect(await third.synthesisResult, isA<TtsSynthesisCompletedResult>());
        expect(first.hasActivePlayback, isTrue);
        expect(connection.generation, 1);
      },
    );
  });
}
