import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tts_flow_flutter_example/main.dart';
import 'package:tts_flow_flutter_example/provider_playback_fixture.dart';
import 'package:tts_flow_flutter_example/example_source_selector.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'example playback controls and source switching work at compact width',
    (tester) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(const Size(1280, 1000));
      await tester.pumpWidget(
        const MyApp(mimoApiKey: 'ui-test-placeholder', ttsSource: 'sample'),
      );
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('Reader').first);
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('Read passage'));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('Stop').first);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.binding.setSurfaceSize(const Size(390, 844));
      await tester.pump(const Duration(milliseconds: 400));
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('Speaker').first);
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.text('Speak'));
      await tester.tap(find.text('Speak'));
      await tester.pump(const Duration(milliseconds: 800));
      await tester.ensureVisible(find.text('Pause'));
      await tester.tap(find.text('Pause'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.text('Resume'),
        findsOneWidget,
        reason: tester
            .widgetList<Text>(find.byType(Text))
            .map((text) => text.data)
            .join(' | '),
      );
      await tester.tap(find.text('Resume'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Stop Session'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Session stopped.'), findsOneWidget);
      expect(find.text('Pause'), findsOneWidget);
      await tester.ensureVisible(find.text('Events'));
      expect(find.textContaining('Speak failed:'), findsNothing);
      expect(
        find.textContaining('request requestSynthesisFailed'),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
      await tester.tap(find.byType(DropdownButtonFormField<ExampleTtsSource>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('MiMo').last);
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byTooltip('Key from environment'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 500));
      await tester.binding.setSurfaceSize(null);
    },
  );
  testWidgets(
    'offline MP3 restart and multi-request reader reach device completion',
    (tester) async {
      await tester.pumpWidget(const MyApp(mimoApiKey: '', ttsSource: 'replay'));
      Future<void> waitText(String label) async {
        final clock = Stopwatch()..start();
        while (find.text(label).evaluate().isEmpty) {
          if (clock.elapsed > const Duration(seconds: 15)) {
            fail(
              'Missing $label. Visible text: ${tester.widgetList<Text>(find.byType(Text)).map((e) => e.data).take(30).toList()}',
            );
          }
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      Future<void> press(String label) async {
        await waitText(label);
        final target = find.text(label).first;
        await tester.ensureVisible(target);
        await tester.pump();
        await tester.tap(target);
        await tester.pump(const Duration(milliseconds: 150));
      }

      await waitText('Ready to play the recorded Edge MP3.');
      await press('Play recording');
      await waitText('Audio received. Waiting for playback to finish.');
      await press('Pause');
      await waitText('Playback paused.');
      await press('Resume');
      await waitText('Playback resumed.');
      await press('Stop Session');
      await waitText('Session stopped.');
      final replay = Stopwatch()..start();
      await press('Play recording');
      await waitText('Audio received. Waiting for playback to finish.');
      expect(find.text('Playback completed.'), findsNothing);
      await waitText('Playback completed.');
      replay.stop();
      expect(replay.elapsedMilliseconds, greaterThanOrEqualTo(7500));
      final path = tester
          .widgetList<SelectableText>(find.byType(SelectableText))
          .map((widget) => widget.data ?? '')
          .singleWhere((text) => text.startsWith('Audio output: '))
          .substring('Audio output: '.length);
      expect(path, endsWith('.mp3'));
      // 两次均在合成封口后停止或完成。辅助文件应追加两份完整的原始 MP3。
      final recording = await File(path).readAsBytes();
      final fixture = await ProviderPlaybackFixture.load(
        manifestAsset: 'assets/fixtures/edge_mp3/continuous/manifest.json',
      );
      final bytes = fixture.chunks.expand((chunk) => chunk.bytes).toList();
      expect(recording, orderedEquals([...bytes, ...bytes]));
      debugPrint(
        'APP_REPLAY elapsedMs=${replay.elapsedMilliseconds} mp3Bytes=${recording.length}',
      );
      await press('Reader');
      await press('Read passage');
      final highlighted = <String>[];
      final clock = Stopwatch()..start();
      while (find.text('Reading completed.').evaluate().isEmpty) {
        if (clock.elapsed > const Duration(seconds: 15)) {
          fail('Reader did not complete: $highlighted');
        }
        await tester.pump(const Duration(milliseconds: 100));
        final text = tester.widget<Text>(
          find.byKey(const ValueKey('reader-passage')),
        );
        final spans = (text.textSpan! as TextSpan).children;
        if (spans == null) continue;
        final current = spans[1].toPlainText();
        if (highlighted.lastOrNull != current) highlighted.add(current);
      }
      expect(highlighted, [
        'The rain stopped before sunrise.',
        'A small bird landed on the window.',
        'The city slowly began another quiet morning.',
        'A baker unlocked the shop and carried warm bread to the counter.',
      ]);
      final text = tester.widget<Text>(
        find.byKey(const ValueKey('reader-passage')),
      );
      expect((text.textSpan! as TextSpan).children, isNull);
      debugPrint(
        'APP_READER sentences=${highlighted.length} elapsedMs=${clock.elapsedMilliseconds}',
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 500));
    },
  );
}
