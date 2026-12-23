part of '../tts_flow.dart';

/// Session controls cover this flow's default and per-request outputs.
mixin _TtsFlowSession on TtsFlowOutputLifecycle {
  Future<void>? _sessionCommands;
  int _controlEpoch = 0;
  Completer<void>? _interruptControl;
  bool _pauseConfirmed = false;

  bool get isSessionPaused => state.sessionResume != null;

  /// Holds new requests and chunk delivery and pauses active playback.
  /// A request already waiting on its engine can still receive its next chunk.
  Future<void> pauseSession() => _setSessionPaused(true);

  /// Releases the session hold. An explicit queue pause remains in effect.
  Future<void> resumeSession() => _setSessionPaused(false);

  Future<void> _setSessionPaused(bool paused) {
    final epoch = _controlEpoch;
    return _serializeSession(() async {
      if (epoch != _controlEpoch) return;
      // 暂停失败时保留原等待器，避免丢失已在等恢复的写入者。
      if (paused ? _pauseConfirmed : !isSessionPaused) return;
      if (paused) state.sessionResume ??= Completer<void>();
      _pauseConfirmed = false;
      final interrupt = _interruptControl = Completer<void>();
      try {
        await _controlActive((key) async {
          if (interrupt.isCompleted) return;
          // 旧播放可能已全部失败，新的 startWrite 尚未返回，仍需释放共享队列的暂停。
          final pending = !paused && key == state.activeRequestKey
              ? _playbackOutputs[key]
              : null;
          // 同一请求可能同时有已接入和正在开流的分支，任一路拒绝都不能漏发另一路。
          await Future.wait<void>([
            if (_hasActivePlayback(key))
              _setPlaybackPaused(key, paused, interrupt: interrupt),
            if (pending case final PendingPlaybackResume output)
              _controlWaits.run(
                key,
                () => output.resumePendingPlayback(key),
                interrupt: interrupt.future,
              ),
          ]);
        });
        if (interrupt.isCompleted) return;
        _pauseConfirmed = paused;
        if (!paused) _releaseSession();
      } finally {
        _interruptControl = null;
      }
    });
  }

  // 停止和销毁必须能到达设备。旧控制可能要等设备停止才会返回。
  void _interruptSessionControls() {
    _controlEpoch++;
    final interrupt = _interruptControl;
    if (interrupt != null && !interrupt.isCompleted) interrupt.complete();
  }

  /// Clears pending requests, cancels active synthesis, and stops playback.
  /// The flow stays initialized and can accept more requests.
  Future<void> stopSession() {
    _interruptSessionControls();
    return _serializeSession(() async {
      _pauseConfirmed = false;
      state.sessionResume ??= Completer<void>();
      final active = state.activeSynthesis;
      state.activeControl?.cancel(CancelReason.stopCurrent);
      final stop = PlaybackStopBatch(active);
      final outputs = _playbackOutputs.entries.toList().reversed;
      Future<void> stopRequest(String key, TtsOutput output) async {
        if (output is! PlaybackControllableOutput) return;
        final control = output as PlaybackControllableOutput;
        if (!control.hasActivePlayback(key) &&
            control is! PlaybackSessionStop) {
          return;
        }
        await stopAndReleasePlayback(
          control,
          key,
          () => stop(control, key),
          () async {
            await active;
            await _finishPlaybackStop(key, output);
          },
        );
      }

      await Future.wait<void>([
        for (final entry in outputs) stopRequest(entry.key, entry.value),
        _clearQueue(TtsSynthesisStopReason.queueCleared),
        ?active,
      ]);
      _releaseSession();
    });
  }

  void _releaseSession() {
    state.sessionResume?.complete();
    state.sessionResume = null;
    unawaited(processQueue());
  }

  Future<void> _controlActive(Future<void> Function(String) command) async {
    final keys = _playbackOutputs.keys.toList();
    Object? failure;
    StackTrace? trace;
    for (final key in keys) {
      try {
        await command(key);
      } catch (error, stack) {
        // 设备终态可能先于控制回执到达。独立输出之间不能互相阻断。
        if (!hasPlaybackControl(key)) continue;
        failure ??= error;
        trace ??= stack;
      }
    }
    if (failure != null) Error.throwWithStackTrace(failure, trace!);
  }

  Future<void> _serializeSession(Future<void> Function() operation) async {
    state.ensureReady();
    final previous = _sessionCommands;
    final done = Completer<void>();
    _sessionCommands = done.future;
    try {
      if (previous != null) await previous;
      await operation();
    } finally {
      done.complete();
      if (identical(_sessionCommands, done.future)) _sessionCommands = null;
    }
  }

  Future<void> _setPlaybackPaused(
    String requestKey,
    bool paused, {
    Completer<void>? interrupt,
  }) async {
    final output = _requirePlaybackOutput(requestKey);
    final control = output as PlaybackControllableOutput;
    await _controlWaits.run(
      requestKey,
      () => paused
          ? control.pausePlayback(requestKey)
          : control.resumePlayback(requestKey),
      interrupt: interrupt?.future,
    );
    if (interrupt?.isCompleted ?? false) return;
    if (!hasPlaybackControl(requestKey)) return;
    emitRequestEvent(
      paused
          ? TtsRequestEventType.requestPlaybackPaused
          : TtsRequestEventType.requestPlaybackResumed,
      requestKey: requestKey,
      outputId: output.outputId,
    );
  }

  Future<void> _stopPlayback(String requestKey) async {
    final output = _requirePlaybackOutput(requestKey);
    final control = output as PlaybackControllableOutput;
    await stopAndReleasePlayback(
      control,
      requestKey,
      () => control.stopPlayback(requestKey),
      () => _finishPlaybackStop(requestKey, output),
    );
  }

  Future<void> _finishPlaybackStop(String requestKey, TtsOutput output) async {
    if (!hasPlaybackControl(requestKey)) return;
    await cancelPlaybackEventListenersForRequest(requestKey);
    unregisterPlaybackControl(requestKey);
    emitRequestEvent(
      TtsRequestEventType.requestPlaybackStopped,
      requestKey: requestKey,
      outputId: output.outputId,
    );
    releaseRequestIdentity(requestKey);
    unawaited(processQueue());
  }

  Future<int> clearQueue() async {
    state.ensureNotDisposed();
    return _clearQueue(TtsSynthesisStopReason.queueCleared);
  }

  Future<int> _clearQueue(TtsSynthesisStopReason reason) async {
    final pending = scheduler.drain();
    for (final item in pending) {
      emitRequestEvent(
        TtsRequestEventType.requestCanceled,
        requestKey: item.request.requestKey,
        state: TtsRequestState.canceled,
      );
      item.completeSynthesisResult(
        TtsSynthesisStoppedResult(
          requestKey: item.request.requestKey,
          utteranceId: item.request.utteranceId,
          reason: reason,
        ),
      );
      unawaited(item.controller.close());
      releaseRequestIdentity(item.request.requestKey);
    }

    if (pending.isNotEmpty) {
      emitQueueEvent(
        TtsQueueEventType.queueCleared,
        queueLength: scheduler.length,
      );
    }
    return pending.length;
  }

  TtsOutput _requirePlaybackOutput(String requestKey) {
    state.ensureReady();
    final output = _playbackOutputs[requestKey];
    final PlaybackControllableOutput? controllableOutput =
        output is PlaybackControllableOutput
        ? output as PlaybackControllableOutput
        : null;
    if (output == null || controllableOutput == null) {
      throw StateError('No active controllable playback for "$requestKey".');
    }
    if (!controllableOutput.hasActivePlayback(requestKey)) {
      unregisterPlaybackControl(requestKey);
      throw StateError('Playback is no longer active for "$requestKey".');
    }
    return output;
  }
}
