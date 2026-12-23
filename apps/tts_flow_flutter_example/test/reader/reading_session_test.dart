import 'package:tts_flow_flutter_example/reader/reading_book.dart';

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter_example/reader/reading_session.dart';

class _Speaker implements TtsOutput, PlaybackAwareOutput {
  final sink = NullOutput();
  int? failOnWrite;
  int writes = 0;
  final events = StreamController<TtsOutputPlaybackCompletedEvent>.broadcast();
  @override
  Stream<TtsOutputPlaybackCompletedEvent> get playbackCompletedEvents =>
      events.stream;
  void finish(String key) => events.add(
    TtsOutputPlaybackCompletedEvent(
      requestKey: key,
      outputId: outputId,
      playbackId: key,
    ),
  );
  @override
  String get outputId => sink.outputId;
  @override
  Set<AudioCapability> get inAudioCapabilities => sink.inAudioCapabilities;
  @override
  Future<void> init() => sink.init();
  @override
  Future<void> startWrite(TtsOutputWriteContext context) =>
      sink.startWrite(context);
  @override
  Future<void> writeChunk(TtsChunk chunk) async {
    if (++writes == failOnWrite) {
      throw StateError('Output unavailable');
    }
    await sink.writeChunk(chunk);
  }

  @override
  Future<AudioArtifact> finishWrite() => sink.finishWrite();
  @override
  Future<void> cancelWrite(SynthesisControl control) =>
      sink.cancelWrite(control);
  @override
  Future<void> dispose() async {
    await sink.dispose();
    await events.close();
  }
}

void main() {
  late _Speaker speaker;
  final opened = <int>[];
  Completer<String>? delayed;
  final book = ReadingBook(
    id: 'session',
    count: 5,
    read: (number) {
      opened.add(number);
      if (number == 1 && delayed != null) return delayed!.future;
      return ['第一。第二。', '', '第三。', '第四。', '第五。'][number];
    },
  );
  late ReadingSession session;
  late List<String> queued;
  late List<bool> finished;
  setUp(() async {
    opened.clear();
    delayed = null;
    speaker = _Speaker();
    final flow = TtsFlow(
      engine: SineTtsEngine(engineId: 'local', supportsStreaming: true),
      defaultOutput: speaker,
    );
    await flow.init();
    queued = [];
    finished = [];
    final sub = flow.requestEvents.listen((event) {
      if (event.type == TtsRequestEventType.requestQueued) {
        queued.add(event.requestKey);
      }
    });
    session = ReadingSession(
      book: book,
      flow: flow,
      timelineReporter: null,
      onFinished: finished.add,
    );
    addTearDown(() async {
      await session.dispose();
      await sub.cancel();
      await flow.dispose();
    });
  });
  Future<void> drain() => Future<void>.delayed(Duration.zero);
  test(
    'previous chapter skips empty text backwards to the first sentence',
    () async {
      await session.startBook();
      await drain();
      await session.pause();
      await session.selectChapter(2);
      await drain();
      await session.selectChapter(
        1,
        backFrom: (origin: session.activeChapter!, last: false),
      );
      await drain();
      expect(session.activeChapter?.number, 0);
      expect(session.highlight.value?.startOffset, 0);
      expect(session.isPaused, isTrue);
    },
  );
  test('selecting an outstanding prefetch reuses the read after the session changes', () async {
    delayed = Completer<String>();
    await session.startBook();
    await drain();
    speaker.finish(queued.first);
    await drain();
    await session.pause();
    await session.selectChapter(1);
    expect(opened, [0, 1]);
    delayed!.complete('第二章。');
    await drain();
    expect(opened, [0, 1, 2]);
    expect(session.activeChapter?.number, 1);
    expect(session.isPaused, isTrue);
    expect(finished, isEmpty);
  });
  test(
    'slow chapter does not finish the book when the previous queue drains',
    () async {
      delayed = Completer<String>();
      await session.startBook();
      await drain();
      speaker.finish(queued[0]);
      speaker.finish(queued[1]);
      await drain();
      expect(finished, isEmpty);
      expect(opened, [0, 1]);
      delayed!.complete('慢章。');
      await drain();
      expect(opened, [0, 1, 2]);
      expect(queued, hasLength(4));
    },
  );
  test(
    'old chapter completion cannot enqueue after a new passage starts',
    () async {
      delayed = Completer<String>();
      await session.startBook();
      await drain();
      speaker.finish(queued.first);
      await drain();
      expect(opened, [0, 1]);
      await session.start('新正文。');
      await drain();
      delayed!.complete('旧正文。');
      await drain();
      expect(queued, hasLength(3));
      speaker.finish(queued.last);
      await drain();
      expect(finished, [true]);
    },
  );
  test(
    'a failed chapter load reports failure after the current audio drains',
    () async {
      delayed = Completer<String>();
      await session.startBook();
      await drain();
      speaker.finish(queued.first);
      await drain();
      delayed!.completeError(StateError('unavailable'));
      await drain();
      expect(finished, isEmpty);
      speaker.finish(queued.last);
      await drain();
      expect(finished, [false]);
      expect(session.failedChapter, 1);
      expect(session.pendingResume, 1);
      delayed = null;
      await session.retryChapterLoad();
      await drain();
      expect(opened, [0, 1, 1, 2, 3]);
      expect(session.failedChapter, isNull);
      expect(queued, hasLength(4));
    },
  );
  test('paused navigation crosses empty chapters and selects the preceding final sentence', () async {
    await session.startBook();
    await drain();
    await session.pause();
    final writes = speaker.writes;
    await session.selectChapter(1);
    await drain();
    expect(session.activeChapter?.number, 2);
    expect(session.highlight.value?.startOffset, 0);
    await session.selectChapter(
      1,
      backFrom: (origin: session.activeChapter!, last: true),
    );
    await drain();
    expect(session.activeChapter?.number, 0);
    expect(session.highlight.value?.startOffset, '第一。'.length);
    expect(session.isPaused, isTrue);
    expect(speaker.writes, writes);
  });
  test('an older selection cannot replace the latest paused chapter or trigger a retry', () async {
    await session.startBook();
    await drain();
    await session.pause();
    delayed = Completer<String>();
    await session.selectChapter(1);
    await session.selectChapter(4);
    await drain();
    delayed!.completeError(StateError('stale'));
    await drain();
    expect(session.activeChapter?.number, 4);
    expect(session.failedChapter, isNull);
    expect(finished, isEmpty);
  });
  test('book only opens chapters for vacant slots and ignores late completions after stop', () async {
    await session.startBook();
    await drain();
    expect(opened, [0]);
    expect(queued, hasLength(2));
    speaker.finish(queued.first);
    await drain();
    expect(opened, [0, 1, 2]);
    expect(queued, hasLength(3));
    expect(finished, isEmpty);
    await session.stop();
    speaker.finish(queued[1]);
    await drain();
    expect(opened, [0, 1, 2]);
    expect(finished, isEmpty);
  });
  test(
    'resuming in a later chapter skips earlier text and drains the book once',
    () async {
      final later = await book.open(2);
      await session.jumpToOffset(
        later.text,
        0,
        chapter: later,
        groupSentences: false,
      );
      await drain();
      expect(opened, [2, 3]);
      for (var i = 0; i < 3; i++) {
        speaker.finish(queued[i]);
        await drain();
      }
      expect(opened, [2, 3, 4]);
      expect(finished, [true]);
    },
  );

  test(
    'long reading advances one slot per completion across paragraphs',
    () async {
      final lines = List.generate(64, (i) => '第${i + 1}句。');
      await session.start(lines.join('\n\n'), groupSentences: false);
      for (var i = 0; i < lines.length; i++) {
        await drain();
        expect(queued.length, (i + 2).clamp(0, lines.length));
        expect(finished, isEmpty);
        speaker.finish(queued[i]);
      }
      await drain();
      expect(finished, [true]);
      expect(queued.toSet(), hasLength(lines.length));
    },
  );

  test(
    'paused jump preserves source offsets without synthesizing until resume',
    () async {
      const passage = '甲。  🐦来了。  书。';
      await session.start(passage, groupSentences: false);
      await drain();
      await session.pause();
      final old = queued.first;
      await session.jumpTo(passage, 1, groupSentences: false);
      await drain();
      expect(session.isPaused, isTrue);
      final selected = session.highlight.value!;
      expect(
        passage.substring(selected.startOffset, selected.endOffset),
        '🐦来了。',
      );
      expect(speaker.writes, 2);
      speaker.finish(old);
      await drain();
      expect(session.highlight.value, same(selected));
      await session.resume();
      await drain();
      expect(speaker.writes, 4);
      expect(finished, isEmpty);
    },
  );

  test('jump inside a group replans from the exact target sentence', () async {
    const passage = 'First. Second. Third.';
    await session.start(passage);
    await drain();
    await session.jumpTo(passage, 1, groupSentences: true);
    await drain();
    expect(session.highlight.value!.startOffset, passage.indexOf('Second.'));
    expect(queued, hasLength(2));
    await expectLater(
      session.jumpTo(passage, 3, groupSentences: true),
      throwsRangeError,
    );
    speaker.finish(queued.last);
    await drain();
    expect(finished, [true]);
  });

  test('failed prefetch stops admission and a new passage recovers', () async {
    speaker.failOnWrite = 2;
    await session.start('甲。乙。丙。丁。', groupSentences: false);
    await drain();
    expect(queued, hasLength(2));
    expect(speaker.writes, 2);
    speaker.finish(queued.first);
    await drain();
    expect(queued, hasLength(2));
    expect(finished, [false]);
    await session.start('新。');
    await drain();
    expect(queued, hasLength(3));
    speaker.finish(queued.last);
    await drain();
    expect(finished, [false, true]);
  });

  test('only playback completion admits the next sentence', () async {
    await session.start('甲。乙。丙。丁。', groupSentences: false);
    await drain();
    expect(queued, hasLength(2));
    for (var i = 0; i < 4; i++) {
      expect(finished, isEmpty);
      speaker.finish(queued[i]);
      await drain();
      expect(queued.length, [3, 4, 4, 4][i]);
    }
    expect(finished, [true]);
    expect(session.highlight.value, isNull);
  });

  test(
    'stop invalidates pending start and stale completion cannot refill',
    () async {
      final start = session.start('甲。乙。丙。', groupSentences: false);
      await session.stop();
      await start;
      await drain();
      expect(queued, isEmpty);
      await session.start('甲。乙。丙。', groupSentences: false);
      await drain();
      expect(queued, hasLength(2));
      await session.start('新。');
      speaker.finish(queued.first);
      await drain();
      expect(queued, hasLength(3));
      expect(finished, isEmpty);
      speaker.finish(queued.last);
      await drain();
      expect(finished, [true]);
    },
  );
}
