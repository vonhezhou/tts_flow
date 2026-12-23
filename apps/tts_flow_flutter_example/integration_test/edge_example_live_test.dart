import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_edge_tts/dart_edge_tts.dart' as edge;
import 'package:dart_edge_tts/exceptions.dart' as transport;
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter_example/edge_example_tts_engine.dart';
import 'package:tts_flow_flutter_example/main.dart';
import 'package:tts_flow_flutter_example/playback_ready.dart';
import 'package:tts_flow_flutter_example/reader/mimo_reader_engine.dart';
import 'package:tts_flow_mimo/tts_flow_mimo.dart';

import 'support/mimo_pcm.dart';

// 只在显式允许时发送这三句固定的合成文本。
const _mimo = bool.fromEnvironment('RUN_MIMO_LIVE');
const _reader = bool.fromEnvironment('MIMO_READER');
const _provider = _mimo ? 'MiMo' : 'Edge';
const _runLive = bool.fromEnvironment('RUN_EDGE_LIVE');
const _edgeGrouped = bool.fromEnvironment('EDGE_GROUPED');
const _mimoGrouped = bool.fromEnvironment('MIMO_GROUPED');
const _grouped = _edgeGrouped || _mimoGrouped;
const _groupTail = bool.fromEnvironment('EDGE_GROUP_TAIL');
const _lines = [
  '清晨，阳光穿过窗帘，落在书桌上。',
  if (bool.fromEnvironment('EDGE_LONG_SENTENCE'))
    '窗外的小鸟停在树枝上，轻轻地唱起了歌，远处的街道也慢慢热闹起来。'
  else
    '一只鸟飞过窗前，停在树枝上。',
  '我翻开书。',
];

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  if (_reader && (!_mimo || _mimoGrouped)) {
    throw ArgumentError('MIMO_READER requires ungrouped RUN_MIMO_LIVE.');
  }
  if (_mimo &&
      (_runLive ||
          _edgeGrouped ||
          _groupTail ||
          const bool.fromEnvironment('EDGE_LONG_SENTENCE'))) {
    throw ArgumentError('Run MiMo separately from Edge options.');
  }
  if (_mimoGrouped && !_mimo) {
    throw ArgumentError('MIMO_GROUPED requires RUN_MIMO_LIVE.');
  }
  if (_grouped && _groupTail) {
    throw ArgumentError('Choose only one Edge grouping strategy.');
  }
  final sentences = _grouped
      ? [_lines.join()]
      : _groupTail
      ? [_lines.first, _lines.skip(1).join()]
      : _lines;
  testWidgets('$_provider reading requests: ${sentences.length}', (
    tester,
  ) async {
    final key = _mimo ? Platform.environment['MIMO_API_KEY']?.trim() ?? '' : '';
    if (_mimo && key.isEmpty) fail('Missing MIMO_API_KEY in app environment');
    final clock = Stopwatch()..start();
    int now() => clock.elapsedMicroseconds;
    final metrics = <String, Map<String, int>>{};
    Map<String, int> row(String key) => metrics.putIfAbsent(key, () => {});
    final quiet = <String, List<List<num>>>{};
    final completed = <String>[];
    final failures = <String>[];
    final taps = <int>[];
    final connections = <String, List<int>>{};
    final subscriptions = <StreamSubscription<dynamic>>[];
    final platform = StreamAudioPlatform.instance;
    final native = <String, Map<String, int>>{};
    StreamAudioPlatform.instance = _ObservedPlatform(platform, (
      index,
      connection,
    ) {
      subscriptions.add(
        connection.events.listen(
          (e) {
            final data = native.putIfAbsent('$index/${e.generation}', () => {});
            final position = e.position.inMicroseconds;
            if (e.state == AudioState.buffering &&
                data.containsKey('progress')) {
              data['bufferAt${data.length}'] = position;
            }
            if (position > 0) {
              data.putIfAbsent('progress', now);
              data.putIfAbsent('firstPosition', () => position);
              data['position'] = position;
            }
            if (e.state == AudioState.completed) data['ended'] = now();
          },
          onError: (Object error) =>
              failures.add('native ${error.runtimeType}'),
        ),
      );
    });
    int? ready;
    String? voice;
    String? engineId;
    bool observe(PlaybackReady speaker) {
      if (speaker.reader != _reader) return false;
      ready = now();
      voice = speaker.flow.voice.voiceId;
      final engine = speaker.flow.engine;
      engineId = engine.engineId;
      if (engine is MimoTtsEngine) {
        engine.onStage = (key, stage) {
          final data = row(key);
          data[stage.name] = now();
          if (_reader &&
              stage == MimoStage.firstPcm &&
              metrics.keys.first == key) {
            data['deviceReadyAtPcm'] = speaker.output.currentSnapshot == null
                ? 0
                : 1;
          }
        };
      }
      if (engine is MimoReaderEngine) {
        engine.connections.onStage = (stage) =>
            connections.putIfAbsent(stage, () => []).add(now());
      }
      if (engine is EdgeExampleTtsEngine) {
        engine.onFirstAudio = (key) => row(key)['packet'] = now();
      }
      subscriptions.add(
        speaker.flow.requestEvents.listen((event) {
          final data = row(event.requestKey);
          switch (event.type) {
            case TtsRequestEventType.requestQueued:
              data['queued'] = now();
              data['tap'] = _reader ? taps.single : taps[metrics.length - 1];
            case TtsRequestEventType.requestStarted:
              data['started'] = now();
            case TtsRequestEventType.requestChunkReceived:
              if (event.audioByteCount != null) {
                data.putIfAbsent('firstWrite', now);
                data['bytes'] = (data['bytes'] ?? 0) + event.audioByteCount!;
              }
            case TtsRequestEventType.requestSynthesisCompleted:
              data['sealed'] = now();
            case TtsRequestEventType.requestPlaybackCompleted:
              data['ended'] = now();
              data['duration'] = event.playedDuration?.inMicroseconds ?? 0;
              completed.add(event.requestKey);
            case TtsRequestEventType.requestSynthesisFailed:
            case TtsRequestEventType.requestPlaybackFailed:
            case TtsRequestEventType.requestPlaybackStopped:
            case TtsRequestEventType.requestSynthesisStopped:
            case TtsRequestEventType.requestCanceled:
              failures.add(
                '${event.requestKey} ${event.type.name} ${event.error?.code} ${_cause(event.error?.cause)}',
              );
            default:
              break;
          }
        }),
      );
      subscriptions.add(
        speaker.output.playbackStates.listen((event) {
          final data = row(event.requestKey);
          final state = event.snapshot.state.name;
          if (state == 'playing') data.putIfAbsent('playing', now);
          if (state == 'buffering' && data.containsKey('progress')) {
            data['rebuffer'] = (data['rebuffer'] ?? 0) + 1;
          }
          if (event.snapshot.position > Duration.zero &&
              !data.containsKey('progress')) {
            data['progress'] = now();
            data['position'] = event.snapshot.position.inMicroseconds;
          }
        }),
      );
      return true;
    }

    Future<void> waitUntil(bool Function() condition, String stage) async {
      final wait = Stopwatch()..start();
      while (!condition()) {
        if (failures.isNotEmpty) fail(failures.join(', '));
        if (find
            .textContaining('Failed to initialize TtsFlow')
            .evaluate()
            .isNotEmpty) {
          fail('$_provider initialization failed');
        }
        if (wait.elapsed > const Duration(seconds: 30)) {
          fail('Timed out: $stage');
        }
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    try {
      await tester.pumpWidget(
        NotificationListener<PlaybackReady>(
          onNotification: observe,
          child: MyApp(mimoApiKey: key, ttsSource: _mimo ? 'mimo' : 'edge'),
        ),
      );
      if (_reader) {
        await tester.tap(find.text('Reader').first);
        await tester.pumpAndSettle();
      }
      await waitUntil(() => ready != null, 'voice list and player');
      expect(engineId, _mimo ? 'mimo' : 'example-edge');
      if (_reader) {
        final read = find.text('Read passage');
        await tester.ensureVisible(read);
        await tester.pumpAndSettle();
        final passage = find.byKey(const ValueKey('reader-passage'));
        expect(
          tester.widget<Text>(passage).textSpan!.toPlainText(),
          sentences.join(),
        );
        taps.add(now());
        await tester.tap(read);
        final highlights = <String>[];
        await waitUntil(() {
          final span = tester.widget<Text>(passage).textSpan! as TextSpan;
          if (span.children != null) {
            final current = span.children![1].toPlainText();
            if (highlights.lastOrNull != current) highlights.add(current);
          }
          if (find.text('Reading failed.').evaluate().isNotEmpty) {
            fail('Reader failed: $failures');
          }
          return find.text('Reading completed.').evaluate().isNotEmpty;
        }, 'reader completion');
        expect(highlights, sentences);
        expect(
          (tester.widget<Text>(passage).textSpan! as TextSpan).children,
          isNull,
        );
      } else {
        for (var i = 0; i < sentences.length; i++) {
          final speak = find.ancestor(
            of: find.text('Speak'),
            matching: find.byWidgetPredicate(
              (widget) => widget is FilledButton,
            ),
          );
          await waitUntil(
            () =>
                speak.evaluate().isNotEmpty &&
                tester.widget<FilledButton>(speak).onPressed != null,
            'Speaker admission',
          );
          // 避免 iOS 输入法在再次聚焦时回写旧文本。仍由页面按钮发起完整请求。
          final field = tester.widget<TextField>(find.byType(TextField));
          if (!_edgeGrouped ||
              const bool.fromEnvironment('EDGE_LONG_SENTENCE')) {
            field.controller!.text = sentences[i];
          }
          await tester.pump();
          await Scrollable.ensureVisible(tester.element(speak), alignment: 0.5);
          await tester.pump();
          await waitUntil(
            () => speak.hitTestable().evaluate().isNotEmpty,
            'Speak button',
          );
          expect(
            tester.widget<TextField>(find.byType(TextField)).controller!.text,
            sentences[i],
          );
          taps.add(now());
          await tester.tap(speak);
          await waitUntil(() => metrics.length > i, 'request ${i + 1} queued');
          // 入队通知可以早于按钮禁用的首帧，不能用旧帧判断下一次是否可提交。
          await waitUntil(
            () => metrics.values.elementAt(i).containsKey('sealed'),
            'request ${i + 1} input closed',
          );
        }
        await waitUntil(
          () => completed.length == sentences.length,
          'device completion',
        );
        await waitUntil(
          () => find.text('Playback completed.').evaluate().isNotEmpty,
          'completion UI',
        );
      }
      expect(failures, isEmpty);
      expect(completed, metrics.keys.toList());
      expect(completed.toSet(), hasLength(sentences.length));
      final rows = metrics.values.toList();
      if (_reader) {
        expect(rows[1]['queued'], lessThan(rows[0]['ended']!));
        expect(rows[2]['queued'], greaterThanOrEqualTo(rows[0]['ended']!));
      }
      for (var i = 0; i < rows.length; i++) {
        final r = rows[i];
        expect(r['bytes'], greaterThan(0));
        expect(r['duration'], greaterThan(0));
        expect(r['progress'], isNotNull);

        if (_mimo) {
          r['pcmToWrite'] = r['firstWrite']! - r['firstPcm']!;
          final stages = [
            'send',
            'headers',
            'firstBody',
            'firstPcm',
            'firstWrite',
          ];
          for (var j = 1; j < stages.length; j++) {
            expect(r[stages[j]], greaterThanOrEqualTo(r[stages[j - 1]]!));
          }
        }
        if (!_mimo) r['tapToPacket'] = r['packet']! - r['tap']!;
        r['tapToQueue'] = r['queued']! - r['tap']!;
        r['queueToStart'] = r['started']! - r['queued']!;
        r['startToWrite'] = r['firstWrite']! - r['started']!;
        r['writeToProgress'] = r['progress']! - r['firstWrite']!;
        r['tapToFirstWrite'] = r['firstWrite']! - r['tap']!;
        r['tapToProgress'] = r['progress']! - r['tap']!;
        r['startEstimate'] = r['progress']! - r['position']!;
        if (i > 0) {
          final previous = rows[i - 1];
          r['writeLead'] = previous['ended']! - r['firstWrite']!;
          r['joinEstimate'] =
              r['startEstimate']! -
              previous['startEstimate']! -
              previous['duration']!;
        }
      }
      for (final r in rows) {
        expect(
          r['rebuffer'] ?? 0,
          0,
          reason: 'Buffering after playback progress',
        );
      }
      for (final r in rows.skip(1)) {
        expect(
          r['writeLead'],
          greaterThan(0),
          reason: 'Next request missed the preceding completion',
        );
      }
      final outputs = native.values.where((e) => e.containsKey('progress'));
      expect(
        outputs,
        hasLength(1),
        reason: 'Expected a single shared PCM generation',
      );
      // 最后一帧已消费、EOF 确认前可能短暂等待。保留原始位置，区分段间缺数。
      final output = outputs.single;
      final duration = rows.fold<int>(0, (sum, r) => sum + r['duration']!);
      expect(output['position'], closeTo(duration, 3));
      expect(
        output.entries.where(
          (e) => e.key.startsWith('bufferAt') && e.value < output['position']!,
        ),
        isEmpty,
        reason: 'PCM output ran dry before final frame',
      );
      expect(outputs.single['ended'], isNotNull);
      expect(tester.takeException(), isNull);
      // Reader 直接连接播放输出，没有 Speaker 页的辅助录音。
      if (_reader) return;
      final path = tester
          .widgetList<SelectableText>(find.byType(SelectableText))
          .map((widget) => widget.data ?? '')
          .singleWhere((text) => text.startsWith('Audio output: '))
          .substring('Audio output: '.length);
      var recording = await File(path).readAsBytes();
      if (_mimo) {
        final header = WavHeader.parse(recording);
        expect(header.sampleRateHz, 24000);
        expect(header.bitsPerSample, 16);
        expect(header.channels, 1);
        recording = Uint8List.sublistView(recording, 44);
        expect(header.dataLengthBytes, recording.length);
        for (final db in [-50, -40]) {
          quiet['$db'] = quietIntervalsMs(recording, dbfs: db);
        }
        expect(
          quiet['-50'],
          isNot(
            equals([
              [0, recording.length / 48],
            ]),
          ),
          reason: 'Entire MiMo recording below threshold',
        );
      }
      expect(recording.length, rows.fold<int>(0, (n, r) => n + r['bytes']!));
      final segments = <Uint8List>[];
      var start = 0;
      for (final r in rows) {
        final end = start + r['bytes']!;
        final segment = Uint8List.sublistView(recording, start, end);
        expect(
          segments.any((prior) => listEquals(prior, segment)),
          isFalse,
          reason: 'Different sentences produced identical audio data',
        );
        segments.add(segment);
        start = end;
      }
      expect(tester.takeException(), isNull);
    } finally {
      StreamAudioPlatform.instance = platform;
      debugPrint(
        '${_provider.toUpperCase()}_LIVE ${jsonEncode({'unit': 'us', 'reader': _reader, if (_reader) 'connections': connections, 'grouped': _grouped, 'groupTail': _groupTail, 'ready': ready, 'voice': voice, 'requests': metrics, 'completed': completed, 'native': native, if (_mimo) 'quietMsByDbfs': quiet, 'failures': failures})}',
        wrapWidth: 4096,
      );
      for (final sub in subscriptions) {
        await sub.cancel();
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 500));
    }
  }, skip: !_runLive && !_mimo);
}

// 仅旁听原生播放连接的广播，保留原连接及其独立解码、共享 PCM 和 FFI 能力。
class _ObservedPlatform extends StreamAudioPlatform {
  _ObservedPlatform(this.delegate, this.observe);
  final StreamAudioPlatform delegate;
  final void Function(int, AudioConnection) observe;
  int index = 0;

  @override
  Future<AudioCapabilities> capabilities() => delegate.capabilities();

  @override
  Future<AudioConnection> create() async {
    final connection = await delegate.create();
    observe(index++, connection);
    return connection;
  }
}

// 不把带认证参数的 URI、请求头和服务端原文写入测试日志。
String _cause(Object? error) {
  if (error is edge.TtsSynthesisException) return _cause(error.cause);
  if (error is transport.HttpException) return 'HTTP ${error.statusCode}';
  if (error is transport.WebsocketCloseException) {
    return 'WebSocket ${error.closeCode}';
  }
  if (error is edge.EdgeTTSException) return 'Edge ${error.code.name}';
  return error.runtimeType.toString();
}
