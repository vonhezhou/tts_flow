import 'dart:async';

import 'sentence_splitter.dart';

/// 由宿主提供当前版本的章节，序号从零开始。文件等慢速来源应异步返回。
final class ReadingBook {
  const ReadingBook({required this.id, required this.count, required this.read})
    : assert(count > 0);
  final String id;
  final int count;
  final FutureOr<String> Function(int) read;

  Future<ReadingChapter> open(int number) async {
    RangeError.checkValueInInterval(number, 0, count - 1);
    return ReadingChapter(number, await read(number));
  }
}

final class ReadingChapter {
  ReadingChapter(this.number, this.text);
  final int number;
  final String text;
  late final sentences = SentenceIndex(text);
}

const sampleBook = ReadingBook(id: 'chapters.v1', count: 3, read: _read);
String _read(int number) => switch (number) {
  0 => '雨停了。小鸟在窗前唱起了歌。',
  1 => '我打开窗户。阳光照在桌上。',
  _ => '新的一天开始了。',
};
