import 'package:flutter/widgets.dart' show CharacterRange;

/// A sentence in book-text coordinates.
///
/// Offsets are Dart UTF-16 code-unit offsets and use the half-open form
/// `[startOffset, endOffset)` so they can be used directly by Flutter text.
final class ReaderSentence {
  const ReaderSentence({required this.startOffset, required this.endOffset});

  final int startOffset;
  final int endOffset;
}

/// Lightweight sentence splitting for the reader demo.
///
/// A production reader may replace this with its book-format-aware tokenizer;
/// the important contract is preserving source offsets rather than the exact
/// punctuation policy.
List<ReaderSentence> splitSentences(String text) =>
    scanSentences(text).toList();

/// 每次只检查一个请求能容纳的文本，避免在无标点章节中反复扫描余下全文。
Iterable<ReaderSentence> scanSentences(
  String text, {
  int startOffset = 0,
  int limit = 160,
}) sync* {
  if (limit <= 0) throw RangeError.value(limit);
  final stop = RegExp(r'[。！？.!?]+[”’"]*|[\r\n]+');
  final trailing = RegExp(r'[。！？.!?”’"]');
  final soft = RegExp(r'[，,；;、：:\s]');
  final space = RegExp(r'\s');
  var start = startOffset;
  while (start < text.length) {
    while (start < text.length && space.hasMatch(text[start])) {
      start =
          text.length -
          CharacterRange.at(text, start, start + 1).stringAfterLength;
    }
    if (start == text.length) break;
    var end = (start + limit).clamp(0, text.length);
    if (end < text.length) {
      final boundary = CharacterRange.at(text, end);
      end = boundary.stringBeforeLength;
      // 单个字素超过预算时仍须保持完整，并保证每轮前进。
      if (end <= start) end = text.length - boundary.stringAfterLength;
    }
    // 预算恰好落在句末标点前或引号中间时，给下一块留下完整的末字。
    if (end < text.length && trailing.hasMatch(text[end])) {
      var mark = end;
      while (mark > start && trailing.hasMatch(text[mark - 1])) {
        mark--;
      }
      if (mark > start) {
        final previous = CharacterRange.at(text, mark - 1).stringBeforeLength;
        if (previous > start) end = previous;
      }
    }
    final window = text.substring(start, end);
    final match = stop.firstMatch(window);
    if (match != null) {
      final cut =
          start +
          (match[0]!.startsWith(RegExp(r'[\r\n]')) ? match.start : match.end);
      end = text.length - CharacterRange.at(text, cut).stringAfterLength;
    } else if (end < text.length) {
      final split = window.lastIndexOf(soft);
      if (split > 0) {
        end =
            text.length -
            CharacterRange.at(text, start + split + 1).stringAfterLength;
      }
    }
    yield ReaderSentence(startOffset: start, endOffset: end);
    start = end;
  }
}

/// 每 64 句保存一个锚点。重启或向前跨块时，从最近锚点重建局部索引。
final class SentenceIndex {
  SentenceIndex(this._text);
  final String _text;
  static const _stride = 64;
  final _anchors = <int>[];
  final _starts = <int>[];
  int _base = 0;
  late Iterator<ReaderSentence> _source = scanSentences(_text).iterator;

  void _seek(int block) {
    _base = block * _stride;
    _starts.clear();
    _source = scanSentences(_text, startOffset: _anchors[block]).iterator;
  }

  int? offsetAt(int index) {
    if (index < 0) return null;
    final block = index ~/ _stride;
    if (block < _anchors.length && block != _base ~/ _stride) _seek(block);
    while (_base + _starts.length <= index) {
      if (!_source.moveNext()) return null;
      if (_starts.length == _stride) {
        _base += _stride;
        _starts.clear();
      }
      final start = _source.current.startOffset;
      if (_starts.isEmpty && _anchors.length == _base ~/ _stride) {
        _anchors.add(start);
      }
      _starts.add(start);
    }
    return _starts[index - _base];
  }

  int indexAt(int? offset) {
    if (offset == null || offset < 0 || offset >= _text.length) return -1;
    var low = 0;
    var high = _anchors.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (_anchors[mid] <= offset) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    var index = low == 0 ? 0 : (low - 1) * _stride;
    while (true) {
      final start = offsetAt(index);
      if (start == null || start > offset) return -1;
      if (start == offset) return index;
      index++;
    }
  }

  String bookmark(int offset) {
    if (indexAt(offset) < 0) throw RangeError.value(offset);
    if (_anchors.length < 2) return '$offset';
    return '$offset|${_text.length}|${_anchors.join(",")}';
  }

  int? restore(String? value) {
    if (value == null) return null;
    final parts = value.split('|');
    final offset = int.tryParse(parts.first);
    if (offset == null || offset < 0 || offset >= _text.length) return null;
    if (parts.length == 3 &&
        int.tryParse(parts[1]) == _text.length &&
        _anchors.isEmpty) {
      final saved = <int>[];
      for (final raw in parts.last.split(',')) {
        final start = int.tryParse(raw);
        if (start == null ||
            start < 0 ||
            start >= _text.length ||
            (saved.isNotEmpty && start - saved.last < _stride) ||
            CharacterRange.at(_text, start).stringBeforeLength != start) {
          return null;
        }
        saved.add(start);
      }
      if (saved.isEmpty ||
          saved.first != scanSentences(_text).firstOrNull?.startOffset) {
        return null;
      }
      _anchors.addAll(saved);
    } else if (parts.length != 1) {
      return null;
    }
    return indexAt(offset) < 0 ? null : offset;
  }
}
