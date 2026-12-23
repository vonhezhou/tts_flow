import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio_linux/stream_audio_linux.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter/tts_flow_flutter.dart';

import 'mixed_playback.dart';

Future<String> _pactl(List<String> args) async {
  final result = await Process.run('pactl', args);
  expect(result.exitCode, 0, reason: result.stderr.toString());
  return result.stdout.toString().trim();
}

Future<void> _moveActiveStream() async {
  final inputs = await _pactl(['list', 'short', 'sink-inputs']);
  final id = inputs.split('\n').single.split('\t').first;
  await _pactl(['move-sink-input', id, 'replacement']);
}

Map<String, int> _sampleVm(Pointer<Uint64> Function() read) {
  final values = read();
  if (values == nullptr) throw StateError('TASK_VM_INFO failed');
  return {
    'footprint': values[0],
    'resident': values[1],
    'internal': values[2],
    'external': values[3],
    'compressed': values[4],
    'reusable': values[5],
    'compressedLifetime': values[6],
  };
}

// 首个请求停在 OggS 后，下一请求从独立文件的第一个字节开始。
final class _HeldOgg implements FileContentProvider {
  new(this.successor);
  final Uint8List successor;
  final first = StreamController<Uint8List>();
  int reads = 0;

  @override
  TtsAudioSpec get audioSpec => const TtsAudioSpec.opus();
  @override
  Set<AudioCapability> get supportedCapabilities => const {OpusCapability()};
  @override
  Stream<Uint8List> readChunks(int chunkSizeBytes) {
    if (++reads == 1) return first.stream;
    return RawBytesContentProvider(
      bytes: successor,
      audioSpec: audioSpec,
    ).readChunks(chunkSizeBytes);
  }
}

void _prefixRoute(String signals, bool cancel) {
  test(
    'switch output after OggS with queued request (cancel=$cancel)',
    () async {
      const deadline = Duration(seconds: 5);
      final original = StreamAudioPlatform.instance;
      StreamAudioLinux.registerWith();
      addTearDown(() => StreamAudioPlatform.instance = original);
      final files = jsonDecode(await File(signals).readAsString()) as Map;
      final bytes = base64Decode(files['first'] as String);
      final provider = _HeldOgg(base64Decode(files['next'] as String));
      final output = StreamAudioOutput();
      final flow = TtsFlow(
        config: const TtsFlowConfig(
          synthesisAdmissionPolicy: TtsEagerSynthesisAdmissionPolicy(),
        ),
        engine: FileTtsEngine(
          engineId: 'header',
          provider: provider,
          chunkSizeBytes: 997,
        ),
        defaultOutput: output,
      );
      await flow.init();
      addTearDown(flow.dispose);
      final errors = <TtsOutputPlaybackFailedEvent>[];
      final failures = output.playbackFailedEvents.listen(errors.add);
      addTearDown(failures.cancel);
      final done = output.playbackCompletedEvents.take(cancel ? 1 : 2).toList();
      final old = flow.speak('partial');
      final delivered = BytesBuilder();
      final prefix = Completer<void>();
      final chunks = old.chunks.forEach((chunk) {
        if (chunk is TtsAudioChunk) {
          delivered.add(chunk.bytes);
          if (!prefix.isCompleted) prefix.complete();
        }
      });
      final next = flow.speak('independent');
      // FileTtsEngine 预读一块后才交付前一块，第二块必须仍在引擎内。
      provider.first.add(Uint8List.sublistView(bytes, 0, 4));
      provider.first.add(Uint8List.sublistView(bytes, 4, 1001));
      await prefix.future.timeout(deadline);
      expect(delivered.toBytes(), bytes.sublist(0, 4));
      expect(provider.reads, 1);
      Future<Map<String, String>> monitors() async {
        final rows = await _pactl(['list', 'short', 'source-outputs']);
        return {
          for (final line in rows.split('\n'))
            line.split('\t')[0]: line.split('\t')[1],
        };
      }

      final before = await monitors();
      expect(before.length, 2);
      expect(before.values.toSet().length, 2);
      expect(await _pactl(['get-default-sink']), 'old');
      expect(await _pactl(['list', 'short', 'sink-inputs']), isEmpty);
      await _pactl(['set-default-sink', 'sequence']);
      expect(await _pactl(['get-default-sink']), 'sequence');
      expect(await monitors(), before);
      if (cancel) {
        await old.stopSynthesis().timeout(deadline);
        final result = await old.synthesisResult.timeout(
          deadline,
        ) as TtsSynthesisStoppedResult;
        expect(result.reason, TtsSynthesisStopReason.requested);
        expect(provider.first.hasListener, isFalse);
        expect(old.hasActivePlayback, isFalse);
      }
      // 取消组故意在取消确认后发送余下内容，检查迟到字节不会流入后继。
      for (var i = 1001; i < bytes.length; i += 997) {
        provider.first.add(
          Uint8List.sublistView(bytes, i, (i + 997).clamp(0, bytes.length)),
        );
      }
      await provider.first.close().timeout(deadline);
      await chunks.timeout(deadline);
      expect(delivered.toBytes(), cancel ? bytes.sublist(0, 4) : bytes);
      for (final item in [if (!cancel) old, next]) {
        expect(
          await item.synthesisResult.timeout(deadline),
          isA<TtsSynthesisCompletedResult>(),
        );
      }
      final events = await done.timeout(deadline);
      expect(events.map((e) => e.requestKey), [
        if (!cancel) old.requestKey,
        next.requestKey,
      ]);
      expect(
        events.map((e) => e.playedDuration),
        everyElement(const Duration(milliseconds: 384)),
      );
      expect(await monitors(), before);
      expect(provider.reads, 2);
      expect(errors, isEmpty);
    },
  );
}

void _suspendedWave(String signals, bool move) {
  test(
    'recover mixed files after a suspended Ogg route change (move=$move)',
    () async {
      const deadline = Duration(seconds: 5);
      final original = StreamAudioPlatform.instance;
      StreamAudioLinux.registerWith();
      addTearDown(() => StreamAudioPlatform.instance = original);
      final bytes = await File(
        '../../../stream_audio/example/assets/audio/opus_speech_8s.ogg',
      ).readAsBytes();
      final output = StreamAudioOutput(
        buffers: AudioBufferLimits(
          inputCapacityBytes: 8192,
          maxWriteBytes: 997,
          decodedCapacity: const Duration(milliseconds: 120),
        ),
      );
      final flow = TtsFlow(
        engine: MixedFiles(
          jsonDecode(await File(signals).readAsString())
              as Map<String, dynamic>,
          interrupted: bytes,
        ),
        defaultOutput: output,
      );
      await flow.init();
      addTearDown(flow.dispose);
      final progress = output.playbackPositionEvents.first;
      final failed = output.playbackFailedEvents.first;
      flow.preferredFormat = TtsAudioFormat.opus;
      final old = flow.speak('interrupted');
      var delivered = 0;
      final chunks = expectLater(
        old.chunks.forEach((chunk) {
          if (chunk is TtsAudioChunk) delivered += chunk.bytes.length;
        }),
        throwsA(
          isA<TtsError>().having(
            (e) => e.code,
            'code',
            TtsErrorCode.outputWriteFailed,
          ),
        ),
      );
      expect((await progress.timeout(deadline)).requestKey, old.requestKey);
      await old.pausePlayback().timeout(deadline);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final stalled = delivered;
      expect(stalled, inExclusiveRange(0, bytes.length));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(delivered, stalled);
      await _pactl(['suspend-sink', 'old', '1']);
      addTearDown(() => _pactl(['suspend-sink', 'old', '0']));
      await old.resumePlayback().timeout(deadline);
      final sinks = await _pactl(['list', 'short', 'sinks']);
      final oldSink = sinks
          .split('\n')
          .singleWhere((row) => row.split('\t')[1] == 'old');
      expect(oldSink, endsWith('SUSPENDED'));
      final input = (await _pactl(['list', 'short', 'sink-inputs']))
          .split('\n')
          .single
          .split('\t');
      expect(input[1], oldSink.split('\t').first);
      if (move) {
        await _pactl(['move-sink-input', input.first, 'sequence']);
      } else {
        await _pactl(['set-default-sink', 'sequence']);
      }
      final event = await failed.timeout(deadline);
      expect(event.requestKey, old.requestKey);
      expect((event.error.cause! as AudioException).code, 'routeChanged');
      final result = await old.synthesisResult.timeout(
        deadline,
      ) as TtsSynthesisFailedResult;
      expect(result.error.code, TtsErrorCode.outputWriteFailed);
      expect((result.error.cause! as AudioException).code, 'routeChanged');
      await chunks.timeout(deadline);
      expect(await _pactl(['get-default-sink']), move ? 'old' : 'sequence');
      // 单流移动后等旧请求终止，才让新请求使用相同的目标端点。
      if (move) await _pactl(['set-default-sink', 'sequence']);
      final done = output.playbackCompletedEvents.take(3).toList();
      final items = <TtsRequestHandle>[];
      for (final format in [
        TtsAudioFormat.mp3,
        TtsAudioFormat.aac,
        TtsAudioFormat.opus,
      ]) {
        flow.preferredFormat = format;
        items.add(flow.speak(format.name));
      }
      final events = await done.timeout(deadline);
      expect(events.map((e) => e.requestKey), items.map((e) => e.requestKey));
      expect(
        events.map((e) => e.playedDuration),
        everyElement(const Duration(milliseconds: 384)),
      );
      stdout.writeln(
        'suspended Ogg delivered $stalled of ${bytes.length} bytes',
      );
    },
  );
}

// 仅第三段模拟首包延迟，所有 PCM 均由同一引擎生成。
final class _DelayedThird with TtsEngineDefaults implements TtsEngine {
  final _source = SineTtsEngine(engineId: 'local', supportsStreaming: true);
  final clock = Stopwatch();
  final starts = <int>[];
  final int shortMs = int.parse(Platform.environment['FLOW_SHORT_MS'] ?? '0');
  final int delayMs = int.parse(Platform.environment['FLOW_DELAY_MS'] ?? '450');
  final int secondDelayMs = int.parse(
    Platform.environment['FLOW_SECOND_DELAY_MS'] ?? '0',
  );
  int ready = -1;
  int firstAccepted = -1;
  int thirdBytes = 0;
  int peakPending = 0;
  int acknowledged = 0;
  void resetGroup() {
    clock.reset();
    starts.clear();
    ready = firstAccepted = -1;
    thirdBytes = peakPending = acknowledged = 0;
  }

  int get firstMs => shortMs == 0 ? 600 : 240;
  int get followingMs => shortMs == 0 ? 300 : shortMs;

  @override
  String get engineId => _source.engineId;
  @override
  int get maxInputCharacterCount => _source.maxInputCharacterCount;
  @override
  bool get supportsStreaming => true;
  @override
  Set<AudioCapability> get outAudioCapabilities => _source.outAudioCapabilities;
  @override
  Future<List<TtsVoice>> getAvailableVoices({String? locale}) =>
      _source.getAvailableVoices(locale: locale);
  @override
  Future<TtsVoice> getDefaultVoice() => _source.getDefaultVoice();
  @override
  Future<TtsVoice> getDefaultVoiceForLocale(String locale) =>
      _source.getDefaultVoiceForLocale(locale);
  @override
  Future<void> init() => _source.init();
  @override
  Future<void> dispose() => _source.dispose();

  @override
  Stream<TtsChunk> synthesize(
    TtsRequest request,
    SynthesisControl control,
    TtsAudioSpec resolvedFormat,
  ) async* {
    starts.add(clock.elapsedMilliseconds);
    final third = request.text == 'third';
    if (third) {
      await Future<void>.delayed(Duration(milliseconds: delayMs));
    }
    final source =
        await _source.synthesize(request, control, resolvedFormat).single
            as TtsAudioChunk;
    // 48 kHz 双声道 s16。短请求按 12 ms 切块，同一请求只封口一次。
    final size = (starts.length == 1 ? firstMs : followingMs) * 192;
    final step = shortMs == 0 ? size : 12 * 192;
    for (var offset = 0; offset < size; offset += step) {
      // 仅延迟同一请求的第二块，首块写入时机与请求边界保持不变。
      if (third && offset == step && secondDelayMs > 0) {
        await Future<void>.delayed(Duration(milliseconds: secondDelayMs));
      }
      if (control.isCanceled) return;
      final end = (offset + step).clamp(0, size);
      final bytes = source.bytes.sublist(offset, end);
      if (third) {
        if (offset == 0) ready = clock.elapsedMilliseconds;
        thirdBytes += bytes.length;
        final pending = thirdBytes - acknowledged;
        if (pending > peakPending) peakPending = pending;
      }
      yield TtsAudioChunk(
        requestKey: request.requestKey,
        sequenceNumber: offset ~/ step,
        isLastChunk: end == size,
        timestamp: DateTime.now().toUtc(),
        bytes: bytes,
        audioSpec: resolvedFormat,
      );
    }
  }
}

final class _ShortPcm implements FileContentProvider {
  new({this.firstFrames = 1152});
  final int firstFrames;
  int serial = 0;

  @override
  TtsAudioSpec get audioSpec => const TtsAudioSpec.pcm(
    PcmDescriptor(sampleRateHz: 48000, bitsPerSample: 16, channels: 2),
  );
  @override
  Set<AudioCapability> get supportedCapabilities => {PcmCapability()};

  @override
  Stream<Uint8List> readChunks(int chunkSizeBytes) {
    final frames = ++serial == 1 ? firstFrames : 1152;
    final bytes = ByteData(frames * 4);
    for (var i = 0; i < frames; i++) {
      bytes
        ..setInt16(i * 4, i + 1, Endian.little)
        ..setInt16(i * 4 + 2, serial, Endian.little);
    }
    return RawBytesContentProvider(
      bytes: bytes.buffer.asUint8List(),
      audioSpec: audioSpec,
    ).readChunks(chunkSizeBytes);
  }
}

final class _CountedOgg implements FileContentProvider {
  new(this.bytes);
  final Uint8List bytes;
  int read = 0;
  int accepted = 0;
  int peak = 0;
  final closed = Completer<void>();
  @override
  TtsAudioSpec get audioSpec => const TtsAudioSpec.opus();
  @override
  Set<AudioCapability> get supportedCapabilities => const {OpusCapability()};
  @override
  Stream<Uint8List> readChunks(int chunkSizeBytes) async* {
    try {
      for (var start = 0; start < bytes.length; start += chunkSizeBytes) {
        final end = (start + chunkSizeBytes).clamp(0, bytes.length);
        read = end;
        if (read - accepted > peak) peak = read - accepted;
        yield Uint8List.sublistView(bytes, start, end);
      }
    } finally {
      closed.complete();
    }
  }
}

final class _DistinctPcm implements FileContentProvider {
  new(this.data);
  final Uint8List data;
  int requests = 0;
  @override
  TtsAudioSpec get audioSpec => const TtsAudioSpec.pcm(
    PcmDescriptor(sampleRateHz: 48000, bitsPerSample: 16, channels: 1),
  );
  @override
  Set<AudioCapability> get supportedCapabilities => {PcmCapability()};
  @override
  Stream<Uint8List> readChunks(int chunkSizeBytes) {
    final size = data.length ~/ 3;
    final start = size * requests++;
    return RawBytesContentProvider(
      bytes: Uint8List.sublistView(data, start, start + size),
      audioSpec: audioSpec,
    ).readChunks(chunkSizeBytes);
  }
}

void _mixedBackpressure(String dir, int capacity) {
  test('cancel prefetched Ogg with suspended PCM pair', () async {
    const deadline = Duration(seconds: 5);
    final original = StreamAudioPlatform.instance;
    StreamAudioLinux.registerWith();
    addTearDown(() => StreamAudioPlatform.instance = original);
    final ogg = _CountedOgg(
      await File(
        '../../../stream_audio/example/assets/audio/opus_speech_8s.ogg',
      ).readAsBytes(),
    );
    final pcm = _DistinctPcm(await File('$dir/pcm.raw').readAsBytes());
    final output = StreamAudioOutput(
      prefetchDecoderAfterPcm: true,
      buffers: AudioBufferLimits(
        maxWriteBytes: 997,
        inputCapacityBytes: capacity,
        decodedCapacity: const Duration(milliseconds: 120),
      ),
    );
    final flow = TtsFlow(
      engine: MixedFiles.providers([pcm, ogg]),
      config: const TtsFlowConfig(
        synthesisAdmissionPolicy: TtsBoundedPlaybackBacklogPolicy(
          maxOutstandingPlaybackRequests: 3,
        ),
      ),
      defaultOutput: output,
    );
    await flow.init();
    addTearDown(flow.dispose);
    flow.sampleRateHz = 48000;
    await _pactl(['suspend-sink', 'sequence', '1']);
    addTearDown(() => _pactl(['suspend-sink', 'sequence', '0']));
    final finished = <String>[];
    final events = output.playbackCompletedEvents.listen(
      (e) => finished.add(e.requestKey),
    );
    addTearDown(events.cancel);
    TtsRequestHandle enqueue(TtsAudioFormat format) {
      flow.preferredFormat = format;
      return flow.speak(format.name);
    }

    final first = enqueue(TtsAudioFormat.pcm);
    final second = enqueue(TtsAudioFormat.pcm);
    final third = enqueue(TtsAudioFormat.opus);
    final started = Completer<void>();
    final chunks = third.chunks.forEach((chunk) {
      if (chunk is TtsAudioChunk) {
        ogg.accepted += chunk.bytes.length;
        if (!started.isCompleted) started.complete();
      }
    });
    final fourth = enqueue(TtsAudioFormat.pcm);
    await started.future.timeout(deadline);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final stalled = (ogg.read, ogg.accepted);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect((ogg.read, ogg.accepted), stalled);
    expect(ogg.read, inExclusiveRange(0, ogg.bytes.length));
    expect(ogg.closed.isCompleted, isFalse);
    expect(finished, isEmpty);
    expect(fourth.hasActivePlayback, isFalse);
    expect(pcm.requests, 2);
    await third.stopSynthesis().timeout(deadline);
    await ogg.closed.future.timeout(deadline);
    await chunks.timeout(deadline);
    expect(await third.synthesisResult, isA<TtsSynthesisStoppedResult>());
    expect(output.hasActivePlayback(third.requestKey), isFalse);
    expect(first.hasActivePlayback && second.hasActivePlayback, isTrue);
    final guard = Platform.environment['FLOW_GUARD_MONITOR'] == '1';
    if (guard) await first.pausePlayback().timeout(deadline);
    await _pactl(['suspend-sink', 'sequence', '0']);
    if (guard) {
      // 等监视器在恢复后收到 20 ms 数据再放行首帧，避免监视器漏录起点。
      final monitor = File('$dir/mixed.s16le');
      final target = await monitor.length() + 960 * 4;
      final clock = Stopwatch()..start();
      while (await monitor.length() < target) {
        if (clock.elapsed >= deadline) throw StateError('Monitor stalled');
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      await first.resumePlayback().timeout(deadline);
    }
    final end = await fourth.events.last.timeout(deadline);
    expect(end.type, TtsRequestEventType.requestPlaybackCompleted);
    expect(finished, [first.requestKey, second.requestKey, fourth.requestKey]);
    expect((ogg.read, ogg.accepted), stalled);
    // FileTtsEngine 保留一块预读，另有一块可能仍在等待写入回执。
    expect(ogg.peak, lessThanOrEqualTo(2 * 997));
    await File('$dir/provider.txt')
        .writeAsString('${ogg.read} ${ogg.accepted} ${ogg.peak}');
    // 将上游和输出回执计数交给宿主记录。
    // ignore: avoid_print
    print(
      'MIXED capacity=$capacity read=${ogg.read} '
      'accepted=${ogg.accepted} peak=${ogg.peak}',
    );
  });
}

void _oggRoute(String signals, String target, bool switchRoute, bool shared) {
  final nested = Platform.environment['FLOW_NESTED_ROUTE'] == '1';
  test(
    'Ogg $target switch=$switchRoute shared=$shared nested=$nested',
    () async {
      const deadline = Duration(seconds: 5);
      final original = StreamAudioPlatform.instance;
      StreamAudioLinux.registerWith();
      addTearDown(() => StreamAudioPlatform.instance = original);
      // 首段 1000 ms。暂停时 500 ms 队列尚不能提交首段边界，1200 ms 可接入后继。
      final output = StreamAudioOutput(
        buffers: AudioBufferLimits(
          decodedCapacity: Duration(milliseconds: shared ? 1200 : 500),
        ),
      );
      final files = jsonDecode(
        await File(signals).readAsString(),
      ) as Map<String, dynamic>;
      final memory = MemoryOutput();
      final flow = TtsFlow(
        config: const TtsFlowConfig(
          synthesisAdmissionPolicy: TtsEagerSynthesisAdmissionPolicy(),
        ),
        engine: MixedFiles(
          files,
          interrupted: await File(
            '../../../stream_audio/example/assets/audio/opus_independent_first.ogg',
          ).readAsBytes(),
        ),
        defaultOutput: nested
            ? PrioritizedOutput(
                primary: MulticastOutput(outputs: [memory, output]),
              )
            : output,
      );
      await flow.init();
      addTearDown(flow.dispose);
      flow.preferredFormat = TtsAudioFormat.opus;
      final errors = <TtsOutputPlaybackFailedEvent>[];
      final failures = output.playbackFailedEvents.listen((e) {
        errors.add(e);
        stdout.writeln(
          'Ogg route failed=${e.requestKey} cause=${e.error.cause}',
        );
      });
      addTearDown(failures.cancel);
      final done = output.playbackCompletedEvents.take(shared ? 1 : 2).toList();
      final expected = <TtsRequestHandle>[];
      final active = <TtsRequestHandle>[];
      late TtsRequestHandle next;
      if (switchRoute) {
        final failed = output.playbackFailedEvents
            .take(shared ? 2 : 1)
            .toList();
        final progress = output.playbackPositionEvents.firstWhere(
          (e) => e.position >= const Duration(milliseconds: 40),
        );
        active.add(flow.speak('interrupted'));
        (shared ? active : expected).add(flow.speak('interrupted'));
        next = flow.speak(TtsAudioFormat.opus.name);
        for (final item in [...active, ...expected]) {
          expect(
            await item.synthesisResult.timeout(deadline),
            isA<TtsSynthesisCompletedResult>(),
          );
        }
        expect(
          (await progress.timeout(deadline)).requestKey,
          active.first.requestKey,
        );
        await flow.pauseSession().timeout(deadline);
        expect(next.hasActivePlayback, isFalse);
        expect(await _pactl(['get-default-sink']), isNot(target));
        await _pactl(['set-default-sink', target]);
        await failed.timeout(
          deadline,
          onTimeout: () => throw StateError(
            'Expected ${active.length} route failures, saw ${errors.length}',
          ),
        );
        expect(flow.isSessionPaused, isTrue);
        await flow.resumeSession().timeout(deadline);
      } else {
        if (!shared) expected.add(flow.speak('interrupted'));
        next = flow.speak(TtsAudioFormat.opus.name);
      }
      expected.add(next);
      final events = await done.timeout(deadline);
      expect(
        events.map((e) => e.requestKey),
        expected.map((e) => e.requestKey),
      );
      expect(events.map((e) => e.playedDuration), [
        if (!shared) const Duration(seconds: 1),
        const Duration(milliseconds: 384),
      ]);
      final result = await next.synthesisResult.timeout(deadline);
      expect(result, isA<TtsSynthesisCompletedResult>());
      if (nested) {
        final artifact =
            (result as TtsSynthesisCompletedResult).artifact
                as MulticastAudioArtifact;
        expect(artifact.outputErrors, isEmpty);
        expect(
          artifact.artifacts[output.outputId],
          isA<PlaybackAudioArtifact>(),
        );
        final saved =
            artifact.artifacts[memory.outputId]! as InMemoryAudioArtifact;
        expect(saved.audioBytes, base64Decode(files['OGG'] as String));
      }
      expect(
        errors.map((e) => e.requestKey),
        unorderedEquals(active.map((e) => e.requestKey)),
      );
      for (final failure in errors) {
        expect((failure.error.cause! as AudioException).code, 'routeChanged');
      }
      expect(await _pactl(['get-default-sink']), target);
    },
  );
}

void _threeRoute(bool switchDefault, bool cancel, String? formatDir) {
  test('paused route (default=$switchDefault, cancel=$cancel)', () async {
    const deadline = Duration(seconds: 5);
    final original = StreamAudioPlatform.instance;
    StreamAudioLinux.registerWith();
    addTearDown(() => StreamAudioPlatform.instance = original);
    final output = StreamAudioOutput(prefetchThirdPcm: true);
    final provider = _ShortPcm(firstFrames: 19200);
    final flow = TtsFlow(
      engine: FileTtsEngine(
        engineId: 'route',
        provider: provider,
        chunkSizeBytes: 997,
      ),
      defaultOutput: output,
      config: const TtsFlowConfig(
        synthesisAdmissionPolicy: TtsEagerSynthesisAdmissionPolicy(),
      ),
    );
    await flow.init();
    addTearDown(flow.dispose);
    flow.sampleRateHz = 48000;
    final failureKeys = <Object?>[];
    final subscription = output.playbackFailedEvents.listen(
      (event) => failureKeys.add(event.requestKey),
    );
    addTearDown(subscription.cancel);
    final failures = output.playbackFailedEvents.take(3).toList();
    final progress = output.playbackPositionEvents.firstWhere(
      (e) => e.position >= const Duration(milliseconds: 40),
    );
    final active = [for (var i = 0; i < 3; i++) flow.speak('old')];
    final next = [for (var i = 0; i < 3; i++) flow.speak('next')];
    final done = [for (final item in next) item.events.last];
    for (final item in active) {
      expect(
        await item.synthesisResult.timeout(deadline),
        isA<TtsSynthesisCompletedResult>(),
      );
    }
    expect(
      (await progress.timeout(deadline)).requestKey,
      active.first.requestKey,
    );
    // 第四句已有输入，正在等名额，后续两句仍在合成队列。
    expect(provider.serial, 4);
    expect(next.first.hasActivePlayback, isFalse);
    await flow.pauseSession().timeout(deadline);
    if (formatDir != null) {
      await File('$formatDir/paused').create();
    } else if (switchDefault) {
      await _pactl(['set-default-sink', 'replacement']);
    } else {
      await _moveActiveStream();
    }
    final failed = await failures.timeout(deadline);
    expect(
      failed.map((e) => e.requestKey),
      unorderedEquals(active.map((e) => e.requestKey)),
    );
    for (final event in failed) {
      expect((event.error.cause! as AudioException).code, 'routeChanged');
    }
    expect(flow.isSessionPaused, isTrue);
    expect(provider.serial, 4);
    expect(
      await _pactl(['get-default-sink']),
      switchDefault ? 'replacement' : 'sequence',
    );
    if (formatDir != null) {
      await File('$formatDir/failed').create();
      final ready = File('$formatDir/ready');
      final clock = Stopwatch()..start();
      while (!ready.existsSync()) {
        if (clock.elapsed >= deadline) fail('Monitor did not start');
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(flow.isSessionPaused, isTrue);
    }
    if (cancel) {
      await next.first.stopSynthesis().timeout(deadline);
      expect(
        await next.first.synthesisResult.timeout(deadline),
        isA<TtsSynthesisStoppedResult>(),
      );
      expect(flow.isSessionPaused, isTrue);
      expect(provider.serial, 4);
    }
    await flow.resumeSession().timeout(deadline);
    for (var i = cancel ? 1 : 0; i < next.length; i++) {
      final end = await done[i].timeout(deadline);
      expect(end.type, TtsRequestEventType.requestPlaybackCompleted);
      expect(end.requestKey, next[i].requestKey);
      expect(end.playedDuration, const Duration(milliseconds: 24));
      expect(await next[i].synthesisResult, isA<TtsSynthesisCompletedResult>());
    }
    expect(provider.serial, 6);
    expect(failureKeys, unorderedEquals(active.map((e) => e.requestKey)));
  });
}

void main() {
  final env = Platform.environment;
  // XDG_RUNTIME_DIR 属于图形会话，私有服务的凭据和同步文件在另一目录。
  final runtime = env['PULSE_RUNTIME_PATH'] ?? '';
  final dir = Directory(runtime).parent.path;
  if (!runtime.startsWith('/') ||
      runtime != '$dir/pulse' ||
      env['PULSE_SINK'] != 'sequence' ||
      env['PULSE_SERVER'] != 'unix:$runtime/native' ||
      env['PULSE_COOKIE'] != '$dir/cookie') {
    throw StateError('Run through tool/check_pulse_route.py');
  }
  if (const bool.fromEnvironment('FLOW_MIXED_PRESSURE')) {
    _mixedBackpressure(dir, int.parse(env['FLOW_INPUT_CAPACITY']!));
    return;
  }
  if (const bool.fromEnvironment('FLOW_OGG_ROUTE')) {
    _oggRoute(
      const String.fromEnvironment('FLOW_SIGNALS'),
      env['FLOW_TARGET']!,
      env['FLOW_SWITCH_DEFAULT'] == '1',
      env['FLOW_SHARED'] == '1',
    );
    return;
  }
  if (const bool.fromEnvironment('FLOW_ROUTE_THREE')) {
    _threeRoute(
      env['FLOW_SWITCH_DEFAULT'] == '1',
      env['FLOW_CANCEL_WAITER'] == '1',
      env['FLOW_SAME_FORMAT_CHANGE'] == '1' ? dir : null,
    );
    return;
  }
  if (const bool.fromEnvironment('FLOW_SHORT_SOAK')) {
    test('sustain three short PCM requests', () async {
      final original = StreamAudioPlatform.instance;
      StreamAudioLinux.registerWith();
      addTearDown(() => StreamAudioPlatform.instance = original);
      final flow = TtsFlow(
        engine: FileTtsEngine(
          engineId: 'short',
          provider: _ShortPcm(),
          chunkSizeBytes: 997,
        ),
        defaultOutput: StreamAudioOutput(
          prefetchThirdPcm: env['FLOW_PREFETCH_THIRD_PCM'] != '0',
        ),
        config: const TtsFlowConfig(
          synthesisAdmissionPolicy: TtsBoundedPlaybackBacklogPolicy(
            maxOutstandingPlaybackRequests: 3,
          ),
        ),
      );
      await flow.init();
      addTearDown(flow.dispose);
      flow.sampleRateHz = 48000;
      final clock = Stopwatch()..start();
      Future<void> submit() async {
        final item = flow.speak('short');
        final end = await item.events.last.timeout(const Duration(seconds: 5));
        expect(end.type, TtsRequestEventType.requestPlaybackCompleted);
        expect(end.requestKey, item.requestKey);
        expect(end.playedDuration, const Duration(milliseconds: 24));
        expect(item.hasActivePlayback, isFalse);
        expect(await item.synthesisResult, isA<TtsSynthesisCompletedResult>());
      }

      const count = 2400;
      final pending = List.generate(3, (_) => submit());
      for (var n = 1; n <= count; n++) {
        await pending.removeAt(0);
        if (n <= count - 3) pending.add(submit());
        if (n % 20 == 0) {
          stdout.writeln(
            jsonEncode({
              'completed': n,
              'elapsedMs': clock.elapsedMilliseconds,
              'rssBytes': ProcessInfo.currentRss,
              'maxRssBytes': ProcessInfo.maxRss,
            }),
          );
        }
      }
      await flow.dispose();
      expect(await _pactl(['list', 'short', 'sink-inputs']), isEmpty);
    }, timeout: const Timeout(Duration(minutes: 2)));
    return;
  }
  const limit = int.fromEnvironment('PULSE_LOOKAHEAD');
  if (limit != 0) {
    test('delayed third request with admission limit $limit', () async {
      final original = StreamAudioPlatform.instance;
      StreamAudioLinux.registerWith();
      addTearDown(() => StreamAudioPlatform.instance = original);
      final output = StreamAudioOutput(
        prefetchThirdPcm: env['FLOW_PREFETCH_THIRD_PCM'] == '1',
      );
      final engine = _DelayedThird();
      final flow = TtsFlow(
        engine: engine,
        defaultOutput: output,
        config: TtsFlowConfig(
          synthesisAdmissionPolicy: TtsBoundedPlaybackBacklogPolicy(
            maxOutstandingPlaybackRequests: limit,
          ),
        ),
      );
      addTearDown(flow.dispose);
      await flow.init();
      flow.sampleRateHz = 48000;
      final groups = int.parse(env['FLOW_GROUPS'] ?? '1');
      expect(groups, greaterThan(0));
      late final Uint8List firstReference;
      for (var group = 0; group < groups; group++) {
        engine.resetGroup();
        final ends = <int>[];
        final done = output.playbackCompletedEvents.take(3).map((event) {
          ends.add(engine.clock.elapsedMilliseconds);
          return event.requestKey;
        }).toList();
        engine.clock.start();
        final items = [
          for (final text in ['first sentence', 'second', 'third'])
            flow.speak(text),
        ];
        // 公开 chunks 在 writeChunk 返回后发布，统计引擎交出但尚未收到回执的载荷。
        final chunks = [
          for (final item in items)
            item.chunks.map((chunk) {
              if (item == items.last && chunk is TtsAudioChunk) {
                if (engine.acknowledged == 0) {
                  engine.firstAccepted = engine.clock.elapsedMilliseconds;
                }
                engine.acknowledged += chunk.bytes.length;
              }
              return chunk;
            }).toList(),
        ];
        final reference = BytesBuilder();
        for (final stream in chunks) {
          for (final chunk in (await stream).whereType<TtsAudioChunk>()) {
            reference.add(chunk.bytes);
          }
        }
        expect(
          await done.timeout(const Duration(seconds: 6)),
          items.map((item) => item.requestKey),
        );
        expect(engine.starts, hasLength(3));
        expect(
          engine.ready,
          greaterThanOrEqualTo(engine.starts.last + engine.delayMs - 1),
        );
        expect(
          reference.length,
          (engine.firstMs + 2 * engine.followingMs) * 192,
        );
        expect(engine.acknowledged, engine.followingMs * 192);
        expect(engine.thirdBytes, engine.acknowledged);
        if (group == 0) {
          firstReference = reference.takeBytes();
        } else {
          expect(reference.takeBytes(), firstReference);
        }
        // 将引擎时间和播放终态输出到宿主回采日志。
        // ignore: avoid_print
        print(
          'LOOKAHEAD limit=$limit startsMs=${engine.starts} '
          'thirdReadyMs=${engine.ready} '
          'firstAcceptedMs=${engine.firstAccepted} '
          'peakPendingBytes=${engine.peakPending} endsMs=$ends group=$group '
          'prefetchThirdPcm=${output.prefetchThirdPcm}',
        );
      }
      await File('$dir/reference.raw').writeAsBytes(firstReference);
    });
    return;
  }
  if (const bool.fromEnvironment('PULSE_SUSPENDED_WAVE')) {
    _suspendedWave(
      const String.fromEnvironment('FLOW_SIGNALS'),
      const bool.fromEnvironment('MOVE_INPUT'),
    );
    return;
  }
  if (const bool.fromEnvironment('PULSE_PREFIX')) {
    _prefixRoute(
      const String.fromEnvironment('FLOW_SIGNALS'),
      const bool.fromEnvironment('CANCEL_PREFIX'),
    );
    return;
  }
  const removeSink = bool.fromEnvironment('PULSE_REMOVE');
  const recover = bool.fromEnvironment('PULSE_RESTART') || removeSink;
  const total = int.fromEnvironment('FLOW_REQUESTS');
  if (total > 0) {
    const signals = String.fromEnvironment('FLOW_SIGNALS');
    const mixed = signals != '';
    const durationMs = mixed ? 384 : 300;
    test(
      'release completed requests during continuous playback',
      () async {
        const probe = String.fromEnvironment('FLOW_VM_LIBRARY');
        final readVm = probe.isEmpty
            ? null
            : DynamicLibrary.open(probe).lookupFunction<
                Pointer<Uint64> Function(),
                Pointer<Uint64> Function()
              >('flow_vm_sample');
        final original = StreamAudioPlatform.instance;
        StreamAudioLinux.registerWith();
        addTearDown(() => StreamAudioPlatform.instance = original);
        final capacity = int.tryParse(env['FLOW_SOAK_CAPACITY_MS'] ?? '');
        final waterMs = int.tryParse(env['FLOW_SOAK_WATERMARK_MS'] ?? '');
        final limit = capacity == null
            ? null
            : Duration(milliseconds: capacity);
        final watermark = Duration(milliseconds: waterMs ?? capacity ?? 0);
        final flow = TtsFlow(
          engine: mixed
              ? MixedFiles(
                  jsonDecode(await File(signals).readAsString())
                      as Map<String, dynamic>,
                )
              : SineTtsEngine(
                  engineId: 'soak',
                  supportsStreaming: true,
                  chunkCount: 13,
                ),
          defaultOutput: StreamAudioOutput(
            buffers: limit == null
                ? null
                : AudioBufferLimits(
                    decodedCapacity: limit,
                    startupWatermark: watermark,
                    resumeWatermark: watermark,
                  ),
          ),
        );
        await flow.init();
        addTearDown(flow.dispose);
        final formatOffset = int.parse(env['FLOW_MIXED_OFFSET'] ?? '0');
        final samples = mixed && env['TTS_FLOW_NATIVE_TRACE'] == '1'
            ? <int>[]
            : null;
        // 对照组只延后序列化和输出，RSS 与播放进度仍在同一时刻采样。
        final deferred = samples != null && env['FLOW_DEFER_LOG'] == '1'
            ? <Map<String, Object?>>[]
            : null;
        final startedUs = waterMs == null && env['FLOW_DEFAULT_TIMING'] != '1'
            ? null
            : DateTime.now().microsecondsSinceEpoch;
        // 记录终态检查（含等待合成结果）和同步追加请求，两者均在应用线程。
        final completionTimes = samples == null ? null : <int>[];
        await playRequests(
          flow,
          total: total,
          mixed: mixed,
          formatOffset: formatOffset,
          completionTimes: completionTimes,
          sample: (count, elapsedMs) {
            samples?.add(DateTime.now().microsecondsSinceEpoch);
            final event = <String, Object?>{
              if (deferred != null) 'deferred': true,
              'completed': count,
              'pid': pid,
              'elapsedMs': elapsedMs,
              'rssBytes': ProcessInfo.currentRss,
              if (mixed) 'mixed': true,
              if (formatOffset != 0) 'formatOffset': formatOffset,
              'capacityMs': ?capacity,
              'watermarkMs': ?waterMs,
              'startedUs': ?startedUs,
              if (readVm != null) 'vmBytes': _sampleVm(readVm),
            };
            if (deferred == null) {
              stdout.writeln(jsonEncode(event));
            } else {
              deferred.add(event);
            }
            samples?.add(DateTime.now().microsecondsSinceEpoch);
          },
        );
        await flow.dispose();
        if (deferred != null) {
          for (final event in deferred) {
            stdout.writeln(jsonEncode(event));
          }
        }
        if (samples != null) {
          final dir = env['TTS_FLOW_SOAK_RESULTS']!;
          await File('$dir/samples.json').writeAsString(jsonEncode(samples));
          await File('$dir/completions.json')
              .writeAsString(jsonEncode(completionTimes));
        }
        expect(await _pactl(['list', 'short', 'sink-inputs']), isEmpty);
      },
      timeout: const Timeout(
        Duration(milliseconds: total * durationMs + 60000),
      ),
    );
    return;
  }
  if (const bool.fromEnvironment('PULSE_WAVE') || recover) {
    const mono = bool.fromEnvironment('PULSE_MONO');
    const route = removeSink
        ? 'after replacing the only output'
        : recover
        ? 'after private service restart'
        : mono
        ? 'after switching to mono'
        : 'on stereo';
    test(
      'TtsFlow preserves split frames across three requests $route',
      () async {
        final original = StreamAudioPlatform.instance;
        StreamAudioLinux.registerWith();
        addTearDown(() => StreamAudioPlatform.instance = original);
        final output = StreamAudioOutput(
          buffers: recover ? _smallBuffers() : null,
        );
        final flow = TtsFlow(
          engine: SineTtsEngine(
            engineId: 'fixture',
            supportsStreaming: true,
            chunkCount: 13,
          ),
          defaultOutput: output,
        );
        await flow.init();
        addTearDown(flow.dispose);
        flow.sampleRateHz = 48000;
        if (recover) {
          const reason = removeSink ? 'routeChanged' : 'mediaServicesReset';
          const deadline = Duration(seconds: 5);
          final progress = output.playbackPositionEvents.first;
          final failed = output.playbackFailedEvents.first;
          final old = flow.speak(
            'one two three four five six seven eight nine ten',
          );
          var finished = false;
          final result = old.synthesisResult.whenComplete(
            () => finished = true,
          );
          expect((await progress.timeout(deadline)).requestKey, old.requestKey);
          await old.pausePlayback().timeout(deadline);
          expect(finished, isFalse);
          await File('$dir/paused').create();
          final interrupted =
              await result.timeout(deadline) as TtsSynthesisFailedResult;
          expect(interrupted.error.code, TtsErrorCode.outputWriteFailed);
          expect((interrupted.error.cause! as AudioException).code, reason);
          final event = await failed.timeout(deadline);
          expect(event.requestKey, old.requestKey);
          expect((event.error.cause! as AudioException).code, reason);
          final offline = flow.speak('offline');
          final rejected = await offline.synthesisResult.timeout(
            deadline,
          ) as TtsSynthesisFailedResult;
          expect(rejected.error.code, TtsErrorCode.outputWriteFailed);
          expect(
            (rejected.error.cause! as AudioException).code,
            'nativeFailure',
          );
          await File('$dir/offline').create();
          final ready = File('$dir/ready');
          final clock = Stopwatch()..start();
          while (!ready.existsSync()) {
            if (clock.elapsed >= deadline) fail('Output did not recover');
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        }
        if (mono) {
          const deadline = Duration(seconds: 5);
          final progress = output.playbackPositionEvents.first;
          final failed = output.playbackFailedEvents.first;
          final old = flow.speak('old audio before switching');
          expect((await progress.timeout(deadline)).requestKey, old.requestKey);
          await old.pausePlayback().timeout(deadline);
          await _pactl(['set-default-sink', 'mono']);
          final event = await failed.timeout(deadline);
          expect(event.requestKey, old.requestKey);
          expect((event.error.cause! as AudioException).code, 'routeChanged');
          expect(await _pactl(['get-default-sink']), 'mono');
        }
        final done = output.playbackCompletedEvents.take(3).toList();
        final items = [
          for (final text in ['one', 'two words', 'three']) flow.speak(text),
        ];
        final chunks = [for (final item in items) item.chunks.toList()];
        final reference = BytesBuilder();
        var partial = 0;
        for (var i = 0; i < items.length; i++) {
          final audio = (await chunks[i]).whereType<TtsAudioChunk>();
          expect(audio, hasLength(13));
          for (final chunk in audio) {
            expect(chunk.audioSpec.requirePcm.sampleRateHz, 48000);
            expect(chunk.audioSpec.requirePcm.channels, 2);
            if (chunk.bytes.length % 4 != 0) partial++;
            reference.add(chunk.bytes);
          }
        }
        expect(partial, greaterThan(0));
        final events = await done.timeout(const Duration(seconds: 6));
        expect(
          events.map((e) => e.requestKey),
          items.map((item) => item.requestKey),
        );
        expect(events.map((e) => e.playedDuration?.inMilliseconds), [
          300,
          600,
          300,
        ]);
        expect(reference.length, 57600 * 4);
        await File('$dir/reference.raw').writeAsBytes(reference.takeBytes());
      },
    );
    return;
  }
  test('disposal releases the paused sink before observers resume', () async {
    const deadline = Duration(seconds: 5);
    final original = StreamAudioPlatform.instance;
    StreamAudioLinux.registerWith();
    addTearDown(() => StreamAudioPlatform.instance = original);
    final output = StreamAudioOutput(buffers: _smallBuffers());
    final flow = TtsFlow(
      engine: SineTtsEngine(engineId: 'fixture', supportsStreaming: true),
      defaultOutput: output,
    );
    await flow.init();
    addTearDown(flow.dispose);
    flow.sampleRateHz = 48000;
    final observer = output.playbackStates.listen((_) {})..pause();
    addTearDown(observer.cancel);
    final closed = observer.asFuture<void>();
    final progress = output.playbackPositionEvents.first;
    final request = flow.speak(
      'one two three four five six seven eight nine ten',
    );
    expect((await progress.timeout(deadline)).requestKey, request.requestKey);
    await request.pausePlayback().timeout(deadline);
    expect(await _pactl(['list', 'short', 'sink-inputs']), isNotEmpty);
    await flow.dispose().timeout(deadline);
    expect(await request.synthesisResult, isA<TtsSynthesisStoppedResult>());
    expect(await _pactl(['list', 'short', 'sink-inputs']), isEmpty);
    observer.resume();
    await closed.timeout(deadline);
  });
  for (final (action, suspend, move) in const [
    ('moving a paused stream', false, true),
    ('suspending the sink', true, false),
    ('moving a stream while its sink is suspended', true, true),
  ]) {
    const deadline = Duration(seconds: 5);
    // 无进度保护在十秒触发。路由通知仍须在五秒内解除背压。
    final failureDeadline = move ? deadline : const Duration(seconds: 13);
    final reason = move ? 'routeChanged' : 'outputStalled';
    Future<void> interrupt(TtsRequestHandle request) async {
      if (suspend) {
        await _pactl(['suspend-sink', 'sequence', '1']);
        addTearDown(() => _pactl(['suspend-sink', 'sequence', '0']));
        await request.resumePlayback().timeout(deadline);
        final sinks = await _pactl(['list', 'short', 'sinks']);
        expect(
          sinks
              .split('\n')
              .singleWhere((row) => row.split('\t')[1] == 'sequence'),
          endsWith('SUSPENDED'),
        );
      }
      if (move) await _moveActiveStream();
    }

    test('$action releases a backpressured writer', () async {
      final original = StreamAudioPlatform.instance;
      StreamAudioLinux.registerWith();
      addTearDown(() => StreamAudioPlatform.instance = original);
      final output = StreamAudioOutput(buffers: _smallBuffers());
      final flow = TtsFlow(
        engine: SineTtsEngine(engineId: 'fixture', supportsStreaming: true),
        defaultOutput: output,
      );
      await flow.init();
      addTearDown(flow.dispose);
      flow.sampleRateHz = 48000;
      final progress = output.playbackPositionEvents.first;
      final failure = output.playbackFailedEvents.first;
      final terminal = output.playbackStates.firstWhere(
        (event) => event.snapshot.state == AudioState.failed,
      );
      // 一次交付三秒 PCM，容量仅 140 ms，暂停时写入者仍在等待归还。
      final first = flow.speak(
        'one two three four five six seven eight nine ten',
      );
      var finished = false;
      final result = first.synthesisResult.then((value) {
        finished = true;
        return value;
      });
      expect((await progress.timeout(deadline)).requestKey, first.requestKey);
      await output.pausePlayback(first.requestKey).timeout(deadline);
      final paused = output.currentSnapshot!;
      expect(paused.position, greaterThan(Duration.zero));
      expect(paused.buffered, greaterThan(Duration.zero));
      expect(finished, isFalse);
      await interrupt(first);
      final synthesis =
          await result.timeout(failureDeadline) as TtsSynthesisFailedResult;
      expect(synthesis.error.code, TtsErrorCode.outputWriteFailed);
      expect((synthesis.error.cause! as AudioException).code, reason);
      final failed = await failure.timeout(deadline);
      expect(failed.requestKey, first.requestKey);
      expect((failed.error.cause! as AudioException).code, reason);
      final state = await terminal.timeout(deadline);
      expect(state.requestKey, first.requestKey);
      expect(state.snapshot.position, greaterThanOrEqualTo(paused.position));
      expect(state.snapshot.buffered, Duration.zero);
      if (suspend) await _pactl(['suspend-sink', 'sequence', '0']);
      final done = output.playbackCompletedEvents.first;
      final next = flow.speak('next');
      expect(
        await next.synthesisResult.timeout(deadline),
        isA<TtsSynthesisCompletedResult>(),
      );
      final played = await done.timeout(deadline);
      expect(played.requestKey, next.requestKey);
      expect(played.playedDuration, const Duration(milliseconds: 300));
    });
    test('$action releases blocked Ogg input for the next request', () async {
      final original = StreamAudioPlatform.instance;
      StreamAudioLinux.registerWith();
      addTearDown(() => StreamAudioPlatform.instance = original);
      final bytes = await File(
        '../../../stream_audio/example/assets/audio/opus_speech_8s.ogg',
      ).readAsBytes();
      final output = StreamAudioOutput(
        buffers: AudioBufferLimits(
          maxWriteBytes: 997,
          inputCapacityBytes: 8192,
          decodedCapacity: const Duration(milliseconds: 120),
        ),
      );
      final flow = TtsFlow(
        config: const TtsFlowConfig(
          queueFailurePolicy: TtsQueueFailurePolicy.continueOnError,
        ),
        engine: FileTtsEngine(
          engineId: 'ogg',
          chunkSizeBytes: 997,
          provider: RawBytesContentProvider(
            bytes: bytes,
            audioSpec: const TtsAudioSpec.opus(),
          ),
        ),
        defaultOutput: output,
      );
      await flow.init();
      addTearDown(flow.dispose);
      final progress = output.playbackPositionEvents.first;
      final failure = output.playbackFailedEvents.first;
      final done = output.playbackCompletedEvents.first;
      final old = flow.speak('interrupted');
      var delivered = 0;
      final chunks = expectLater(
        old.chunks.forEach((chunk) {
          if (chunk is TtsAudioChunk) delivered += chunk.bytes.length;
        }),
        throwsA(
          isA<TtsError>().having(
            (error) => error.code,
            'code',
            TtsErrorCode.outputWriteFailed,
          ),
        ),
      );
      final next = flow.speak('independent');
      expect((await progress.timeout(deadline)).requestKey, old.requestKey);
      await old.pausePlayback().timeout(deadline);
      // 只暂停设备。连续两个观察窗内仍有未交付的数据，避免把 EOF 当成背压。
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final stalled = delivered;
      expect(stalled, inExclusiveRange(0, bytes.length));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(delivered, stalled);
      await interrupt(old);
      final event = await failure.timeout(failureDeadline);
      if (suspend) await _pactl(['suspend-sink', 'sequence', '0']);
      expect(event.requestKey, old.requestKey);
      expect((event.error.cause! as AudioException).code, reason);
      final result = await old.synthesisResult.timeout(
        deadline,
      ) as TtsSynthesisFailedResult;
      expect(result.error.code, TtsErrorCode.outputWriteFailed);
      expect((result.error.cause! as AudioException).code, reason);
      await chunks;
      stdout.writeln(
        '$reason: Ogg input stalled after $stalled of ${bytes.length} bytes',
      );
      const playback = Duration(seconds: 13);
      expect(
        await next.synthesisResult.timeout(playback),
        isA<TtsSynthesisCompletedResult>(),
      );
      final played = await done.timeout(deadline);
      expect(played.requestKey, next.requestKey);
      expect(played.playedDuration, const Duration(seconds: 8));
      expect(delivered, stalled);
    });
  }
  for (final slots in [2, 3]) {
    test(
      'TtsFlow isolates $slots failed requests after PulseAudio moves',
      () async {
        const deadline = Duration(seconds: 5);
        final original = StreamAudioPlatform.instance;
        StreamAudioLinux.registerWith();
        addTearDown(() => StreamAudioPlatform.instance = original);
        final output = StreamAudioOutput(prefetchThirdPcm: slots == 3);
        final flow = TtsFlow(
          config: const TtsFlowConfig(
            synthesisAdmissionPolicy: TtsEagerSynthesisAdmissionPolicy(),
          ),
          engine: SineTtsEngine(engineId: 'fixture', supportsStreaming: true),
          defaultOutput: output,
        );
        await flow.init();
        addTearDown(flow.dispose);
        final errors = <TtsOutputPlaybackFailedEvent>[];
        final completed = <String>[];
        final failures = output.playbackFailedEvents.listen(errors.add);
        final successes = output.playbackCompletedEvents.listen(
          (event) => completed.add(event.requestKey),
        );
        addTearDown(failures.cancel);
        addTearDown(successes.cancel);
        final done = output.playbackCompletedEvents.first;
        final started = output.playbackPositionEvents.first;
        final active = [
          flow.speak('one two three four'),
          for (var i = 1; i < slots; i++) flow.speak('queued'),
        ];
        final next = flow.speak('waiting');
        for (final item in active) {
          expect(
            await item.synthesisResult.timeout(deadline),
            isA<TtsSynthesisCompletedResult>(),
          );
        }
        final progress = await started.timeout(deadline);
        expect(progress.requestKey, active.first.requestKey);
        expect(progress.position, lessThan(const Duration(milliseconds: 1200)));
        expect(next.hasActivePlayback, isFalse);
        await _moveActiveStream();
        expect(
          await next.synthesisResult.timeout(deadline),
          isA<TtsSynthesisCompletedResult>(),
        );
        final played = await done.timeout(deadline);
        expect(played.requestKey, next.requestKey);
        expect(played.playedDuration, const Duration(milliseconds: 300));
        expect(completed, [next.requestKey]);
        expect(
          errors.map((e) => e.requestKey),
          unorderedEquals(active.map((item) => item.requestKey)),
        );
        for (final event in errors) {
          expect((event.error.cause! as AudioException).code, 'routeChanged');
        }
        expect(await _pactl(['get-default-sink']), 'sequence');
      },
    );
  }
}

AudioBufferLimits _smallBuffers() => AudioBufferLimits(
  maxWriteBytes: 3840,
  inputCapacityBytes: 3840,
  decodedCapacity: const Duration(milliseconds: 120),
);
