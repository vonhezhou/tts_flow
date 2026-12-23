import 'package:tts_flow_flutter_example/reader/reading_book.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tts_flow_flutter_example/reader/reading_progress.dart';
import 'package:tts_flow_flutter_example/reader/sentence_splitter.dart';

void main() {
  test('deep resume retains sentence numbers across forward and backward block boundaries', () async {
    final book = List.generate(1000, (i) => '第$i句。').join('\n');
    final source = SentenceIndex(book);
    final saved = ReadingProgress('book.deep');
    await saved.load(source);
    await saved.save(source.offsetAt(961));
    final index = SentenceIndex(book);
    final loaded = ReadingProgress('book.deep');
    await loaded.load(index);
    expect(loaded.offset, book.indexOf('第961句'));
    expect(index.indexAt(loaded.offset), 961);
    for (final i in [960, 959, 64, 63, 0, 962, 999]) {
      expect(index.offsetAt(i), book.indexOf('第$i句'));
    }
    expect(index.offsetAt(1000), isNull);
    expect(index.restore('12|1|0,12'), isNull);
  });
  test(
    'identical sentence offsets in different chapters update the saved chapter',
    () async {
      final opened = <int>[];
      final book = ReadingBook(
        id: 'book',
        count: 8,
        read: (n) {
          opened.add(n);
          return '章节$n。';
        },
      );
      final progress = ReadingProgress('book');
      final first = await progress.loadBook(book);
      await progress.save(0, chapter: first);
      await progress.save(0, chapter: await book.open(7));
      opened.clear();
      final restored = ReadingProgress('book');
      expect((await restored.loadBook(book)).number, 7);
      expect(opened, [7]);
      expect(restored.offset, 0);
      await restored.save(null);
      expect((await ReadingProgress('book').loadBook(book)).number, 0);
    },
  );
  test('reopening a failed prefetch skips prior audio and resolves whitespace only after recovery', () async {
    var unavailable = true;
    final opened = <int>[];
    final book = ReadingBook(
      id: 'resume',
      count: 3,
      read: (n) {
        opened.add(n);
        if (n == 1 && unavailable) throw StateError('unavailable');
        return ['上一章。', '   ', '  下一章。'][n];
      },
    );
    final initial = ReadingProgress('resume');
    final chapter = await initial.loadBook(book);
    await initial.save(0, chapter: chapter);
    await initial.savePendingChapter(1);
    await expectLater(
      ReadingProgress('resume').loadBook(book),
      throwsStateError,
    );
    unavailable = false;
    final restored = ReadingProgress('resume');
    expect((await restored.loadBook(book)).number, 2);
    expect(restored.offset, 2);
    expect(opened, [0, 1, 1, 2]);
    await restored.save(null);
    expect((await ReadingProgress('resume').loadBook(book)).number, 0);
  });
  const text = '第一句。\n\n🐦飞来了！ 尾声。';
  setUp(() => SharedPreferences.setMockInitialValues({}));
  test(
    'restores only the matching edition and clears after completion',
    () async {
      final index = SentenceIndex(text);
      final written = ReadingProgress('book.1');
      await written.load(index);
      await written.save(index.offsetAt(1));
      await written.save(index.offsetAt(2));
      final fresh = ReadingProgress('book.1');
      await fresh.load(SentenceIndex(text));
      expect(fresh.offset, text.indexOf('尾声'));
      final other = ReadingProgress('book.2');
      await other.load(index);
      expect(other.offset, isNull);
      await fresh.save(null);
      final reopened = ReadingProgress('book.1');
      await reopened.load(index);
      expect(reopened.offset, isNull);
    },
  );
  test(
    'ignores stale positions inside a surrogate pair or outside the text',
    () async {
      for (final offset in [text.indexOf('🐦') + 1, -1, text.length]) {
        SharedPreferences.setMockInitialValues({
          'reader.position.bad': '$offset',
        });
        final position = ReadingProgress('bad');
        await position.load(SentenceIndex(text));
        expect(position.offset, isNull);
      }
    },
  );
}
