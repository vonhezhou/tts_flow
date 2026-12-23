import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter_example/playback_ready.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tts_flow_flutter_example/reader/mimo_reader_engine.dart';
import 'package:tts_flow_flutter_example/reader_demo_page.dart';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:tts_flow_flutter_example/reader/reading_book.dart';

import 'support/provider_sse.dart';

const live = bool.fromEnvironment('RUN_MIMO_LIVE');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('reader keeps chapter and progress in sync across prefetch', (
    tester,
  ) async {
    final key = live ? Platform.environment['MIMO_API_KEY']?.trim() ?? '' : '';
    if (live && key.isEmpty) fail('Missing MIMO_API_KEY');
    const lines = ['雨停了。', '小鸟在窗前唱起了歌。', '我打开窗户。'];
    const storage = 'reader.position.book.acceptance.chapters';
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(storage);
    final opened = <int>[];
    final lastChapter = Completer<String>();
    final book = ReadingBook(
      id: 'acceptance.chapters',
      count: 3,
      read: (i) {
        opened.add(i);
        if (!live && i == 2) return lastChapter.future;
        return lines[i];
      },
    );
    var calls = 0;
    final client = MockClient.streaming((_, body) async {
      final interrupted = ++calls == 2;
      return http.StreamedResponse(
        Stream.fromIterable([
          for (var i = 0; i < (interrupted ? 1 : 8); i++)
            audioEvent(false, List.filled(7680, 0)),
          if (!interrupted) utf8.encode('data: [DONE]\n\n'),
        ]),
        200,
      );
    });
    final clock = Stopwatch()..start();
    final queued = <int>[];
    final ended = <int>[];
    final writes = <int>[];
    final failures = <String>[];
    final seen = <int>[];
    StreamSubscription<TtsRequestEvent>? sub;
    Future<void> mount() async {
      await tester.pumpWidget(
        NotificationListener<PlaybackReady>(
          onNotification: (ready) {
            final chunks = <String>{};
            sub = ready.flow.requestEvents.listen((e) {
              final now = clock.elapsedMilliseconds;
              switch (e.type) {
                case TtsRequestEventType.requestQueued:
                  queued.add(now);
                case TtsRequestEventType.requestChunkReceived:
                  if (e.audioByteCount != null && chunks.add(e.requestKey)) {
                    writes.add(now);
                  }
                case TtsRequestEventType.requestPlaybackCompleted:
                  ended.add(now);
                  // 故意让读取结果在前章播完后到达，验证队列排空不会提前结束。
                  if (!live && ended.length == 2) {
                    lastChapter.complete(lines.last);
                  }
                case TtsRequestEventType.requestPlaybackFailed:
                case TtsRequestEventType.requestSynthesisFailed:
                  failures.add(e.error!.code.name);
                default:
                  break;
              }
            });
            return true;
          },
          child: MaterialApp(
            home: Scaffold(
              body: ReaderDemoPage(
                book: book,
                mimoApiKey: key,
                createEngine: live
                    ? null
                    : () => MimoReaderEngine.withClient(client),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(sub, isNotNull);
    }

    Future<void> close() async {
      await sub?.cancel();
      sub = null;
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 500));
    }

    Future<void> tap(String label) async {
      final f = find.text(label);
      await tester.ensureVisible(f);
      await tester.pump();
      await tester.tap(f);
      await tester.pump();
    }

    Future<void> waitFor(String label) async {
      final start = clock.elapsed;
      final passage = find.byKey(const ValueKey('reader-passage'));
      while (find.text(label).evaluate().isEmpty) {
        final span = tester.widget<Text>(passage).textSpan! as TextSpan;
        final selected = span.children?[1].toPlainText();
        if (selected != null) {
          final i = lines.indexOf(selected);
          expect(i, greaterThanOrEqualTo(0));
          if (seen.isEmpty || seen.last != i) seen.add(i);
          expect(find.text('Chapter ${i + 1} / 3'), findsOneWidget);
          expect(prefs.getString(storage), '$i:0');
        }
        if (clock.elapsed - start > const Duration(seconds: 20) ||
            (live && failures.isNotEmpty)) {
          fail('Reader failed at $label: $failures');
        }
        await tester.pump(const Duration(milliseconds: 40));
      }
    }

    try {
      await mount();
      expect(opened, [0]);
      await tap('Read passage');
      if (!live) {
        await waitFor('Retry sentence');
        expect(ended, hasLength(1));
        expect(prefs.getString(storage), '1:0');
        expect(opened, [0, 1]);
        await close();
        await mount();
        expect(opened, [0, 1, 1]);
        expect(find.text('Chapter 2 / 3'), findsOneWidget);
        await tap('Continue from sentence 1');
      }
      await waitFor('Reading completed.');
      expect(opened, live ? [0, 1, 2] : [0, 1, 1, 2]);
      expect(seen, [0, 1, 2]);
      expect(ended, hasLength(3));
      expect(queued, hasLength(live ? 3 : 4));
      expect(failures, live ? <String>[] : ['networkError']);
      expect(prefs.getString(storage), isNull);
      if (!live) expect(queued.last, greaterThanOrEqualTo(ended[1]));
      if (live) {
        expect(writes, hasLength(3));
        expect(queued[1], lessThan(ended.first));
        expect(queued[2], greaterThanOrEqualTo(ended.first));
        expect(queued[2], lessThan(ended[1]));
      }
      expect(tester.takeException(), isNull);
    } finally {
      debugPrint(
        'READER_BOOK ${jsonEncode({'live': live, 'opened': opened, 'seen': seen, 'queuedMs': queued, 'firstWriteMs': writes, 'completedMs': ended, 'errors': failures})}',
      );
      await close();
      client.close();
      await prefs.remove(storage);
    }
  });
}
