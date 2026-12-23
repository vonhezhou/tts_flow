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
import 'package:tts_flow_flutter_example/reader/sentence_splitter.dart';

import 'support/provider_sse.dart';

const live = bool.fromEnvironment('RUN_MIMO_LIVE');
const restore = bool.fromEnvironment('RESTORE_READER_PROGRESS');
const deep = bool.fromEnvironment('DEEP_READER');
const id = deep ? 'acceptance.deep.v1' : 'acceptance.progress.v1';
const storageKey = 'reader.position.$id';
const first = '雨停了。';
const second = '小鸟在窗前唱起了歌。';
const third = '我打开窗户。';
const shortPassage = '$first\n\n$second$third';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('resume the audible sentence across Reader launches', (
    tester,
  ) async {
    final key = live ? Platform.environment['MIMO_API_KEY']?.trim() ?? '' : '';
    if (live && key.isEmpty) fail('Missing MIMO_API_KEY');
    final prefs = await SharedPreferences.getInstance();
    if (!restore) await prefs.remove(storageKey);
    final tail = [
      if (!live) ...['山' * 159, '🐦${'水' * 158}', '尾声'],
      second,
      third,
    ];
    final passage = deep
        ? '${'春天来了。' * 10000}${tail.take(tail.length - 2).join()}\n$second$third'
        : shortPassage;
    final visibleLengths = <int>[];
    int? restoreUs;
    if (deep) {
      final original = SentenceIndex(passage);
      final start = original.offsetAt(10000)!;
      final saved = original.bookmark(start);
      await prefs.setString(storageKey, saved);
      final clock = Stopwatch()..start();
      final restored = SentenceIndex(passage).restore(saved);
      restoreUs = clock.elapsedMicroseconds;
      expect(restored, start);
    }
    final client = MockClient.streaming(
      (_, body) async => http.StreamedResponse(
        Stream.fromIterable([
          for (var i = 0; i < 7; i++) audioEvent(false, List.filled(7680, 0)),
          utf8.encode('data: [DONE]\n\n'),
        ]),
        200,
      ),
    );
    final sealed = <String>[];
    final completed = <String>[];
    final errors = <String>[];
    StreamSubscription<TtsRequestEvent>? sub;
    final paragraph = find.byKey(const ValueKey('reader-passage'));
    String? active() => (tester.widget<Text>(paragraph).textSpan! as TextSpan)
        .children?[1]
        .toPlainText();
    Future<void> until(bool Function() done, String stage) async {
      final watch = Stopwatch()..start();
      while (!done()) {
        if (errors.isNotEmpty || watch.elapsed > const Duration(seconds: 15)) {
          fail('Reader failed at $stage: $errors');
        }
        await tester.pump(const Duration(milliseconds: 40));
      }
    }

    Future<void> tap(String label) async {
      final target = find.text(label);
      await tester.ensureVisible(target);
      await tester.pump();
      await tester.tap(target);
      await tester.pump();
    }

    try {
      await tester.pumpWidget(
        NotificationListener<PlaybackReady>(
          onNotification: (ready) {
            sub = ready.flow.requestEvents.listen((e) {
              switch (e.type) {
                case TtsRequestEventType.requestSynthesisCompleted:
                  sealed.add(e.requestKey);
                case TtsRequestEventType.requestPlaybackCompleted:
                  completed.add(e.requestKey);
                case TtsRequestEventType.requestPlaybackFailed:
                case TtsRequestEventType.requestSynthesisFailed:
                  errors.add(e.error!.code.name);
                default:
                  break;
              }
            });
            return true;
          },
          child: MaterialApp(
            home: Scaffold(
              body: ReaderDemoPage(
                mimoApiKey: key,
                mimoPassage: passage,
                progressId: id,
                createEngine: live
                    ? null
                    : () => MimoReaderEngine.withClient(client),
              ),
            ),
          ),
        ),
      );
      await until(() => sub != null, 'initialize');
      expect(active(), isNull);
      const resume = 'Continue from sentence 2';
      if (deep) {
        await tap('Continue from sentence 10001');
        for (final part in tail) {
          await until(
            () => active() == part,
            'follow ${visibleLengths.length}',
          );
          await tester.pump();
          final span = tester.widget<Text>(paragraph).textSpan!;
          final visible = span.toPlainText();
          expect(visible.startsWith(part), isTrue);
          expect(visible.length, lessThanOrEqualTo(512));
          visibleLengths.add(visible.length);
          final top = tester.getTopLeft(paragraph).dy;
          expect(top, greaterThanOrEqualTo(0));
          expect(top, lessThan(tester.getSize(find.byType(Scaffold)).height));
        }
        await until(
          () => find.text('Reading completed.').evaluate().isNotEmpty,
          'finish',
        );
        expect(sealed, hasLength(tail.length));
        expect(completed, sealed);
        expect(prefs.getString(storageKey), isNull);
      } else if (!restore) {
        await tap('Read passage');
        await until(
          () => active() == second && sealed.length == 3,
          'second with third ready',
        );
        expect(completed, hasLength(1));
        await tap('Stop');
        await until(() => find.text(resume).evaluate().isNotEmpty, 'save');
        expect(prefs.getString(storageKey), passage.indexOf(second).toString());
      } else {
        expect(prefs.getString(storageKey), passage.indexOf(second).toString());
        await tap(resume);
        await until(() => active() != null, 'resume');
        expect(active(), second);
        await until(() => active() == third, 'last');
        await until(
          () => find.text('Reading completed.').evaluate().isNotEmpty,
          'completed',
        );
        expect(completed, hasLength(2));
        expect(prefs.getString(storageKey), isNull);
        expect(find.textContaining('Continue from sentence'), findsNothing);
      }
      expect(errors, isEmpty);
      expect(tester.takeException(), isNull);
    } finally {
      debugPrint(
        'READER_PROGRESS ${jsonEncode({
          'live': live,
          'restore': restore || deep,
          if (deep) ...{'codeUnits': passage.length, 'restoreUs': restoreUs, 'windowLengths': visibleLengths},
          'sealed': sealed.length,
          'completed': completed.length,
          'offset': prefs.getString(storageKey),
          'errors': errors,
        })}',
      );
      await sub?.cancel();
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 500));
      client.close();
    }
  });
}
