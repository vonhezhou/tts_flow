import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter_example/main.dart';
import 'package:tts_flow_flutter_example/playback_ready.dart';
import 'package:tts_flow_flutter_example/reader/sentence_splitter.dart';
import 'package:tts_flow_mimo/tts_flow_mimo.dart';

const live = bool.fromEnvironment('RUN_MIMO_LIVE');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('Reader pause, resume and sentence navigation', (tester) async {
    final key = live ? Platform.environment['MIMO_API_KEY']?.trim() ?? '' : '';
    if (live && key.isEmpty) fail('Missing MIMO_API_KEY');
    final clock = Stopwatch()..start();
    int now() => clock.elapsedMicroseconds;
    final rows = <String, Map<String, int>>{};
    Map<String, int> row(String k) => rows.putIfAbsent(k, () => {});
    final actions = <String, int>{};
    final failures = <String>[];
    final subscriptions = <StreamSubscription<dynamic>>[];
    PlaybackReady? reader;
    bool observe(PlaybackReady value) {
      if (!value.reader) return false;
      reader = value;
      final engine = value.flow.engine;
      if (engine is MimoTtsEngine) {
        engine.onStage = (id, stage) {
          if (stage == MimoStage.send) {
            final data = row(id);
            data['send'] = now();
            data['sendCount'] = (data['sendCount'] ?? 0) + 1;
          }
        };
      }
      subscriptions.add(
        value.flow.requestEvents.listen((event) {
          final data = row(event.requestKey);
          switch (event.type) {
            case TtsRequestEventType.requestQueued:
              data['queued'] = now();
            case TtsRequestEventType.requestChunkReceived:
              if (event.audioByteCount != null) data.putIfAbsent('write', now);
            case TtsRequestEventType.requestSynthesisCompleted:
              data['sealed'] = now();
            case TtsRequestEventType.requestPlaybackCompleted:
              data['end'] = now();
              data['duration'] = event.playedDuration!.inMicroseconds;
            case TtsRequestEventType.requestPlaybackStopped:
              data['stop'] = now();
            case TtsRequestEventType.requestSynthesisFailed:
            case TtsRequestEventType.requestPlaybackFailed:
              failures.add(
                '${event.requestKey} ${event.type.name} ${event.error?.code}',
              );
            default:
              break;
          }
        }),
      );
      subscriptions.add(
        value.output.playbackStates.listen((event) {
          final data = row(event.requestKey);
          final pos = event.snapshot.position.inMicroseconds;
          if (event.snapshot.state.name == 'buffering' && pos > 0) {
            data.putIfAbsent('bufferAt', () => pos);
          }
          if (event.snapshot.state.name == 'paused') {
            data.putIfAbsent('paused', now);
            data.putIfAbsent('pauseHead', () => pos);
          }
          if (pos > 0) {
            data.putIfAbsent('progress', now);
            data['position'] = pos;
          }
        }),
      );
      return true;
    }

    Future<void> until(bool Function() done, String stage) async {
      final wait = Stopwatch()..start();
      while (!done()) {
        if (failures.isNotEmpty ||
            find.text('Reading failed.').evaluate().isNotEmpty ||
            find
                .textContaining('Playback control failed')
                .evaluate()
                .isNotEmpty ||
            wait.elapsed > const Duration(seconds: 20)) {
          fail('Reader failed at $stage: $failures');
        }
        await tester.pump(const Duration(milliseconds: 40));
      }
    }

    Future<void> tap(Finder finder, String name) async {
      await tester.ensureVisible(finder);
      await tester.pump();
      actions[name] = now();
      await tester.tap(finder);
      await tester.pump();
    }

    final passage = find.byKey(const ValueKey('reader-passage'));
    TextSpan span() => tester.widget<Text>(passage).textSpan! as TextSpan;
    String? current() => span().children?[1].toPlainText();

    try {
      await tester.pumpWidget(
        NotificationListener<PlaybackReady>(
          onNotification: observe,
          child: MyApp(mimoApiKey: key, ttsSource: live ? 'mimo' : 'sample'),
        ),
      );
      await tester.tap(find.text('Reader').first);
      await tester.pumpAndSettle();
      await until(
        () => reader != null && passage.evaluate().isNotEmpty,
        'ready',
      );
      final text = span().toPlainText();
      final lines = splitSentences(text)
          .map((s) => text.substring(s.startOffset, s.endOffset))
          .toList();
      if (live) {
        expect(text, '清晨，阳光穿过窗帘，落在书桌上。一只鸟飞过窗前，停在树枝上。我翻开书。');
      }
      await tap(find.text('Read passage'), 'read');
      await until(
        () =>
            rows.length == 2 &&
            (rows.values.first['position'] ?? 0) >= 200000 &&
            current() == lines.first,
        'first',
      );
      final first = rows.values.first;
      await tap(find.text('Pause reading'), 'pause');
      await until(
        () => find.text('Reading paused.').evaluate().isNotEmpty,
        'paused',
      );
      await until(() => first.containsKey('paused'), 'player paused');
      // AudioTrack 暂停后仍可能补报最后一个混音周期，同状态快照间隔为 100 ms。
      // 等位置稳定后再检查冻结，限制尾部推进量以避免把持续播放误判为暂停。
      final initial = first['pauseHead']!;
      var frozen = initial;
      final stable = Stopwatch()..start();
      await until(() {
        expect(reader!.flow.isSessionPaused, isTrue);
        final position = first['position']!;
        expect(position, inInclusiveRange(frozen, initial + 100000));
        if (position != frozen) {
          frozen = position;
          stable.reset();
        }
        return stable.elapsed >= const Duration(milliseconds: 300);
      }, 'paused position settles');
      actions['pauseTailUs'] = frozen - initial;
      actions['pausedPosition'] = frozen;
      await tester.pump(const Duration(milliseconds: 400));
      expect(first['position'], frozen);
      expect(current(), lines.first);
      expect(rows, hasLength(2));
      if (!live) {
        await tap(find.byTooltip('Next sentence'), 'pausedNext');
        await until(
          () =>
              current() == lines[1] &&
              find.text('Reading paused.').evaluate().isNotEmpty,
          'paused next',
        );
        await tap(find.byTooltip('Previous sentence'), 'pausedPrevious');
        await until(
          () =>
              current() == lines.first &&
              find.text('Reading paused.').evaluate().isNotEmpty,
          'paused previous',
        );
        expect(reader!.flow.isSessionPaused, isTrue);
        await tap(find.text('Resume reading'), 'resume');
        await until(
          () => rows.values.skip(2).any((r) => r.containsKey('progress')),
          'restart',
        );
        await tap(find.text('Stop'), 'stop');
        await until(
          () => find.text('Reading stopped.').evaluate().isNotEmpty,
          'stop',
        );
        expect(current(), isNull);
        return;
      }
      await tap(find.text('Resume reading'), 'resume');
      await until(() => first['position']! > frozen, 'resume');
      actions['resumeProgress'] = now();
      actions['resumedPosition'] = first['position']!;
      expect(current(), lines.first);
      final second = rows.values.elementAt(1);
      await until(() => second.containsKey('sealed'), 'second prefetch');
      expect(first.containsKey('end'), isFalse);
      await tap(find.byTooltip('Next sentence'), 'next');
      await until(
        () => current() == lines[1] && second.containsKey('progress'),
        'skip',
      );
      actions['nextHighlight'] = now();
      expect(first['stop'], isNotNull);
      final lastOld = first['position'];
      await until(() => current() == lines[2], 'short final sentence');
      await until(
        () => find.text('Reading completed.').evaluate().isNotEmpty,
        'completion',
      );
      expect(rows, hasLength(3));
      final third = rows.values.last;
      expect(third['queued'], greaterThanOrEqualTo(first['stop']!));
      expect(third['write'], lessThan(second['end']!));
      expect(first['position'], lastOld);
      expect(first.containsKey('end'), isFalse);
      for (final r in rows.values) {
        expect(r['sendCount'], 1);
      }
      for (final r in [second, third]) {
        expect(r['duration'], greaterThan(0));
        expect(r['bufferAt'] ?? r['duration'], r['duration']);
      }
      expect(current(), isNull);
      expect(failures, isEmpty);
      expect(tester.takeException(), isNull);
    } finally {
      debugPrint(
        'READER_CONTROLS ${jsonEncode({'live': live, 'unit': 'us', 'actions': actions, 'requests': rows, 'failures': failures})}',
        wrapWidth: 4096,
      );
      for (final sub in subscriptions) {
        await sub.cancel();
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 500));
    }
  });
}
