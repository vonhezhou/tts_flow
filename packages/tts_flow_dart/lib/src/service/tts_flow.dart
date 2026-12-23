import 'dart:async';
import 'dart:collection';

import 'package:characters/characters.dart';
import 'package:meta/meta.dart';
import 'package:tts_flow_dart/src/core/audio_spec.dart';
import 'package:tts_flow_dart/src/core/tts_chunk.dart';
import 'package:tts_flow_dart/src/core/tts_engine.dart';
import 'package:tts_flow_dart/src/core/tts_errors.dart';
import 'package:tts_flow_dart/src/core/tts_flow_config.dart';
import 'package:tts_flow_dart/src/core/tts_output.dart';
import 'package:tts_flow_dart/src/core/tts_policy.dart';
import 'package:tts_flow_dart/src/core/tts_request.dart';
import 'package:tts_flow_dart/src/core/tts_request_handle.dart';
import 'package:tts_flow_dart/src/core/tts_synthesis_result.dart';
import 'package:tts_flow_dart/src/core/tts_voice.dart';
import 'package:tts_flow_dart/src/output/session_playback.dart';
import 'package:tts_flow_dart/src/service/internal/tts_utterance_queue_mixin.dart';
import 'package:tts_flow_dart/src/service/tts_events.dart';

import 'internal/tts_flow_event_mixin.dart';
import 'internal/tts_options_mixin.dart';

part 'internal/tts_flow_output_lifecycle.dart';
part 'internal/tts_flow_session.dart';

final class TtsFlow
    with
        TtsOptionsMixin,
        TtsFlowEventBus,
        TtsUtteranceQueueMixin,
        TtsFlowOutputLifecycle,
        _TtsFlowSession {
  TtsFlow({
    required TtsEngine engine,
    TtsOutput? defaultOutput,
    TtsFlowConfig config = const TtsFlowConfig(),
  }) : _engine = engine,
       _defaultOutput = defaultOutput,
       _config = config,
       options = const TtsOptions(),
       preferredFormat = config.preferredFormatOrder.first;

  final TtsEngine _engine;
  final TtsOutput? _defaultOutput;
  final TtsFlowConfig _config;
  Future<void>? _initializing;
  Future<void>? _disposing;
  var _nextRequestKey = 0;

  @override
  TtsEngine get engine => _engine;

  @override
  TtsOutput? get defaultOutput => _defaultOutput;

  @override
  TtsFlowConfig get config => _config;

  @protected
  @override
  final eventBus = StreamController<TtsFlowEvent>.broadcast();

  @protected
  @override
  TtsOptions options;

  @override
  TtsAudioFormat preferredFormat;

  @override
  late TtsVoice voice;

  Stream<TtsQueueEvent> get queueEvents => eventBus.stream
      .where((event) => event is TtsQueueEvent)
      .cast<TtsQueueEvent>();
  Stream<TtsRequestEvent> get requestEvents => eventBus.stream
      .where((event) => event is TtsRequestEvent)
      .cast<TtsRequestEvent>();

  bool get isQueuePaused => state.isPaused;
  bool get isInitialized => state.isInitialized;

  Future<void> init() async {
    _ensureNotDisposed();
    if (state.isInitialized) return;
    await (_initializing ??= _init().whenComplete(() => _initializing = null));
  }

  Future<void> _init() async {
    await _engine.init();
    _ensureNotDisposed();
    final defaultOutput = _defaultOutput;
    if (defaultOutput != null) {
      await ensureOutputInitialized(defaultOutput);
      _ensureNotDisposed();
    }
    voice = await _engine.getDefaultVoice();
    _ensureNotDisposed();
    state.markInitialized();
  }

  Future<List<TtsVoice>> getAvailableVoices({String? locale}) async {
    _ensureNotDisposed();
    return _engine.getAvailableVoices(locale: locale);
  }

  Future<TtsVoice> getDefaultVoice() async {
    _ensureNotDisposed();
    return _engine.getDefaultVoice();
  }

  Future<TtsVoice> getDefaultVoiceForLocale(String locale) async {
    _ensureNotDisposed();
    return _engine.getDefaultVoiceForLocale(locale);
  }

  /// Enqueues [text] and returns the handle for this concrete request.
  ///
  /// [utteranceId] is an application correlation label and may be reused.
  /// The flow always generates an independent, opaque [TtsRequestHandle.requestKey]
  /// for pipeline routing and controls.
  TtsRequestHandle speak(
    String text, {
    String? utteranceId,
    Map<String, Object> params = const <String, Object>{},
    TtsOutput? output,
  }) {
    _ensureReady();

    final requestKey = 'request-${++_nextRequestKey}';
    final resolvedUtteranceId = utteranceId ?? requestKey;

    final inputCharacterCount = text.characters.length;
    if (engine.maxInputCharacterCount > 0 &&
        inputCharacterCount > engine.maxInputCharacterCount) {
      throw TtsError(
        code: TtsErrorCode.maxInputCharacterCountExceeded,
        message: 'Text exceeds the maximum allowed character count.',
        requestKey: requestKey,
      );
    }

    if (output == null && defaultOutput == null) {
      throw TtsError(
        code: TtsErrorCode.invalidRequest,
        message: 'No effective output configured for request.',
        requestKey: requestKey,
      );
    }

    final request = buildRequest(
      requestKey: requestKey,
      utteranceId: resolvedUtteranceId,
      text: text,
      params: params,
      output: output,
    );

    state.unhaltOnEnqueue();
    _utteranceIdsByRequestKey[requestKey] = resolvedUtteranceId;
    final requestEvents = StreamController<TtsRequestEvent>();
    _requestEventControllers[requestKey] = requestEvents;

    final controller = StreamController<TtsChunk>();
    final synthesisResultCompleter = Completer<TtsSynthesisResult>();
    final queued = QueuedRequest(
      request: request,
      controller: controller,
      synthesisResultCompleter: synthesisResultCompleter,
    );
    scheduler.enqueue(queued);

    emitRequestEvent(
      TtsRequestEventType.requestQueued,
      requestKey: request.requestKey,
      state: TtsRequestState.queued,
    );
    emitQueueEvent(
      TtsQueueEventType.requestEnqueued,
      queueLength: scheduler.length,
      requestKey: request.requestKey,
    );

    unawaited(processQueue());
    return TtsRequestHandle(
      requestKey: requestKey,
      utteranceId: resolvedUtteranceId,
      chunks: controller.stream,
      events: requestEvents.stream,
      synthesisResult: synthesisResultCompleter.future,
      stopSynthesis: () => _stopSynthesis(requestKey),
      pausePlayback: () => _setPlaybackPaused(requestKey, true),
      resumePlayback: () async {
        if (isSessionPaused) throw StateError('Call resumeSession() first.');
        await _setPlaybackPaused(requestKey, false);
      },
      stopPlayback: () => _stopPlayback(requestKey),
      hasActivePlayback: () => _hasActivePlayback(requestKey),
    );
  }

  /// Prevents the queue from starting another synthesis request.
  Future<void> pauseQueue() async {
    _ensureReady();
    state.pauseQueue();
  }

  /// Allows queued synthesis requests to start again.
  Future<void> resumeQueue() async {
    _ensureReady();
    state.resumeQueue();
    unawaited(processQueue());
  }

  /// Re-evaluates whether the configured synthesis admission policy permits
  /// another pending request to begin.
  ///
  /// A custom policy can call this after its own external state changes. This
  /// does not resume a queue paused through [pauseQueue].
  Future<void> refreshSynthesisAdmission() async {
    _ensureReady();
    await processQueue();
  }

  /// Cancels the synthesis request currently being produced by the engine.
  ///
  /// This does not control audio that has already been finalized for physical
  /// playback. Use the corresponding `TtsRequestHandle.stopPlayback()` for
  /// that separate lifecycle.
  Future<void> stopActiveSynthesis() async {
    _ensureReady();
    state.activeControl?.cancel(CancelReason.stopCurrent);
  }

  Future<void> _stopSynthesis(String requestKey) async {
    _ensureReady();
    if (state.activeRequestKey == requestKey) {
      state.activeControl?.cancel(CancelReason.stopCurrent);
      return;
    }

    final queued = scheduler.removeFirstWhere(
      (item) => item.request.requestKey == requestKey,
    );
    if (queued == null) {
      return;
    }

    emitRequestEvent(
      TtsRequestEventType.requestSynthesisStopped,
      requestKey: requestKey,
      state: TtsRequestState.stopped,
    );
    queued.completeSynthesisResult(
      TtsSynthesisStoppedResult(
        requestKey: requestKey,
        utteranceId: queued.request.utteranceId,
        reason: TtsSynthesisStopReason.requested,
      ),
    );
    unawaited(queued.controller.close());
    releaseRequestIdentity(requestKey);
  }

  Future<void> dispose() async {
    if (_disposing != null) return _disposing!;
    if (state.isDisposed) return;
    state.beginDispose();
    try {
      await (_disposing = _dispose());
    } finally {
      _disposing = null;
    }
  }

  Future<void> _dispose() async {
    _interruptSessionControls();
    state.activeControl?.cancel(CancelReason.serviceDispose);
    await _clearQueue(TtsSynthesisStopReason.serviceDisposed);
    // 先等迟到的设备归属明确，再释放它。
    try {
      await _initializing;
    } on Object {
      // 初始化错误由 init 调用方接收。
    }

    Object? firstError;
    StackTrace? firstStack;
    Future<void> release(Future<void> Function() operation) async {
      try {
        await operation();
      } catch (error, stack) {
        firstError ??= error;
        firstStack ??= stack;
      }
    }

    // Give a cooperative engine a bounded opportunity to observe cancellation
    // before asking it to release its transport. Output disposal deliberately
    // happens only after the active stream has actually exited: Dart cannot
    // forcibly cancel an arbitrary async generator, and disposing an output
    // earlier could race a late write or cancel callback from that generator.
    await _awaitActiveRequestShutdown(
      timeout: config.activeSynthesisShutdownTimeout,
    );
    await release(_engine.dispose);
    await _awaitActiveRequestShutdown();
    await release(disposePlaybackCompletionListeners);
    await _sessionCommands;
    await release(_disposeManagedOutputs);
    _playbackOutputs.clear();
    _controlWaits.finish();
    _utteranceIdsByRequestKey.clear();
    for (final controller in _requestEventControllers.values) {
      // A request event stream is single-subscription. Its close future waits
      // for a listener that may never have been attached, so disposal must not
      // wait for it after output resources are already released.
      unawaited(controller.close());
    }
    _requestEventControllers.clear();
    state.finishDispose();
    unawaited(eventBus.close());
    if (firstError != null) Error.throwWithStackTrace(firstError!, firstStack!);
  }

  void _ensureNotDisposed() {
    state.ensureNotDisposed();
  }

  void _ensureReady() {
    state.ensureReady();
  }
}
