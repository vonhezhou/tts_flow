import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tts_flow_flutter_example/reader/mimo_reader_engine.dart';
import 'package:tts_flow_flutter_example/reader/reading_book.dart';
import 'package:tts_flow_flutter_example/reader_demo_page.dart';

import 'support/provider_sse.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('retry chapter reads and navigate while paused', (tester) async {
    const id = 'acceptance.navigation';
    const storage = 'reader.position.book.$id';
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(storage);
    final opened = <int>[];
    final calls = <String>[];
    final pending = Completer<String>();
    var defer = false;
    const chapters = ['起点。末句。', '第二章。', '第三章。', '第四章。'];
    final book = ReadingBook(
      id: id,
      count: chapters.length,
      read: (i) {
        final first = !opened.contains(i);
        opened.add(i);
        if (first && i < 2) throw StateError('unavailable');
        if (defer && i == 2) return pending.future;
        return chapters[i];
      },
    );
    final client = MockClient.streaming((_, body) async {
      final payload = jsonDecode(await utf8.decoder.bind(body).join()) as Map;
      calls.add((payload['messages'] as List).last['content'] as String);
      return http.StreamedResponse(
        Stream.fromIterable([
          for (var i = 0; i < 9; i++) audioEvent(false, List.filled(7680, 0)),
          utf8.encode('data: [DONE]\n\n'),
        ]),
        200,
      );
    });
    final passage = find.byKey(const ValueKey('reader-passage'));
    String? active() {
      if (passage.evaluate().isEmpty) return null;
      return (tester.widget<Text>(passage).textSpan! as TextSpan).children?[1]
          .toPlainText();
    }

    Future<void> until(bool Function() done, String stage) async {
      final wait = Stopwatch()..start();
      while (!done()) {
        if (wait.elapsed > const Duration(seconds: 10)) {
          fail(
            'Timed out at $stage, opened=$opened, calls=$calls, active=${active()}',
          );
        }
        await tester.pump(const Duration(milliseconds: 40));
      }
    }

    Future<void> tap(Finder target) async {
      await until(() => target.evaluate().isNotEmpty, target.toString());
      await tester.ensureVisible(target);
      await tester.pump();
      await tester.tap(target);
      await tester.pump();
    }

    Future<void> mount() async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ReaderDemoPage(
              book: book,
              createEngine: () => MimoReaderEngine.withClient(client),
            ),
          ),
        ),
      );
    }

    const reopen = bool.fromEnvironment('REOPEN_FAILED_CHAPTER');
    try {
      await mount();
      await tap(find.text('Retry opening chapter'));
      await tap(find.text('Read passage'));
      await until(
        () => find.text('Retry chapter 2').evaluate().isNotEmpty,
        'failed prefetch',
      );
      expect(prefs.getString(storage), '1:pending');
      if (reopen) {
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(milliseconds: 500));
        await mount();
        await tap(find.text('Continue from sentence 1'));
      } else {
        await tap(find.text('Retry chapter 2'));
      }
      await until(() => active() == '第二章。', 'retry');
      expect(opened.take(4), [0, 0, 1, 1]);
      expect(calls.take(3), ['起点。', '末句。', '第二章。']);
      await tap(find.text('Pause reading'));
      await until(
        () => find.text('Resume reading').evaluate().isNotEmpty,
        'pause',
      );
      await tap(find.byTooltip('Previous sentence'));
      await until(() => active() == '末句。', 'previous final');
      expect(prefs.getString(storage), '0:3');
      final before = calls.length;
      final start = opened.length;
      defer = true;
      await tap(find.byTooltip('Next sentence'));
      await until(() => active() == '第二章。', 'forward first');
      await tap(find.byTooltip('Next chapter'));
      await tap(find.byTooltip('Next chapter'));
      await until(() => active() == '第四章。', 'rapid chapter jumps');
      expect(opened.skip(start), [2, 3]);
      pending.complete(chapters[2]);
      await tester.pump(const Duration(milliseconds: 150));
      expect(active(), '第四章。');
      expect(prefs.getString(storage), '3:0');
      await tap(find.byTooltip('Previous chapter'));
      await until(() => active() == '第三章。', 'previous chapter');
      await tap(find.byTooltip('Next chapter'));
      await until(() => active() == '第四章。', 'return to final chapter');
      expect(calls.length, before);
      await tap(find.text('Resume reading'));
      await until(
        () => find.text('Reading completed.').evaluate().isNotEmpty,
        'final chapter',
      );
      expect(calls.last, '第四章。');
      expect(prefs.getString(storage), isNull);
      expect(tester.takeException(), isNull);
    } finally {
      debugPrint(
        'READER_NAV ${jsonEncode({'reopen': reopen, 'opened': opened, 'sends': calls.length, 'offset': prefs.getString(storage)})}',
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 500));
      client.close();
      await prefs.remove(storage);
    }
  });
}
