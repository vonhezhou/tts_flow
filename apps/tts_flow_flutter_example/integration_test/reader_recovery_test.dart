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
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tts_flow_flutter_example/reader/mimo_reader_engine.dart';
import 'package:tts_flow_flutter_example/reader_demo_page.dart';

import 'support/provider_sse.dart';

const live = bool.fromEnvironment('RUN_MIMO_LIVE');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('Reader retries interrupted audio and coalesces cached jumps', (
    tester,
  ) async {
    final key = live ? Platform.environment['MIMO_API_KEY']?.trim() ?? '' : '';
    if (live && key.isEmpty) fail('Missing MIMO_API_KEY');
    var calls = 0;
    final client = MockClient.streaming((request, _) async {
      final truncate = ++calls == 2;
      return http.StreamedResponse(
        Stream.fromIterable([
          for (var i = 0; i < (truncate ? 1 : 9); i++)
            audioEvent(false, List.filled(7680, 0)),
          if (!truncate) utf8.encode('data: [DONE]\n\n'),
        ]),
        200,
      );
    });
    final clock = Stopwatch()..start();
    int now() => clock.elapsedMilliseconds;
    final actions = <String, int>{};
    final durations = <int>[];
    var sends = 0;
    var queued = 0;
    final errors = <String>[];
    StreamSubscription<TtsRequestEvent>? events;
    bool observe(PlaybackReady value) {
      if (!value.reader) return false;
      (value.flow.engine as MimoReaderEngine).onStage = (_, stage) {
        if (stage == MimoStage.send) sends++;
      };
      events = value.flow.requestEvents.listen((event) {
        switch (event.type) {
          case TtsRequestEventType.requestQueued:
            queued++;
          case TtsRequestEventType.requestPlaybackCompleted:
            durations.add(event.playedDuration!.inMicroseconds);
          case TtsRequestEventType.requestSynthesisFailed:
          case TtsRequestEventType.requestPlaybackFailed:
            errors.add(event.error!.code.name);
          default:
            break;
        }
      });
      return true;
    }

    Future<void> until(bool Function() done, String stage) async {
      final start = now();
      while (!done()) {
        if (now() - start > 20000 ||
            find.text('Reading failed.').evaluate().isNotEmpty) {
          fail('Reader failed at $stage: $errors');
        }
        await tester.pump(const Duration(milliseconds: 40));
      }
    }

    final passage = find.byKey(const ValueKey('reader-passage'));
    TextSpan span() => tester.widget<Text>(passage).textSpan! as TextSpan;
    String? current() => span().children?[1].toPlainText();
    Future<void> tap(Finder finder, String name, {bool twice = false}) async {
      await tester.ensureVisible(finder);
      await tester.pump();
      actions[name] = now();
      await tester.tap(finder);
      await tester.pump();
      if (twice) {
        actions['${name}Again'] = now();
        await tester.tap(finder);
        await tester.pump();
      }
    }

    try {
      await tester.pumpWidget(
        NotificationListener<PlaybackReady>(
          onNotification: observe,
          child: live
              ? MyApp(mimoApiKey: key, ttsSource: 'mimo')
              : MaterialApp(
                  home: Scaffold(
                    body: ReaderDemoPage(
                      createEngine: () => MimoReaderEngine.withClient(client),
                    ),
                  ),
                ),
        ),
      );
      if (live) await tester.tap(find.text('Reader').first);
      await tester.pumpAndSettle();
      await until(
        () => events != null && passage.evaluate().isNotEmpty,
        'ready',
      );
      final text = span().toPlainText();
      final lines = splitSentences(text)
          .map((s) => text.substring(s.startOffset, s.endOffset))
          .toList();
      final read = find.text('Read passage');
      bool complete() => find.text('Reading completed.').evaluate().isNotEmpty;
      await tap(read, 'read');
      if (!live) {
        final retry = find.text('Retry sentence');
        await until(() => retry.evaluate().isNotEmpty, 'retry available');
        expect(errors, ['networkError']);
        expect(durations, hasLength(1));
        await tap(retry, 'retry');
        await until(() => current() == lines[1], 'retry second');
        actions['second'] = now();
      }
      await until(complete, 'initial read');
      actions['complete'] = now();
      expect(durations, hasLength(3));
      expect(sends, live ? 3 : 4);
      await tap(read, 'replay');
      await until(
        () => current() == lines.first && queued >= (live ? 5 : 6),
        'cached first',
      );
      actions['first'] = now();
      final before = queued;
      await tap(find.byTooltip('Next sentence'), 'next', twice: true);
      await until(() => current() == lines.last, 'third');
      actions['third'] = now();
      expect(queued - before, 1);
      await tap(find.byTooltip('Previous sentence'), 'prev', twice: true);
      await until(() => current() == lines.first, 'back');
      actions['back'] = now();
      await until(complete, 'cached completion');
      expect(durations.skip(3), durations.take(3));
      expect(sends, live ? 3 : 4);
      expect(errors, live ? <String>[] : ['networkError']);
      expect(tester.takeException(), isNull);
    } finally {
      debugPrint(
        'READER_RECOVERY ${jsonEncode({'live': live, 'actionsMs': actions, 'durationsUs': durations, 'sends': sends, 'queued': queued, 'errors': errors})}',
      );
      await events?.cancel();
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 500));
      client.close();
    }
  });
}
