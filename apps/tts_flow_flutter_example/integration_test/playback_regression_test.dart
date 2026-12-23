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

  playbackTest(
    'prefetched PCM requests finish in order with independent clocks',
    () async {
      final fixture = await _load('mimo');
      final probe = _PlaybackProbe(ProviderPlaybackFixtureEngine(fixture));
      addTearDown(probe.dispose);
      await probe.flow.init();
      final first = probe.speak();
      final next = probe.speak();
      await probe.waitForCompletion(next);
      final completions = probe.events.where(
        (event) => event.type == TtsRequestEventType.requestPlaybackCompleted,
      );
      expect(completions.map((event) => event.requestKey), [
        first.requestKey,
        next.requestKey,
      ]);
      final byteCount = fixture.chunks.fold<int>(
        0,
        (sum, chunk) => sum + chunk.bytes.length,
      );
      for (final event in completions) {
        expect(
          event.playedDuration?.inMilliseconds,
          closeTo(byteCount / 48, 2),
        );
      }
    },
  );

  playbackTest(
    'session pause, resume and stop cover prefetch and allow restart',
    () async {
      final fixture = await _load('mimo_mp3');
      final probe = _PlaybackProbe(ProviderPlaybackFixtureEngine(fixture));
      addTearDown(probe.dispose);
      await probe.flow.init();
      final first = probe.speak();
      final next = probe.speak();
      final queued = probe.speak();
      await next.synthesisResult;
      await probe.waitForProgress();
      expect(first.hasActivePlayback && next.hasActivePlayback, isTrue);
      await probe.flow.pauseSession();
      final pausedAt = await probe.waitForPausedPosition();
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(
        (probe.position - pausedAt).abs().inMilliseconds,
        lessThanOrEqualTo(80),
      );
      await probe.flow.resumeSession();
      await _until(
        () => probe.position > pausedAt + const Duration(milliseconds: 100),
        'session resumes the current request',
      );
      await probe.flow.stopSession();
      expect(first.hasActivePlayback || next.hasActivePlayback, isFalse);
      expect(await queued.synthesisResult, isA<TtsSynthesisStoppedResult>());
      await probe.waitForCompletion(probe.speak());
      for (final request in [first, next]) {
        expect(
          probe.eventsOf(request, TtsRequestEventType.requestPlaybackStopped),
          hasLength(1),
        );
        expect(
          probe.eventsOf(request, TtsRequestEventType.requestPlaybackCompleted),
          isEmpty,
        );
      }
      expect(probe.failures, isEmpty);
    },
  );

  playbackTest(
    'nested session stop preserves MP3 copies and restarts',
    () async {
      final fixture = await _load('mimo_mp3');
      final probe = _PlaybackProbe(
        ProviderPlaybackFixtureEngine(fixture),
        wrap: _withCopy,
      );
      addTearDown(probe.dispose);
      await probe.flow.init();
      final first = probe.speak();
      final next = probe.speak();
      await next.synthesisResult;
      await probe.waitForProgress();
      expect(first.hasActivePlayback && next.hasActivePlayback, isTrue);
      await probe.flow.pauseSession();
      final pausedAt = await probe.waitForPausedPosition();
      await probe.flow.resumeSession();
      await _until(
        () => probe.position > pausedAt + const Duration(milliseconds: 100),
        'nested speaker resumes before session stop',
      );
      await probe.flow.stopSession();
      final restarted = probe.speak();
      await probe.waitForCompletion(restarted);
      for (final request in [first, next, restarted]) {
        final result =
            await request.synthesisResult as TtsSynthesisCompletedResult;
        final artifact = result.artifact as MulticastAudioArtifact;
        final copy = artifact.artifacts['copy'] as InMemoryAudioArtifact;
        expect(
          copy.audioBytes,
          orderedEquals(fixture.chunks.expand((chunk) => chunk.bytes)),
        );
        expect(artifact.outputErrors, isEmpty);
        if (request != restarted) {
          expect(
            probe.eventsOf(request, TtsRequestEventType.requestPlaybackStopped),
            hasLength(1),
          );
        }
      }
      expect(probe.failures, isEmpty);
    },
  );

  for (final skipCurrent in [true, false]) {
    playbackTest(
      'nested skip ${skipCurrent ? 'current' : 'prefetched'} MP3 preserves neighbor',
      () async {
        final fixture = await _load('mimo_mp3');
        final probe = _PlaybackProbe(
          ProviderPlaybackFixtureEngine(fixture),
          wrap: _withCopy,
        );
        addTearDown(probe.dispose);
        await probe.flow.init();
        final first = probe.speak();
        final next = probe.speak();
        await next.synthesisResult;
        await probe.waitForProgress();
        final skipped = skipCurrent ? first : next;
        final kept = skipCurrent ? next : first;
        expect(skipped.hasActivePlayback && kept.hasActivePlayback, isTrue);
        await skipped.stopPlayback();
        expect(skipped.hasActivePlayback, isFalse);
        expect(kept.hasActivePlayback, isTrue);
        final following = probe.speak();
        await probe.waitForCompletion(following);
        final completed = probe.events.where(
          (e) => e.type == TtsRequestEventType.requestPlaybackCompleted,
        );
        expect(completed.map((e) => e.requestKey), [
          kept.requestKey,
          following.requestKey,
        ]);
        expect(
          completed.first.playedDuration?.inMilliseconds,
          inInclusiveRange(2600, 3000),
        );
        expect(completed.first.playedDuration, completed.last.playedDuration);
        expect(
          probe.events
              .where(
                (e) => e.type == TtsRequestEventType.requestPlaybackStopped,
              )
              .map((e) => e.requestKey),
          [skipped.requestKey],
        );
      },
    );
  }

  for (final provider in ['mimo_mp3', 'derived_aac', 'derived_opus']) {
    playbackTest(
      'prefetched $provider keeps a clock per encoded request',
      () async {
        final fixture = await _load(provider);
        final probe = _PlaybackProbe(ProviderPlaybackFixtureEngine(fixture));
        addTearDown(probe.dispose);
        await probe.flow.init();
        final first = probe.speak();
        final next = probe.speak();
        await probe.waitForCompletion(next);
        final completed = probe.events.where(
          (event) => event.type == TtsRequestEventType.requestPlaybackCompleted,
        );
        expect(completed.map((event) => event.requestKey), [
          first.requestKey,
          next.requestKey,
        ]);
        expect(
          completed.first.playedDuration?.inMilliseconds,
          inInclusiveRange(2600, 3000),
        );
        expect(completed.last.playedDuration, completed.first.playedDuration);
      },
    );
  }

  for (final provider in ['mimo', 'mimo_mp3']) {
    playbackTest('$provider native pause resumes finalized audio', () async {
      final fixture = await _load(provider);
      final probe = _PlaybackProbe(ProviderPlaybackFixtureEngine(fixture));
      addTearDown(probe.dispose);
      await probe.flow.init();
      final request = probe.speak();
      await request.chunks.drain<void>();
      await probe.waitForProgress();

      await request.pausePlayback();
      expect(probe.playing, isFalse);
      // pause 返回前只保证本地 playing 更新；原生位置校正可能稍后送达。
      // 有界等待位置稳定后，再独立观察暂停保持，不放宽漂移阈值。
      final pausedAt = await probe.waitForPausedPosition();
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(
        (probe.position - pausedAt).abs().inMilliseconds,
        lessThanOrEqualTo(80),
      );
      expect(
        probe.eventsOf(request, TtsRequestEventType.requestPlaybackCompleted),
        isEmpty,
      );
      expect(request.hasActivePlayback, isTrue);

      await request.resumePlayback();
      await _until(
        () => probe.position > pausedAt + const Duration(milliseconds: 100),
        'playback advances after resume',
      );
      await probe.waitForCompletion(request);
      expect(
        probe.eventsOf(request, TtsRequestEventType.requestPlaybackPaused),
        hasLength(1),
      );
      expect(
        probe.eventsOf(request, TtsRequestEventType.requestPlaybackResumed),
        hasLength(1),
      );
      expect(probe.failures, isEmpty);
      probe.report(request, '$provider-pause-resume');
    }, timeout: const Timeout(Duration(seconds: 30)));

    playbackTest(
      '$provider native stop followed immediately by next request',
      () async {
        final fixture = await _load(provider);
        final probe = _PlaybackProbe(ProviderPlaybackFixtureEngine(fixture));
        addTearDown(probe.dispose);
        await probe.flow.init();
        final first = probe.speak();
        await first.chunks.drain<void>();
        await probe.waitForProgress();
        await first.stopPlayback();
        expect(first.hasActivePlayback, isFalse);
        // 故意重用 utteranceId，验证事件按具体 requestKey 隔离。
        final next = probe.speak();
        await next.chunks.drain<void>();
        await probe.waitForCompletion(next);
        await _until(
          () => probe.backend.currentSnapshot == null,
          'completed sources are removed',
        );
        expect(first.requestKey, isNot(next.requestKey));
        expect(
          probe.eventsOf(first, TtsRequestEventType.requestPlaybackStopped),
          hasLength(1),
        );
        expect(
          probe.eventsOf(first, TtsRequestEventType.requestPlaybackCompleted),
          isEmpty,
        );
        expect(probe.failures, isEmpty);
        probe.report(next, '$provider-stop-next');
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );
  }

  playbackTest('long MiMo MP3 stream recover from three supply gaps', () async {
    final fixture = await _load('mimo_mp3', kind: 'long_continuous');
    late _PlaybackProbe probe;
    final engine = _GapGatedEngine(
      fixture,
      beforeChunk: (index) async {
        final gap = [35, 70, 105].indexOf(index);
        if (gap >= 0) {
          await probe.waitForUnderflow(gap);
          await Future<void>.delayed(const Duration(milliseconds: 700));
        }
      },
    );
    probe = _PlaybackProbe(engine);
    addTearDown(probe.dispose);
    await probe.flow.init();
    final request = probe.speak();
    // 交付受播放门控，合成回放本身约 44 秒，不能沿用短样本的 15 秒期限。
    try {
      await request.chunks.drain<void>().timeout(const Duration(seconds: 75));
    } catch (error) {
      fail(
        'Long MP3 ingestion failed: $error; '
        'cause=${error is TtsError ? error.cause : null}; '
        'readCount=${probe.reads.length}, '
        'lastReads=${probe.reads.reversed.take(5).map((e) => e.index).toList()}, '
        'waiting=${probe.waits.map((e) => e.index).toList()}, '
        'position=${probe.position}',
      );
    }
    await probe.waitForCompletion(request);
    expect(probe.failures, isEmpty);
    expect(probe.reads.length, greaterThanOrEqualTo(4));
    expect(probe.waits, hasLength(3));
    for (final index in [0, 1, 2]) {
      final recovery = probe.recoveries.singleWhere((e) => e['gap'] == index);
      expect(recovery['recoveryMs'], greaterThanOrEqualTo(700));
    }
    final completion = probe
        .eventsOf(request, TtsRequestEventType.requestPlaybackCompleted)
        .single;
    // 不同原生解码器对编码器裁剪元数据的解释不同；不将 FFmpeg 时长当成平台定值。
    expect(
      completion.playedDuration?.inMilliseconds,
      inInclusiveRange(30000, 60000),
    );
    probe.report(request, 'mimo-mp3-long-gap-gated');
  }, timeout: const Timeout(Duration(seconds: 100)));
}

Future<ProviderPlaybackFixture> _load(
  String provider, {
  String kind = 'continuous',
}) => ProviderPlaybackFixture.load(
  manifestAsset: 'assets/fixtures/$provider/$kind/manifest.json',
);

Future<void> _until(bool Function() condition, String description) async {
  final clock = Stopwatch()..start();
  while (!condition()) {
    if (clock.elapsed > const Duration(seconds: 15)) {
      throw TimeoutException(description);
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

typedef _SourceMoment = ({String requestKey, int index, Duration at});

/// 只观测测试调用和平台事件；平台读取、位置回调都不等同于实际出声。
TtsOutput _withCopy(StreamAudioOutput speaker) => PrioritizedOutput(
  primary: MulticastOutput(
    outputs: [
      speaker,
      PrioritizedOutput(primary: MemoryOutput(), outputId: 'copy'),
    ],
  ),
);

final class _PlaybackProbe {
  _PlaybackProbe(
    TtsEngine engine, {
    TtsOutput Function(StreamAudioOutput)? wrap,
  }) {
    flow = TtsFlow(
      engine: engine,
      defaultOutput: wrap?.call(backend) ?? backend,
    );
    _subscriptions.add(
      flow.requestEvents.listen((event) {
        events.add(event);
        if (event.audioByteCount != null) {
          firstChunk.putIfAbsent(event.requestKey, () => clock.elapsed);
          latestChunk[event.requestKey] = clock.elapsed;
        }
      }),
    );
    var playing = false;
    _subscriptions.add(
      backend.playbackStates.listen((event) {
        final state = event.snapshot.state.name;
        final key = event.requestKey;
        if (state == 'playing' || state == 'draining') {
          if (!playing) {
            reads.add((
              requestKey: key,
              index: reads.length,
              at: clock.elapsed,
            ));
            if (waits.isNotEmpty && waits.last.requestKey == key) {
              recoveries.add({
                'requestKey': key,
                'gap': waits.last.index,
                'recoveryMs': (clock.elapsed - waits.last.at).inMilliseconds,
              });
            }
          }
          playing = true;
        } else {
          if (state == 'buffering' && playing) {
            waits.add((
              requestKey: key,
              index: waits.length,
              at: clock.elapsed,
            ));
          }
          playing = false;
        }
      }),
    );
  }
  Duration get position => backend.currentSnapshot?.position ?? Duration.zero;
  bool get playing =>
      ['playing', 'draining'].contains(backend.currentSnapshot?.state.name);
  final backend = StreamAudioOutput();
  late final TtsFlow flow;
  final clock = Stopwatch()..start();
  final events = <TtsRequestEvent>[];
  final reads = <_SourceMoment>[];
  final waits = <_SourceMoment>[];
  final recoveries = <Map<String, Object>>[];
  final requested = <String, Duration>{};
  final firstChunk = <String, Duration>{};
  final latestChunk = <String, Duration>{};
  final _subscriptions = <StreamSubscription<Object?>>[];

  Iterable<TtsRequestEvent> get failures => events.where(
    (e) =>
        e.type == TtsRequestEventType.requestPlaybackFailed ||
        e.type == TtsRequestEventType.requestSynthesisFailed,
  );

  Iterable<TtsRequestEvent> eventsOf(
    TtsRequestHandle request,
    TtsRequestEventType type,
  ) =>
      events.where((e) => e.requestKey == request.requestKey && e.type == type);

  TtsRequestHandle speak() {
    final start = clock.elapsed;
    final handle = flow.speak(
      'offline playback regression',
      utteranceId: 'reused-id',
    );
    requested[handle.requestKey] = start;
    return handle;
  }

  Future<void> waitForProgress() => _until(
    () => playing && position > const Duration(milliseconds: 150),
    'native position advances',
  );

  Future<Duration> waitForPausedPosition() async {
    var position = this.position;
    final stable = Stopwatch()..start();
    await _until(() {
      expect(playing, isFalse);
      final current = this.position;
      if (current != position) {
        position = current;
        stable.reset();
      }
      return stable.elapsed >= const Duration(milliseconds: 300);
    }, 'paused native position settles');
    return position;
  }

  Future<void> waitForUnderflow(int index) async {
    // 先前的意外欠载不能抵作本次停供。两段各有 14.28 秒音频，
    // 在慢速模拟器上按位置停滞检测，整次交付仍受 75 秒期限约束。
    expect(waits, hasLength(index));
    final started = clock.elapsed;
    var advanced = started;
    var last = position;
    while (waits.length == index) {
      final snapshot = backend.currentSnapshot;
      final current = snapshot?.position ?? Duration.zero;
      if (current > last) {
        last = current;
        advanced = clock.elapsed;
      }
      if (clock.elapsed - advanced > const Duration(seconds: 5)) {
        throw TimeoutException(
          'underflow $index, state=${snapshot?.state}, '
          'position=$current, buffered=${snapshot?.buffered}',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    debugPrint(
      'MP3 gap=$index drain=${waits[index].at - started} position=$position',
    );
  }

  Future<void> waitForCompletion(TtsRequestHandle request) async {
    await _until(
      () =>
          eventsOf(
            request,
            TtsRequestEventType.requestPlaybackCompleted,
          ).isNotEmpty ||
          failures.isNotEmpty,
      'request reaches playback terminal event',
    );
    expect(failures, isEmpty);
    expect(
      eventsOf(request, TtsRequestEventType.requestPlaybackCompleted),
      hasLength(1),
    );
  }

  void report(TtsRequestHandle request, String name) {
    final firstRead = reads
        .firstWhere((e) => e.requestKey == request.requestKey)
        .at;
    final audio = firstChunk[request.requestKey]!;
    expect(firstRead, greaterThanOrEqualTo(audio));
    // 保留机器可读数据用于设备比较；不把调试模式下的单次观测作为性能 SLA。
    final metrics = <String, Object?>{
      'case': name,
      'platform': defaultTargetPlatform.name,
      'buildMode': kDebugMode
          ? 'debug'
          : (kProfileMode ? 'profile' : 'release'),
      'requestToFirstAudioMs':
          (audio - requested[request.requestKey]!).inMicroseconds / 1000,
      'firstAudioToPlayingMs': (firstRead - audio).inMicroseconds / 1000,
      'playedDurationMs': eventsOf(
        request,
        TtsRequestEventType.requestPlaybackCompleted,
      ).single.playedDuration?.inMilliseconds,
      'playingTransitions': reads
          .where((e) => e.requestKey == request.requestKey)
          .length,
      'recoveries': recoveries
          .where((e) => e['requestKey'] == request.requestKey)
          .toList(),
    };
    debugPrint('PLAYBACK_METRICS ${jsonEncode(metrics)}');
  }

  Future<void> dispose() async {
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    await flow.dispose();
  }
}

/// 保留服务音频字节，交付时序改由 原生欠载事件门控。
final class _GapGatedEngine with TtsEngineDefaults implements TtsEngine {
  _GapGatedEngine(ProviderPlaybackFixture fixture, {required this.beforeChunk})
    : source = ProviderPlaybackFixtureEngine(fixture);
  final ProviderPlaybackFixtureEngine source;
  final Future<void> Function(int index) beforeChunk;

  @override
  String get engineId => 'gap-gated-${source.engineId}';
  @override
  int get maxInputCharacterCount => source.maxInputCharacterCount;
  @override
  bool get supportsStreaming => true;
  @override
  Set<AudioCapability> get outAudioCapabilities => source.outAudioCapabilities;
  @override
  Future<List<TtsVoice>> getAvailableVoices({String? locale}) =>
      source.getAvailableVoices(locale: locale);
  @override
  Future<TtsVoice> getDefaultVoice() => source.getDefaultVoice();
  @override
  Future<TtsVoice> getDefaultVoiceForLocale(String locale) =>
      source.getDefaultVoiceForLocale(locale);
  @override
  Future<void> init() => source.init();
  @override
  Future<void> dispose() => source.dispose();

  @override
  Stream<TtsChunk> synthesize(
    TtsRequest request,
    SynthesisControl control,
    TtsAudioSpec resolvedFormat,
  ) async* {
    await for (final chunk in source.synthesize(
      request,
      control,
      resolvedFormat,
    )) {
      await beforeChunk(chunk.sequenceNumber);
      if (control.isCanceled) return;
      yield chunk;
    }
  }
}
