import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter_example/reader/reading_request.dart';

import 'reading_book.dart';

import 'package:tts_flow_flutter_example/reader/sentence_splitter.dart';

/// The text range currently rendered as active in the reader UI.
final class ReadingHighlight {
  const ReadingHighlight({
    required this.startOffset,
    required this.endOffset,
    required this.requestKey,
    required this.isEstimated,
  });

  final int startOffset;
  final int endOffset;
  final String requestKey;

  /// True when the provider gave no sentence timing and the full request is
  /// highlighted as the documented fallback.
  final bool isEstimated;
}

typedef BackwardSelection = ({ReadingChapter origin, bool last});

/// Connects request-level TTS timing to offsets in a book passage.
final class ReadingSession {
  ReadingSession({
    required this._flow,
    required this._timelineReporter,
    this.onFinished,
    this.book,
  }) {
    _timelineSubscription = _timelineReporter?.playbackPositionEvents.listen(
      _onPlaybackPosition,
    );
    _requestSubscription = _flow.requestEvents.listen(_onRequestEvent);
  }

  final void Function(bool success)? onFinished;
  final ReadingBook? book;
  ReadingChapter? get activeChapter =>
      _requests[highlight.value?.requestKey]?.chapter;
  ReadingChapter? retryChapter;
  bool _failed = false;
  int? _retryOffset;
  int? get retryOffset => _retryOffset;
  final TtsFlow _flow;
  final PlaybackTimelineReporter? _timelineReporter;
  final ValueNotifier<ReadingHighlight?> highlight =
      ValueNotifier<ReadingHighlight?>(null);
  final Map<String, ReadingRequest> _requests = <String, ReadingRequest>{};
  final Map<String, List<TtsSentenceCue>> _cues =
      <String, List<TtsSentenceCue>>{};
  final Map<String, Duration> _positions = <String, Duration>{};
  Iterator<ReadingRequest>? _remaining;
  StreamSubscription<TtsPlaybackPositionEvent>? _timelineSubscription;
  StreamSubscription<TtsRequestEvent>? _requestSubscription;
  var _sessionNumber = 0;
  int? _nextChapter;
  bool _loadingChapter = false;
  (int, Future<ReadingChapter>)? _pendingRead;
  int? _failedChapter;
  int? get failedChapter => _failedChapter;
  int? _pendingResume;
  int? get pendingResume => _pendingResume;
  BackwardSelection? _backFrom;
  bool _retryPaused = false;
  int? _destination;
  int? get destination => _destination;
  final _handles = <String, TtsRequestHandle>{};
  final _sealed = <String>{};
  String? _skipping;

  bool get isPaused => _flow.isSessionPaused;
  Future<void> pause() => _flow.pauseSession();
  Future<void> resume() => _flow.resumeSession();

  bool get supportsPreciseSentenceTiming => _timelineReporter != null;

  Future<void> start(String text, {bool groupSentences = true}) =>
      _start(text, groupSentences, 0, false);

  Future<void> startBook([ReadingChapter? preview]) {
    if (preview != null && preview.number == 0) {
      return _start(preview.text, false, 0, false, chapter: preview);
    }
    return _start('', false, 0, false, openChapter: 0);
  }

  Future<void> retryChapterLoad() {
    final number = _failedChapter;
    if (number == null) throw StateError('No failed chapter.');
    return _start(
      '',
      false,
      0,
      _retryPaused,
      openChapter: number,
      backFrom: _backFrom,
    );
  }

  Future<void> selectChapter(int number, {BackwardSelection? backFrom}) async {
    RangeError.checkValueInInterval(number, 0, book!.count - 1);
    // 向前跨章时优先复用已排队的首句。回到上一章时选中最后一句。
    if (backFrom == null && _requests.length == 2) {
      final next = _requests.values.last;
      final chapter = next.chapter;
      if (chapter != null &&
          chapter.number == number &&
          next.documentStartOffset == chapter.sentences.offsetAt(0)) {
        return jumpToOffset(
          chapter.text,
          next.documentStartOffset,
          chapter: chapter,
          groupSentences: false,
        );
      }
    }
    await _start(
      '',
      false,
      0,
      isPaused,
      openChapter: number,
      backFrom: backFrom,
    );
  }

  Future<void> jumpTo(
    String text,
    int index, {
    required bool groupSentences,
  }) async {
    final offset = SentenceIndex(text).offsetAt(index);
    if (offset == null) throw RangeError.value(index);
    await jumpToOffset(text, offset, groupSentences: groupSentences);
  }

  Future<void> jumpToOffset(
    String text,
    int offset, {
    ReadingChapter? chapter,
    required bool groupSentences,
  }) async {
    final key = highlight.value?.requestKey;
    final handle = _handles[key];
    // 当前句已封口且下一请求正好从目标处开始时，保留已提交的音频。
    if (!isPaused &&
        handle != null &&
        handle.hasActivePlayback &&
        _sealed.contains(key) &&
        _requests.keys.first == key &&
        _requests.length == 2 &&
        _requests.values.last.chapter?.number == chapter?.number &&
        _requests.values.last.documentStartOffset == offset) {
      _skipping = key;
      try {
        await handle.stopPlayback();
      } catch (_) {
        if (_skipping == key) _skipping = null;
        rethrow;
      }
      return;
    }
    await _start(text, groupSentences, offset, isPaused, chapter: chapter);
  }

  Future<void> _start(
    String text,
    bool groupSentences,
    int offset,
    bool paused, {
    int? openChapter,
    BackwardSelection? backFrom,
    ReadingChapter? chapter,
  }) async {
    final generation = ++_sessionNumber;
    if (_pendingRead?.$1 != openChapter) _pendingRead = null;
    await _reset();
    if (generation != _sessionNumber) return;
    if (paused) {
      await _flow.pauseSession();
      if (generation != _sessionNumber) return;
    }
    _failed = false;
    if (chapter != null) {
      _planChapter(chapter, offset);
    } else if (openChapter != null) {
      _nextChapter = openChapter;
      _destination = openChapter;
      _backFrom = backFrom;
    } else {
      _remaining = planReadingRequests(
        text: text,
        utteranceIdPrefix: 'reader-$generation',
        groupSentences: groupSentences,
        startOffset: offset,
      ).iterator;
    }
    _fillWindow();
    if (_requests.isEmpty) {
      _finishIfIdle();
    } else if (paused) {
      _showPausedSelection();
    }
  }

  void _showPausedSelection() {
    final first = _requests.values.first;
    _setHighlight(
      ReadingHighlight(
        requestKey: _requests.keys.first,
        startOffset: first.documentStartOffset,
        endOffset: first.documentStartOffset + first.sentences.first.endOffset,
        isEstimated: true,
      ),
    );
  }

  void _planChapter(ReadingChapter chapter, int offset) {
    _remaining = planReadingRequests(
      text: chapter.text,
      chapter: chapter,
      utteranceIdPrefix: 'reader-$_sessionNumber-${chapter.number}',
      groupSentences: false,
      startOffset: offset,
    ).iterator;
    _nextChapter = chapter.number + 1 < book!.count ? chapter.number + 1 : null;
  }

  // 用户主动选择正在预取的章节时，共享读取，但分别检查会话是否仍然有效。
  Future<ReadingChapter> _readChapter(int number) async {
    final pending = _pendingRead;
    if (pending != null && pending.$1 == number) return pending.$2;
    final read = book!.open(number);
    _pendingRead = (number, read);
    try {
      return await read;
    } finally {
      if (identical(_pendingRead?.$2, read)) _pendingRead = null;
    }
  }

  // 读取期间允许当前章播完。停止或跳转后，迟到的结果不能填入新会话。
  Future<void> _loadChapter(int number, int generation) async {
    _loadingChapter = true;
    try {
      var chapter = await _readChapter(number);
      if (generation != _sessionNumber || _failed) return;
      var offset = 0;
      final back = _backFrom;
      if (back != null) {
        while (chapter.text.trim().isEmpty && number > 0) {
          number--;
          chapter = await _readChapter(number);
          if (generation != _sessionNumber || _failed) return;
        }
        if (chapter.text.trim().isEmpty) {
          chapter = back.origin;
        } else if (back.last) {
          offset = scanSentences(chapter.text).last.startOffset;
        }
        _backFrom = null;
      }
      _planChapter(chapter, offset);
    } catch (_) {
      if (generation != _sessionNumber || _failed) return;
      _failedChapter = number;
      if (_destination == null && _backFrom == null) _pendingResume = number;
      _retryPaused = _requests.isEmpty && isPaused;
      _failed = true;
    }
    _loadingChapter = false;
    final empty = _requests.isEmpty;
    if (!_failed) _fillWindow();
    if (_failed) _destination = null;
    if (empty && isPaused && _requests.isNotEmpty) _showPausedSelection();
    _finishIfIdle();
  }

  void _finishIfIdle() {
    if (_requests.isNotEmpty) return;
    highlight.value = null;
    if (!_loadingChapter) onFinished?.call(!_failed);
  }

  // 只有窗口出现空位才读取下章，章末与下一章首句共用同一播放队列。
  void _fillWindow() {
    if (_loadingChapter) return;
    while (_requests.length < 2) {
      final remaining = _remaining;
      if (remaining == null || !remaining.moveNext()) {
        _remaining = null;
        final next = _nextChapter;
        _nextChapter = null;
        if (next != null) unawaited(_loadChapter(next, _sessionNumber));
        return;
      }
      final request = remaining.current;
      final handle = _flow.speak(
        request.text,
        utteranceId: request.utteranceId,
      );
      _requests[handle.requestKey] = request;
      _handles[handle.requestKey] = handle;
    }
  }

  Future<void> stop() {
    _sessionNumber++;
    _pendingRead = null;
    return _reset();
  }

  Future<void> _reset() {
    _remaining = null;
    _loadingChapter = false;
    _nextChapter = null;
    _failedChapter = null;
    _pendingResume = null;
    _destination = null;
    _backFrom = null;
    _retryPaused = false;
    _retryOffset = null;
    retryChapter = null;
    _requests.clear();
    _handles.clear();
    _sealed.clear();
    _skipping = null;
    _cues.clear();
    _positions.clear();
    highlight.value = null;
    return _flow.stopSession();
  }

  void _storeCues(TtsSentenceCueChunk chunk) {
    if (!_requests.containsKey(chunk.requestKey)) return;
    final cues = _cues.putIfAbsent(chunk.requestKey, () => <TtsSentenceCue>[]);
    cues
      ..addAll(chunk.cues)
      ..sort((a, b) => a.audioStart.compareTo(b.audioStart));
    final currentPosition = _positions[chunk.requestKey];
    if (currentPosition != null) {
      _updateHighlight(chunk.requestKey, currentPosition);
    }
  }

  void _onPlaybackPosition(TtsPlaybackPositionEvent event) {
    if (!_requests.containsKey(event.requestKey)) {
      return;
    }
    _positions[event.requestKey] = event.position;
    _updateHighlight(event.requestKey, event.position);
  }

  void _onRequestEvent(TtsRequestEvent event) {
    final key = event.requestKey;
    final request = _requests[key];
    if (request == null) return;
    switch (event.type) {
      case TtsRequestEventType.requestSynthesisCompleted:
        _sealed.add(key);
        return;
      case TtsRequestEventType.requestChunkReceived:
        final chunk = event.chunk;
        if (chunk is TtsSentenceCueChunk) _storeCues(chunk);
        return;
      case TtsRequestEventType.requestPlaybackCompleted:
      case TtsRequestEventType.requestPlaybackFailed:
      case TtsRequestEventType.requestSynthesisFailed:
      case TtsRequestEventType.requestCanceled:
      case TtsRequestEventType.requestSynthesisStopped:
      case TtsRequestEventType.requestPlaybackStopped:
        // 预取时合成可能早已结束。仅在最后一段播放终止后清空整篇高亮。
        if (event.type == TtsRequestEventType.requestSynthesisFailed &&
            (event.error?.code == TtsErrorCode.networkError ||
                event.error?.code == TtsErrorCode.timeout)) {
          _failedChapter = null;
          if (_retryOffset == null) retryChapter = request.chapter;
          _retryOffset ??= request.documentStartOffset;
        }
        final skipped =
            _skipping == key &&
            event.type == TtsRequestEventType.requestPlaybackStopped;
        if (_skipping == key) _skipping = null;
        if (event.type != TtsRequestEventType.requestPlaybackCompleted &&
            !skipped) {
          _pendingResume = null;
        }
        _failed |=
            !skipped &&
            event.type != TtsRequestEventType.requestPlaybackCompleted;
        _handles.remove(key);
        _sealed.remove(key);
        if (skipped && highlight.value?.requestKey == key) {
          highlight.value = null;
        }
        _requests.remove(key);
        _positions.remove(key);
        _cues.remove(key);
        if (_failed) {
          _loadingChapter = false;
          _nextChapter = null;
          _remaining = null;
        } else {
          _fillWindow();
        }
        _finishIfIdle();
        return;
      case TtsRequestEventType.requestStarted:
        if (_timelineReporter != null) return;
      default:
        return;
    }
    _setHighlight(
      ReadingHighlight(
        requestKey: event.requestKey,
        startOffset: request.documentStartOffset,
        endOffset: request.documentStartOffset + request.text.length,
        isEstimated: true,
      ),
    );
  }

  void _updateHighlight(String requestKey, Duration position) {
    final request = _requests[requestKey];
    if (request == null) {
      return;
    }
    final cues = _cues[requestKey];
    if (cues == null || cues.isEmpty) {
      _setHighlight(
        ReadingHighlight(
          requestKey: requestKey,
          startOffset: request.documentStartOffset,
          endOffset: request.documentStartOffset + request.text.length,
          isEstimated: true,
        ),
      );
      return;
    }

    TtsSentenceCue? selected;
    for (final cue in cues) {
      if (cue.audioStart > position) {
        break;
      }
      selected = cue;
    }
    if (selected == null) {
      return;
    }
    _setHighlight(
      ReadingHighlight(
        requestKey: requestKey,
        startOffset: request.documentStartOffset + selected.startOffset,
        endOffset: request.documentStartOffset + selected.endOffset,
        isEstimated: false,
      ),
    );
  }

  void _setHighlight(ReadingHighlight next) {
    final current = highlight.value;
    if (current?.requestKey == next.requestKey &&
        current?.startOffset == next.startOffset &&
        current?.endOffset == next.endOffset &&
        current?.isEstimated == next.isEstimated) {
      return;
    }
    _destination = null;
    highlight.value = next;
  }

  Future<void> dispose() async {
    await stop();
    await _timelineSubscription?.cancel();
    await _requestSubscription?.cancel();
    highlight.dispose();
  }
}
