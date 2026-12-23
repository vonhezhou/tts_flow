import 'package:flutter_test/flutter_test.dart';
import 'package:tts_flow_flutter_example/reader/reading_request.dart';
import 'package:tts_flow_flutter_example/reader/sentence_splitter.dart';

void main() {
  test(
    'a closing mark at the budget does not create a punctuation-only request',
    () {
      for (final text in ['甲乙丙丁。', '甲乙丙。”', '甲乙🐦！']) {
        final pieces = scanSentences(
          text,
          limit: 4,
        ).map((s) => text.substring(s.startOffset, s.endOffset)).toList();
        expect(pieces.join(), text);
        expect(pieces.last, anyOf('丁。', '丙。”', '🐦！'));
      }
    },
  );

  test('hard splits preserve graphemes, offsets and the original unpunctuated text', () {
    for (final emoji in ['🐦', '👨‍👩‍👧‍👦', 'e\u0301', '🇨🇳']) {
      final text = '${'读' * 159}$emoji${'书' * 321}';
      final requests = planReadingRequests(
        text: text,
        utteranceIdPrefix: 'book',
        groupSentences: false,
      ).toList();
      expect(requests.first.text.length, 159);
      expect(requests[1].text.startsWith(emoji), isTrue);
      expect(requests.map((r) => r.text).join(), text);
      for (final r in requests) {
        expect(r.text.length, lessThanOrEqualTo(160));
        expect(
          text.substring(r.documentStartOffset).startsWith(r.text),
          isTrue,
        );
      }
    }
  });
  test(
    'prefers a clause or paragraph boundary and honors a custom request limit',
    () {
      const text = '甲乙，丙丁戊己庚辛壬癸\n尾声';
      final requests = planReadingRequests(
        text: text,
        utteranceIdPrefix: 'book',
        groupSentences: false,
        maxCharactersPerRequest: 8,
      );
      expect(requests.map((r) => r.text), ['甲乙，', '丙丁戊己庚辛壬癸', '尾声']);
      expect(scanSentences('🐦书', limit: 1).map((s) => s.endOffset), [2, 3]);
    },
  );

  test(
    'resume keeps absolute and local offsets through an unpunctuated tail',
    () {
      const text = '序章。\n\n🐦飞来了！ 尾声';
      final index = SentenceIndex(text);
      final start = index.offsetAt(1)!;
      expect(start, text.indexOf('🐦'));
      final requests = planReadingRequests(
        text: text,
        utteranceIdPrefix: 'book',
        startOffset: start,
        groupSentences: false,
      ).toList();
      expect(requests.map((r) => r.text), ['🐦飞来了！', '尾声']);
      expect(index.indexAt(requests.last.documentStartOffset), 2);
      expect(index.indexAt(start), 1);
      expect(requests.last.sentences.single.startOffset, 0);
      expect(index.offsetAt(3), isNull);
    },
  );

  test('splits Chinese sentence boundaries in UTF-16 source offsets', () {
    final sentences = splitSentences('你好。世界！');

    expect(sentences, hasLength(2));
    expect(sentences[0].startOffset, 0);
    expect(sentences[0].endOffset, 3);
    expect(sentences[1].startOffset, 3);
    expect(sentences[1].endOffset, 6);
  });

  test('request planning retains document and request-local offsets', () {
    const text = 'First sentence. Second sentence. Third sentence.';
    final requests = planReadingRequests(
      text: text,
      utteranceIdPrefix: 'chapter-1',
      maxCharactersPerRequest: 36,
    ).toList();

    expect(requests, hasLength(2));
    final first = requests.first;
    expect(first.text, 'First sentence. Second sentence.');
    expect(first.documentStartOffset, 0);
    expect(first.sentences[1].startOffset, text.indexOf('Second'));
    expect(first.sentences[1].endOffset, text.indexOf('Second sentence.') + 16);

    final second = requests.last;
    expect(second.text, 'Third sentence.');
    expect(second.documentStartOffset, text.indexOf('Third'));
    expect(second.sentences.single.startOffset, 0);
  });
}
