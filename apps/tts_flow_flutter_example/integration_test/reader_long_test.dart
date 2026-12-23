import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter_example/playback_ready.dart';
import 'package:tts_flow_mimo/tts_flow_mimo.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tts_flow_flutter_example/reader/mimo_reader_engine.dart';
import 'package:tts_flow_flutter_example/reader_demo_page.dart';

import 'support/provider_sse.dart';

const live = bool.fromEnvironment('RUN_MIMO_LIVE');
const paragraphs = [
  ['清晨的雨停了。', '我推开窗户。', '风吹过树梢。', '鸟儿飞向河边。'],
  ['我穿好外套。', '街道还有些湿。', '路边开满小花。', '我走到了桥头。'],
  ['桥下有一条小船。', '船上坐着一位老人。', '他向我挥挥手。', '我也笑了起来。'],
  ['太阳升高了。', '云朵慢慢散开。', '远处传来钟声。', '我沿着石阶往回走。', '小猫正在门口等我。'],
  ['新的一天就这样开始了。'],
];

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'Reader bounds prefetch and reuses recent paragraphs after eviction',
    (tester) async {
      final key = live
          ? Platform.environment['MIMO_API_KEY']?.trim() ?? ''
          : '';
      if (live && key.isEmpty) fail('Missing MIMO_API_KEY');
      final lines = paragraphs.expand((p) => p).toList();
      final text = paragraphs.map((p) => p.join()).join('\n\n');
      final submitted = <int>[];
      final client = MockClient.streaming((_, body) async {
        final payload = jsonDecode(await utf8.decoder.bind(body).join()) as Map;
        final n =
            lines.indexOf(
              (payload['messages'] as List).last['content'] as String,
            ) +
            1;
        final truncate = n == 9 && !submitted.contains(9);
        submitted.add(n);
        return http.StreamedResponse(
          Stream.fromIterable([
            for (var i = 0; i < (truncate ? 1 : 5); i++)
              audioEvent(false, List.filled(7680, 0)),
            if (!truncate) utf8.encode('data: [DONE]\n\n'),
          ]),
          200,
        );
      });
      final outstanding = <String>{};
      final sealed = <String>{};
      final sent = <String>[];
      final queued = <String>[];
      final completed = <String>[];
      final failures = <String>[];
      final seen = <int>[];
      var peak = 0;
      StreamSubscription<TtsRequestEvent>? sub;
      bool observe(PlaybackReady ready) {
        if (!ready.reader) return false;
        (ready.flow.engine as MimoReaderEngine).onStage = (id, stage) {
          if (stage == MimoStage.send) sent.add(id);
        };
        sub = ready.flow.requestEvents.listen((e) {
          switch (e.type) {
            case TtsRequestEventType.requestQueued:
              queued.add(e.requestKey);
              outstanding.add(e.requestKey);
              if (outstanding.length > peak) peak = outstanding.length;
            case TtsRequestEventType.requestSynthesisCompleted:
              sealed.add(e.requestKey);
            case TtsRequestEventType.requestPlaybackCompleted:
              completed.add(e.requestKey);
              outstanding.remove(e.requestKey);
            case TtsRequestEventType.requestSynthesisFailed:
            case TtsRequestEventType.requestPlaybackFailed:
              failures.add(e.error!.code.name);
              outstanding.remove(e.requestKey);
            case TtsRequestEventType.requestCanceled:
            case TtsRequestEventType.requestPlaybackStopped:
            case TtsRequestEventType.requestSynthesisStopped:
              outstanding.remove(e.requestKey);
            default:
              break;
          }
        });
        return true;
      }

      final passage = find.byKey(const ValueKey('reader-passage'));
      int current() {
        final span = tester.widget<Text>(passage).textSpan! as TextSpan;
        final active = span.children?[1].toPlainText();
        return active == null ? 0 : lines.indexOf(active) + 1;
      }

      Future<void> until(bool Function() done, String stage) async {
        final watch = Stopwatch()..start();
        while (true) {
          final n = current();
          if (n != 0 && (seen.isEmpty || seen.last != n)) seen.add(n);
          if (done()) return;
          if (watch.elapsed > const Duration(seconds: 35) ||
              find.text('Reading failed.').evaluate().isNotEmpty ||
              (live && failures.isNotEmpty)) {
            fail('Reader failed at $stage: $failures');
          }
          await tester.pump(const Duration(milliseconds: 40));
        }
      }

      Future<void> tap(Finder f) async {
        await tester.ensureVisible(f);
        await tester.pump();
        await tester.tap(f);
        await tester.pump();
      }

      try {
        await tester.pumpWidget(
          NotificationListener<PlaybackReady>(
            onNotification: observe,
            child: MaterialApp(
              home: Scaffold(
                body: ReaderDemoPage(
                  mimoApiKey: key,
                  mimoPassage: text,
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
        final read = find.text('Read passage');
        await tap(read);
        if (!live) {
          final retry = find.text('Retry sentence');
          await until(() => retry.evaluate().isNotEmpty, 'prefetch failure');
          expect(failures, ['networkError']);
          expect(submitted, List.generate(9, (i) => i + 1));
          expect(completed, queued.take(8));
          expect(outstanding, isEmpty);
          await tap(retry);
        }
        await until(() => current() == 9, 'paragraph three');
        await until(
          () => current() == 18 && sealed.contains(queued.last),
          'last paragraph',
        );
        expect(seen, List.generate(18, (i) => i + 1));
        expect(completed, queued.where((k) => live || k != queued[8]).take(17));
        expect(sent, unorderedEquals(queued));
        final initial = sent.length;
        expect(initial, live ? 18 : 19);
        await tap(find.byTooltip('Previous sentence'));
        await until(() => current() == 17, 'previous paragraph');
        await until(
          () => find.text('Reading completed.').evaluate().isNotEmpty,
          'replayed ending',
        );
        expect(seen.skip(18), [17, 18]);
        expect(completed.skip(17), queued.skip(initial));
        expect(outstanding, isEmpty);
        expect(sent.length, initial);
        await tap(read);
        await until(
          () => current() == 1 && sent.length >= initial + 2,
          'evicted opening',
        );
        await tap(find.text('Stop'));
        await until(
          () =>
              outstanding.isEmpty &&
              find.text('Reading stopped.').evaluate().isNotEmpty,
          'stop',
        );
        expect(sent.skip(initial), queued.skip(initial + 2));
        expect(sent.length, initial + 2);
        expect(peak, 2);
        expect(failures, live ? <String>[] : ['networkError']);
        if (!live) {
          expect(submitted, [
            for (var i = 1; i <= 18; i++) ...[if (i == 9) 9, i],
            1,
            2,
          ]);
        }
        expect(tester.takeException(), isNull);
      } finally {
        debugPrint(
          'READER_LONG ${jsonEncode({'live': live, 'peak': peak, 'queued': queued.length, 'completed': completed.length, 'sends': sent.length, 'httpSentences': submitted, 'highlights': seen, 'errors': failures, 'pending': outstanding.length})}',
        );
        await sub?.cancel();
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(milliseconds: 500));
        client.close();
      }
    },
  );
}
