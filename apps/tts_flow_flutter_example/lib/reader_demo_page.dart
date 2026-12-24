import 'dart:async';

import 'package:flutter/material.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart'
    show AudioBufferLimits;
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter/tts_flow_flutter.dart';

import 'example_ui.dart';
import 'playback_ready.dart';
import 'reader/demo_sentence_cue_engine.dart';
import 'reader/mimo_reader_engine.dart';
import 'reader/reading_progress.dart';
import 'reader/reading_book.dart';
import 'reader/reading_session.dart';
import 'reader/sentence_splitter.dart';

const _demoPassage =
    'The rain stopped before sunrise. A small bird landed on the window. '
    'The city slowly began another quiet morning. '
    'A baker unlocked the shop and carried warm bread to the counter.';

const _mimoPassage = '清晨，阳光穿过窗帘，落在书桌上。一只鸟飞过窗前，停在树枝上。我翻开书。';

class ReaderDemoPage extends StatefulWidget {
  const ReaderDemoPage({
    super.key,
    this.mimoApiKey = '',
    this.createEngine,
    this.mimoPassage = _mimoPassage,
    this.progressId,
    this.book,
  });

  final MimoReaderEngine Function()? createEngine;

  final String mimoApiKey;
  final String mimoPassage;
  final String? progressId;
  final ReadingBook? book;

  @override
  State<ReaderDemoPage> createState() => _ReaderDemoPageState();
}

class _ReaderDemoPageState extends State<ReaderDemoPage> {
  bool get _online =>
      widget.mimoApiKey.isNotEmpty || widget.createEngine != null;
  ReadingChapter? _chapter;
  String get _passage =>
      _chapter?.text ?? (_online ? widget.mimoPassage : _demoPassage);

  // MiMo 的 160 ms 首包会留一个采样作结束标记，等后续 PCM 或封口再起播。
  // 水位按可播时长判断，首包较大或音频已预取时仍可直接播放。
  late final _backend = StreamAudioOutput(
    buffers: _online
        ? AudioBufferLimits(startupWatermark: const Duration(milliseconds: 160))
        : null,
  );
  TtsFlow? _flow;
  ReadingSession? _readingSession;
  var _reading = false;
  var _busy = false;
  int _command = 0;
  Timer? _jumpTimer;
  int? _target;

  void _cancelJump() {
    _jumpTimer?.cancel();
    _jumpTimer = null;
    _target = null;
  }

  late final _singleIndex = SentenceIndex(_passage);
  SentenceIndex get _sentences => _chapter?.sentences ?? _singleIndex;
  ReadingProgress? _progress;
  final _viewport = GlobalKey();
  bool get _long => _passage.length > 512;
  void _remember() {
    final offset = _readingSession?.highlight.value?.startOffset;
    if (offset == null) return;
    final chapter = _readingSession?.activeChapter;
    if (chapter != null && chapter != _chapter) {
      _cancelJump();
      setState(() => _chapter = chapter);
    }
    unawaited(_progress?.save(offset, chapter: chapter));
    if (_long) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final view = _viewport.currentContext;
        if (view != null &&
            _readingSession?.highlight.value?.startOffset == offset) {
          unawaited(Scrollable.ensureVisible(view, alignment: 0.15));
        }
      });
    }
  }

  bool _previewFailed = false;
  var _status = 'Preparing reader demo…';

  @override
  void initState() {
    super.initState();
    unawaited(_initialize());
  }

  @override
  void dispose() {
    _cancelJump();
    _readingSession?.highlight.removeListener(_remember);
    unawaited(_releaseReader());
    super.dispose();
  }

  Future<void> _releaseReader() async {
    try {
      await _readingSession?.dispose();
    } finally {
      await _flow?.dispose();
    }
  }

  Future<void> _initialize() async {
    final book = widget.book;
    if (book != null) {
      _progress = ReadingProgress('book.${book.id}');
      try {
        _chapter = await _progress!.loadBook(book);
      } catch (_) {
        if (mounted) {
          setState(() {
            _previewFailed = true;
            _status = 'Chapter unavailable.';
          });
        }
        return;
      }
      if (!mounted) return;
    }
    final flow = TtsFlow(
      engine: _online
          ? widget.createEngine?.call() ??
                MimoReaderEngine(apiKey: widget.mimoApiKey)
          : DemoSentenceCueEngine(),
      defaultOutput: _backend,
      config: TtsFlowConfig(
        openPcmPlaybackEarly:
            _online &&
            const bool.fromEnvironment('MIMO_EARLY_PCM', defaultValue: true),
      ),
    );
    try {
      await flow.init();
    } catch (_) {
      await flow.dispose();
      if (mounted) setState(() => _status = 'Failed to initialize TtsFlow.');
      return;
    }
    final id =
        widget.progressId ??
        (!_online
            ? 'sample.v1'
            : widget.createEngine == null && _passage == _mimoPassage
            ? 'mimo.v1'
            : null);
    if (book == null && id != null) {
      _progress = ReadingProgress(id);
      await _progress!.load(_sentences);
    }
    final session = ReadingSession(
      flow: flow,
      timelineReporter: _backend,
      book: book,
      onFinished: (success) {
        if (!mounted) return;
        final retryChapter = _readingSession?.retryChapter;
        if (retryChapter != null) _chapter = retryChapter;
        final pending = _readingSession?.pendingResume;
        if (!success && pending != null) {
          unawaited(_progress?.savePendingChapter(pending));
        } else if (success || _readingSession?.retryOffset != null) {
          unawaited(
            _progress?.save(
              success ? null : _readingSession?.retryOffset,
              chapter: success ? null : retryChapter,
            ),
          );
        }
        setState(() {
          _reading = false;
          _cancelJump();
          _status = success
              ? 'Reading completed.'
              : _readingSession?.failedChapter != null
              ? 'Could not load chapter ${_readingSession!.failedChapter! + 1}.'
              : _readingSession?.retryOffset != null
              ? 'Network interrupted. Retry from the failed sentence.'
              : 'Reading failed.';
        });
      },
    );
    if (!mounted) {
      await session.dispose();
      await flow.dispose();
      return;
    }
    PlaybackReady(flow, _backend, reader: true).dispatch(context);
    final engine = flow.engine;
    if (engine is MimoReaderEngine &&
        const bool.fromEnvironment('MIMO_PRECONNECT', defaultValue: true)) {
      engine.prepare();
    }
    setState(() {
      _flow = flow;
      _readingSession = session;
      session.highlight.addListener(_remember);
      _status = _online
          ? 'MiMo is ready. Each sentence is sent when reading starts or advances.'
          : session.supportsPreciseSentenceTiming
          ? 'Ready: sentence timing is supplied by the demo provider.'
          : 'Ready: this backend has no playback timeline.';
    });
  }

  Future<void> _run(Future<void> Function() action, {bool stop = false}) async {
    if (_busy && !stop) return;
    _cancelJump();
    final command = ++_command;
    setState(() {
      _busy = true;
      _reading = !stop;
      _status = stop ? 'Stopping…' : 'Updating playback…';
    });
    try {
      await action();
      if (!mounted || command != _command) return;
      if (stop) {
        _status = 'Reading stopped.';
      } else if (_reading) {
        _status = _readingSession!.isPaused ? 'Reading paused.' : 'Reading…';
      }
    } catch (_) {
      if (!mounted || command != _command) return;
      _status = 'Playback control failed. Stop or restart reading.';
    } finally {
      if (mounted && command == _command) setState(() => _busy = false);
    }
  }

  Widget _controls(ReadingSession session, ReadingHighlight? highlight) {
    final index = _target ?? _sentences.indexAt(highlight?.startOffset);
    final enabled = _reading && !_busy;
    final retry = session.retryOffset;
    final resume = _progress?.offset;
    final failed = session.failedChapter;
    final chapterNumber = session.destination ?? _chapter?.number;
    final previous = chapterNumber != null && chapterNumber > 0;
    final next =
        chapterNumber != null && chapterNumber + 1 < widget.book!.count;
    void select(int number, {bool last = false}) {
      unawaited(
        _run(
          () => session.selectChapter(
            number,
            backFrom: number < chapterNumber!
                ? (origin: _chapter!, last: last)
                : null,
          ),
        ),
      );
    }

    void jump(int target) {
      _jumpTimer?.cancel();
      setState(() => _target = target);
      // 短时间的连点只提交最终目标，避免反复关闭设备和发起中间句合成。
      _jumpTimer = Timer(const Duration(milliseconds: 120), () {
        if (!mounted || !_reading) return;
        final active = session.highlight.value;
        if (active?.startOffset == _sentences.offsetAt(target)) {
          setState(_cancelJump);
          return;
        }
        unawaited(
          _run(
            () => session.jumpToOffset(
              _passage,
              _sentences.offsetAt(target)!,
              chapter: _chapter,
              groupSentences: !_online && _chapter == null,
            ),
          ),
        );
      });
    }

    return Wrap(
      spacing: 10,
      runSpacing: 10,
      children: [
        if (!_reading && failed != null)
          FilledButton.icon(
            onPressed: _busy ? null : () => _run(session.retryChapterLoad),
            icon: const Icon(Icons.refresh),
            label: Text('Retry chapter ${failed + 1}'),
          ),
        if (!_reading && failed == null && retry == null && resume != null)
          FilledButton.icon(
            onPressed: _busy
                ? null
                : () => _run(
                    () => session.jumpToOffset(
                      _passage,
                      resume,
                      chapter: _chapter,
                      groupSentences: !_online && _chapter == null,
                    ),
                  ),
            icon: const Icon(Icons.bookmark_outline),
            label: Text(
              'Continue from sentence ${_sentences.indexAt(resume) + 1}',
            ),
          ),
        if (!_reading && retry != null)
          FilledButton.icon(
            onPressed: _busy
                ? null
                : () => _run(
                    () => session.jumpToOffset(
                      _passage,
                      retry,
                      chapter: _chapter,
                      groupSentences: !_online && _chapter == null,
                    ),
                  ),
            icon: const Icon(Icons.refresh),
            label: const Text('Retry sentence'),
          ),
        FilledButton.icon(
          onPressed: _busy
              ? null
              : () => _run(
                  () => widget.book == null
                      ? session.start(_passage, groupSentences: !_online)
                      : session.startBook(_chapter),
                ),
          icon: const Icon(Icons.play_arrow_rounded),
          label: const Text('Read passage'),
        ),
        OutlinedButton.icon(
          onPressed: enabled
              ? () => _run(session.isPaused ? session.resume : session.pause)
              : null,
          icon: Icon(
            session.isPaused ? Icons.play_arrow_rounded : Icons.pause_rounded,
          ),
          label: Text(session.isPaused ? 'Resume reading' : 'Pause reading'),
        ),
        IconButton(
          tooltip: 'Previous sentence',
          onPressed: !enabled
              ? null
              : index > 0
              ? () => jump(index - 1)
              : index == 0 && previous
              ? () => select(chapterNumber - 1, last: true)
              : null,
          icon: const Icon(Icons.skip_previous_rounded),
        ),
        IconButton(
          tooltip: 'Next sentence',
          onPressed:
              enabled && index >= 0 && _sentences.offsetAt(index + 1) != null
              ? () => jump(index + 1)
              : enabled && index >= 0 && next
              ? () => select(chapterNumber + 1)
              : null,
          icon: const Icon(Icons.skip_next_rounded),
        ),
        if (chapterNumber != null) ...[
          IconButton(
            tooltip: 'Previous chapter',
            onPressed: enabled && previous
                ? () => select(chapterNumber - 1)
                : null,
            icon: const Icon(Icons.first_page),
          ),
          IconButton(
            tooltip: 'Next chapter',
            onPressed: enabled && next ? () => select(chapterNumber + 1) : null,
            icon: const Icon(Icons.last_page),
          ),
        ],
        OutlinedButton.icon(
          onPressed: _reading ? () => _run(session.stop, stop: true) : null,
          icon: const Icon(Icons.stop_rounded),
          label: const Text('Stop'),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final session = _readingSession;
    final theme = Theme.of(context);
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 40),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Follow every sentence.',
                style: theme.textTheme.headlineSmall,
              ),
              const SizedBox(height: 8),
              Text(
                _online
                    ? widget.book != null
                          ? 'Read passage sends chapters to Xiaomi MiMo, one sentence per request.'
                          : 'Read passage sends this text to Xiaomi MiMo, one sentence per request.'
                    : 'A reading demo with playback-synchronized highlighting.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 28),
              ExampleSection(
                title: _chapter != null
                    ? 'Chapter ${_chapter!.number + 1} / ${widget.book!.count}'
                    : _online
                    ? '清晨 · MiMo'
                    : 'Morning, after the rain',
                icon: Icons.menu_book_rounded,
                child: session == null
                    ? Padding(
                        padding: const EdgeInsets.symmetric(vertical: 48),
                        child: Center(
                          child: _previewFailed
                              ? OutlinedButton(
                                  onPressed: () {
                                    setState(() {
                                      _previewFailed = false;
                                      _status = 'Loading chapter…';
                                    });
                                    unawaited(_initialize());
                                  },
                                  child: const Text('Retry opening chapter'),
                                )
                              : Text(_status),
                        ),
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const SizedBox(height: 12),
                          ValueListenableBuilder<ReadingHighlight?>(
                            valueListenable: session.highlight,
                            builder: (context, highlight, _) =>
                                _buildPassage(context, highlight),
                          ),
                          const SizedBox(height: 32),
                          Divider(color: theme.colorScheme.outlineVariant),
                          const SizedBox(height: 16),
                          ValueListenableBuilder<ReadingHighlight?>(
                            valueListenable: session.highlight,
                            builder: (context, highlight, _) =>
                                _controls(session, highlight),
                          ),
                        ],
                      ),
              ),
              const SizedBox(height: 20),
              ExampleSection(
                title: 'Reading status',
                icon: Icons.schedule_rounded,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _target == null
                          ? _status
                          : 'Go to sentence ${_target! + 1}…',
                      style: theme.textTheme.bodyMedium,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'The demo engine emits sentence cues. Providers without '
                      'timing fall back to highlighting the request group.',
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPassage(BuildContext context, ReadingHighlight? highlight) {
    final start = _long
        ? (highlight?.startOffset ?? _progress?.offset ?? 0)
        : 0;
    var end = _passage.length;
    if (_long) {
      // 只排版当前句和后续上下文，窗口始终以句首为起点。
      end = highlight?.endOffset ?? start;
      for (final part in scanSentences(_passage, startOffset: start).take(6)) {
        if (part.endOffset - start > 512 && end > start) break;
        end = part.endOffset;
      }
    }
    final text = Text.rich(
      _passageSpan(context, highlight, start, end),
      key: const ValueKey('reader-passage'),
      style: Theme.of(context).textTheme.headlineSmall?.copyWith(
        height: 1.9,
        fontWeight: FontWeight.w400,
        letterSpacing: 0,
      ),
    );
    if (!_long) return text;
    return SizedBox(
      key: _viewport,
      height: 220,
      width: double.infinity,
      child: SingleChildScrollView(
        key: ValueKey(start),
        primary: false,
        child: text,
      ),
    );
  }

  TextSpan _passageSpan(
    BuildContext context,
    ReadingHighlight? highlight,
    int start,
    int end,
  ) {
    if (highlight == null) {
      return TextSpan(text: _passage.substring(start, end));
    }
    final activeStyle = TextStyle(
      backgroundColor: Theme.of(context).colorScheme.primary
          .withValues(alpha: 0.18),
      color: Theme.of(context).colorScheme.primary,
      fontWeight: FontWeight.w700,
    );
    return TextSpan(
      children: [
        TextSpan(text: _passage.substring(start, highlight.startOffset)),
        TextSpan(
          text: _passage.substring(highlight.startOffset, highlight.endOffset),
          style: activeStyle,
        ),
        TextSpan(text: _passage.substring(highlight.endOffset, end)),
      ],
    );
  }
}
