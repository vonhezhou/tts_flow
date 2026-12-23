import 'reading_book.dart';

import 'package:tts_flow_flutter_example/reader/sentence_splitter.dart';

/// A group of book sentences synthesized as one TTS request.
final class ReadingRequest {
  const ReadingRequest({
    this.chapter,
    required this.utteranceId,
    required this.text,
    required this.documentStartOffset,
    required this.sentences,
  });

  /// Business correlation label for this planned portion of text.
  final String utteranceId;
  final ReadingChapter? chapter;
  final String text;
  final int documentStartOffset;
  final List<ReaderSentence> sentences;
}

/// Creates modest request-sized groups while preserving book-text offsets.
Iterable<ReadingRequest> planReadingRequests({
  required String text,
  ReadingChapter? chapter,
  required String utteranceIdPrefix,
  int maxCharactersPerRequest = 160,
  bool groupSentences = true,
  int startOffset = 0,
}) sync* {
  if (maxCharactersPerRequest <= 0) {
    throw ArgumentError.value(
      maxCharactersPerRequest,
      'maxCharactersPerRequest',
      'Must be greater than zero.',
    );
  }

  var requestIndex = 0;
  var groupStart = 0;
  var groupEnd = 0;
  var group = <ReaderSentence>[];

  ReadingRequest commitGroup() {
    final request = ReadingRequest(
      chapter: chapter,
      utteranceId: '$utteranceIdPrefix-${requestIndex++}',
      text: text.substring(groupStart, groupEnd),
      documentStartOffset: groupStart,
      sentences: group,
    );
    group = [];
    return request;
  }

  for (final sentence in scanSentences(
    text,
    startOffset: startOffset,
    limit: maxCharactersPerRequest,
  )) {
    if (group.isNotEmpty &&
        sentence.endOffset - groupStart > maxCharactersPerRequest) {
      yield commitGroup();
    }
    if (group.isEmpty) groupStart = sentence.startOffset;
    groupEnd = sentence.endOffset;
    group.add(
      ReaderSentence(
        startOffset: sentence.startOffset - groupStart,
        endOffset: groupEnd - groupStart,
      ),
    );
    if (!groupSentences) yield commitGroup();
  }
  if (group.isNotEmpty) yield commitGroup();
}
