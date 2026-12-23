import 'package:shared_preferences/shared_preferences.dart';

import 'sentence_splitter.dart';
import 'reading_book.dart';

/// 由调用方为每个正文版本分配独立标识，不保存原文或音频。
final class ReadingProgress {
  ReadingProgress(String id) : _key = 'reader.position.$id';
  final String _key;
  SharedPreferences? _preferences;
  late SentenceIndex _sentences;
  int? _chapter;
  int? _offset;
  int? get offset => _offset;

  Future<void> load(SentenceIndex sentences) async {
    _sentences = sentences;
    try {
      final prefs = _preferences = await SharedPreferences.getInstance();
      _offset = sentences.restore(prefs.getString(_key));
    } catch (_) {
      // 存储不可用时仍允许本次会话继续阅读。
    }
  }

  Future<ReadingChapter> loadBook(ReadingBook book) async {
    String? saved;
    try {
      final prefs = _preferences = await SharedPreferences.getInstance();
      saved = prefs.getString(_key);
    } catch (_) {
      // 无法使用本地进度时仍可从头朗读。
    }
    final separator = saved?.indexOf(':') ?? -1;
    if (saved != null && separator > 0) {
      final number = int.tryParse(saved.substring(0, separator));
      if (number != null && number >= 0 && number < book.count) {
        final position = saved.substring(separator + 1);
        if (position == 'pending') {
          // 上次只知道下一章的章号。读取成功后才知道开头空白和空章的位置。
          for (var i = number; i < book.count; i++) {
            final chapter = await book.open(i);
            final start = chapter.sentences.offsetAt(0);
            if (start == null) continue;
            await save(start, chapter: chapter);
            return chapter;
          }
          _chapter = number;
          await save(null);
          return book.open(0);
        }
        final chapter = await book.open(number);
        _offset = chapter.sentences.restore(position);
        if (_offset != null) {
          _chapter = number;
          return chapter;
        }
      }
    }
    return book.open(0);
  }

  // 仅在前章自然播完后调用，提前预取失败不能覆盖正听到的句子。
  Future<void> savePendingChapter(int number) async {
    _chapter = number;
    _offset = null;
    try {
      await _preferences?.setString(_key, '$number:pending');
    } catch (_) {
      // 存储不可用时，页面内仍可重试。
    }
  }

  Future<void> save(int? offset, {ReadingChapter? chapter}) async {
    if (offset == _offset && chapter?.number == _chapter) return;
    _chapter = chapter?.number;
    _offset = offset;
    final prefs = _preferences;
    if (prefs == null) return;
    try {
      if (offset == null) {
        await prefs.remove(_key);
      } else {
        final saved = chapter == null
            ? _sentences.bookmark(offset)
            : '${chapter.number}:${chapter.sentences.bookmark(offset)}';
        await prefs.setString(_key, saved);
      }
    } catch (_) {
      // 写入失败时保留内存中的阅读位置。
    }
  }
}
