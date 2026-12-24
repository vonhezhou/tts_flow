import 'dart:async';
import 'dart:typed_data';

import 'package:stream_audio/stream_audio.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';

// v0.1.0 没有余量查询。新版本同名实例方法优先，旧版保留双段准入。
extension on AudioSequence {
  bool canPrefetchPcm(PcmInput input) => false;
}

typedef _Playback = ({
  AudioSequence player,
  SequenceStream stream,
  Future<void> observed,
});

/// 有序播放独立音频流，输入封口与设备播放终态分别上报。
final class StreamAudioOutput
    implements
        TtsPcmPrefetchOutput,
        PlaybackSessionStop,
        PlaybackTimelineReporter,
        PendingPlaybackResume {
  /// 使用播放器的默认容量，或由调用方指定缓冲上限。
  new({
    this.outputId = 'stream-audio',
    AudioBufferLimits? buffers,
    bool? prefetchThirdPcm,
    this.prefetchDecoderAfterPcm = false,
  }) : _thirdPcm = prefetchThirdPcm,
       _buffers = buffers ?? AudioBufferLimits();

  @override
  final String outputId;

  @override
  bool canPrefetchPcm(TtsAudioSpec next) {
    final pcm = next.pcm;
    return pcm != null &&
        acceptsSpec(next) &&
        _input == null &&
        _disposal == null &&
        (_player?.canPrefetchPcm(
              PcmInput(sampleRate: pcm.sampleRateHz, channels: pcm.channels),
            ) ??
            false);
  }

  /// 显式选择固定三段预取。未指定时由播放器根据短 PCM 余量决定。
  /// 仅改变播放准入，合成提前量由 TtsFlowConfig 单独决定。
  bool get prefetchThirdPcm => _thirdPcm == true;
  final bool? _thirdPcm;

  /// 在支持三个边界的输出上，允许两段已封口的裸 PCM 后提前解码一条请求。
  /// 只有首块格式匹配才共享输出。此选项不改变合成准入策略。
  final bool prefetchDecoderAfterPcm;
  final AudioBufferLimits _buffers;
  Future<AudioSequence> _createSequence() => _thirdPcm == null
      ? AudioSequence.create(
          buffers: _buffers,
          prefetchDecoderAfterPcm: prefetchDecoderAfterPcm,
        )
      : AudioSequence.create(
          buffers: _buffers,
          prefetchThirdPcm: prefetchThirdPcm,
          prefetchDecoderAfterPcm: prefetchDecoderAfterPcm,
        );
  AudioSequence? _player;
  Future<void>? _initializing;
  Future<void>? _disposal;
  final _streams = <String, _Playback>{};
  final _completed =
      StreamController<TtsOutputPlaybackCompletedEvent>.broadcast();
  final _failed = StreamController<TtsOutputPlaybackFailedEvent>.broadcast();
  final _position = StreamController<TtsPlaybackPositionEvent>.broadcast();
  final _states =
      StreamController<
        ({String requestKey, AudioSnapshot snapshot})
      >.broadcast();
  TtsOutputWriteContext? _input;
  SequenceStream? _writing;
  Completer<void>? _cancelReconnect;
  // 允许一次过期创建与后继重连并存。串行写入者至多有一个在等名额。
  final _reconnecting = <Future<void>>{};
  Completer<void>? _reconnectSlot;
  Set<AudioCapability> _formats = const {};
  @override
  Set<AudioCapability> get inAudioCapabilities => _formats;
  @override
  Stream<TtsOutputPlaybackCompletedEvent> get playbackCompletedEvents =>
      _completed.stream;
  @override
  Stream<TtsOutputPlaybackFailedEvent> get playbackFailedEvents =>
      _failed.stream;
  @override
  Stream<TtsPlaybackPositionEvent> get playbackPositionEvents =>
      _position.stream;

  /// 当前流的原生状态，用于观察欠载与恢复。
  Stream<({String requestKey, AudioSnapshot snapshot})> get playbackStates =>
      _states.stream;

  /// 仅返回正在输出的流，预存输入没有播放位置。
  AudioSnapshot? get currentSnapshot => _player?.currentStream?.snapshot;

  @override
  Future<void> init() async {
    _ensureOpen();
    try {
      await (_initializing ??= _initialize());
    } on Object {
      _initializing = null;
      rethrow;
    }
    _ensureOpen();
  }

  void _ensureOpen() {
    if (_disposal != null) throw StateError('StreamAudioOutput is disposed.');
  }

  Future<void> _initialize() async {
    final inputs = (await StreamAudioPlayer.capabilities()).inputs;
    _ensureOpen();
    _formats = Set.unmodifiable({
      if (inputs.contains('pcm'))
        PcmCapability(
          minSampleRateHz: 8000,
          maxSampleRateHz: 192000,
          bitsPerSample: {16},
          channels: {1, 2},
          encodings: {PcmEncoding.signedInt},
        ),
      if (inputs.contains('mp3')) const Mp3Capability(),
      if (inputs.contains('adts')) const AacCapability(),
      if (inputs.contains('oggOpus')) const OpusCapability(),
    });
    _player = await _createSequence();
  }

  @override
  Future<void> startWrite(TtsOutputWriteContext context) async {
    _ensureOpen();
    final key = context.requestKey;
    if (_input != null || _streams.containsKey(key)) {
      throw StateError('Duplicate playback: $key');
    }
    final spec = context.audioSpec;
    if (!acceptsSpec(spec)) throw StateError('Unsupported input: $spec');
    final input = switch (spec.format) {
      TtsAudioFormat.pcm => PcmInput(
        sampleRate: spec.requirePcm.sampleRateHz,
        channels: spec.requirePcm.channels,
      ),
      TtsAudioFormat.mp3 => const Mp3Input(),
      TtsAudioFormat.aac => const AdtsInput(),
      TtsAudioFormat.opus => const OggOpusInput(),
    };
    _input = context;
    unawaited(
      context.control?.whenCanceled.then((reason) async {
        if (!identical(_input, context)) return;
        _cancelPendingOpen();
        // cancelWrite 会等待同一个 stop Future 并将清理错误交给 Flow。
        try {
          await _stopWrite(_writing, reason);
        } on AudioException {
          return;
        }
      }),
    );
    try {
      final stream = await _openStream(context, input);
      if (!identical(_input, context)) {
        await stream.stop();
        throw _cancelled;
      }
      _writing = stream;
      _streams[key] = (
        player: _player!,
        stream: stream,
        observed: _observe(key, stream),
      );
      if (context.control?.cancelReason case final reason?) {
        await _stopWrite(stream, reason);
      }
    } catch (error) {
      if (identical(_input, context)) _input = null;
      if (error is AudioException && error.code != 'cancelled') {
        throw _writeFailure(key, error);
      }
      rethrow;
    }
  }

  TtsOutputFailure _writeFailure(String key, AudioException error) =>
      TtsOutputFailure(
        outputId: outputId,
        error: TtsError(
          code: TtsErrorCode.outputWriteFailed,
          message: error.toString(),
          requestKey: key,
          cause: error,
        ),
      );

  static const _cancelled = AudioException('cancelled', 'Playback cancelled');

  void _cancelPendingOpen() {
    _player?.cancelPendingOpen();
    final pending = _cancelReconnect;
    if (pending != null && !pending.isCompleted) pending.complete();
    _wakeReconnect();
  }

  void _wakeReconnect() {
    final slot = _reconnectSlot;
    _reconnectSlot = null;
    slot?.complete();
  }

  Future<SequenceStream> _openStream(
    TtsOutputWriteContext context,
    ByteAudioInput input,
  ) async {
    final player = _player;
    if (player != null && !player.needsRecreation) {
      try {
        return await player.openStream(input);
      } on AudioException catch (error) {
        // 等待名额时输出连接也可能断开。单段解码失败不影响其他请求。
        if (error.code != 'backendDisconnected' || !player.needsRecreation) {
          rethrow;
        }
      }
    }

    // 仅在尚未取得输入流时重建一次，绝不重放旧请求或已提交的字节。
    if (!identical(_input, context)) throw _cancelled;
    final cancel = _cancelReconnect = Completer<void>();
    bool aborted() =>
        cancel.isCompleted ||
        !identical(_input, context) ||
        (context.control?.isCanceled ?? false);

    Future<void> reconnect() async {
      if (player != null) {
        // 失效连接由本次重连独占清理。取消后，后继不再等待同一份回执。
        _player = null;
        await player.dispose();
      }
      if (aborted()) return;
      final AudioSequence replacement;
      try {
        replacement = await _createSequence();
      } on Object {
        // 已撤销的创建失败没有设备要释放，不能让旧请求的错误污染销毁。
        if (aborted()) return;
        rethrow;
      }
      if (aborted()) {
        await replacement.dispose();
      } else {
        _player = replacement;
      }
    }

    try {
      if (_reconnecting.length >= 2) {
        final slot = _reconnectSlot = Completer<void>();
        await slot.future;
      }
      if (aborted()) throw _cancelled;
      late final Future<void> pending;
      pending = reconnect().whenComplete(() {
        _reconnecting.remove(pending);
        _wakeReconnect();
      });
      _reconnecting.add(pending);
      await Future.any([pending, cancel.future]);
      if (aborted()) throw _cancelled;
      return await _player!.openStream(input);
    } finally {
      if (identical(_cancelReconnect, cancel)) _cancelReconnect = null;
    }
  }

  Future<void> _observe(String key, SequenceStream stream) async {
    // done 可能先于已排队的最后一条快照返回，尤其是整队同时停止时。
    // 先消费到事件流关闭，再解除请求关联，避免取消订阅时丢失终态。
    await for (final snapshot in stream.snapshots) {
      if (_streams[key]?.stream != stream) return;
      _states.add((requestKey: key, snapshot: snapshot));
      if (snapshot.position > Duration.zero) {
        _position.add(
          TtsPlaybackPositionEvent(
            requestKey: key,
            playbackId: key,
            position: snapshot.position,
          ),
        );
      }
    }
    final result = await stream.done;
    if (_streams[key]?.stream != stream) return;
    _streams.remove(key);
    switch (result.outcome) {
      case AudioOutcome.completed:
        _completed.add(
          TtsOutputPlaybackCompletedEvent(
            requestKey: key,
            outputId: outputId,
            playbackId: key,
            playedDuration: stream.snapshot?.position,
          ),
        );
      case AudioOutcome.failed:
        _failed.add(
          TtsOutputPlaybackFailedEvent(
            requestKey: key,
            outputId: outputId,
            playbackId: key,
            error: TtsError(
              code: TtsErrorCode.outputPlaybackFailed,
              message: result.error.toString(),
              cause: result.error,
              requestKey: key,
            ),
          ),
        );
      case AudioOutcome.stopped:
        break;
    }
  }

  @override
  Future<void> writeChunk(TtsChunk chunk) async {
    if (chunk is! TtsAudioChunk ||
        chunk.requestKey != _input?.requestKey ||
        chunk.audioSpec != _input?.audioSpec) {
      throw StateError('Unexpected audio chunk');
    }
    final bytes = chunk.bytes;
    final stream = _writing!;
    try {
      for (var i = 0; i < bytes.length; i += _buffers.maxWriteBytes) {
        await stream.write(
          Uint8List.sublistView(
            bytes,
            i,
            (i + _buffers.maxWriteBytes).clamp(0, bytes.length),
          ),
        );
      }
    } on AudioException catch (error) {
      if (error.code == 'cancelled') rethrow;
      throw _writeFailure(chunk.requestKey, error);
    }
  }

  @override
  Future<AudioArtifact> finishWrite() async {
    final context = _input!;
    final stream = _writing!;
    try {
      await stream.endInput();
    } on AudioException catch (error) {
      if (error.code == 'cancelled') rethrow;
      throw _writeFailure(context.requestKey, error);
    }
    if (!identical(_writing, stream)) throw _cancelled;
    _input = null;
    _writing = null;
    return PlaybackAudioArtifact(
      requestKey: context.requestKey,
      audioSpec: context.audioSpec,
      playbackId: context.requestKey,
    );
  }

  @override
  Future<void> cancelWrite(SynthesisControl control) async {
    final stream = _writing;
    final entry = _streams[_input?.requestKey];
    if (_input != null && stream == null) _cancelPendingOpen();
    _input = null;
    _writing = null;
    try {
      await _stopWrite(stream, control.cancelReason);
    } finally {
      // 停止回执可能先于最后的快照。只等本次写入解除关联，保留段继续播放。
      if (entry != null &&
          entry.stream == stream &&
          stream?.snapshot?.state == AudioState.stopped) {
        await entry.observed;
      }
    }
  }

  // 销毁整个 Flow 时没有要恢复的段，不能为保留前段而等待冻结回执。
  Future<void>? _stopWrite(SequenceStream? stream, CancelReason? reason) =>
      reason == CancelReason.serviceDispose ? _player?.stop() : stream?.stop();

  @override
  bool hasActivePlayback(String requestKey) => _streams.containsKey(requestKey);
  _Playback _require(String key) =>
      _streams[key] ?? (throw StateError('Inactive playback: $key'));
  @override
  Future<void> stopAllPlayback() async {
    _input?.control?.cancel(CancelReason.stopCurrent);
    _cancelPendingOpen();
    await _stopAndObserve(() => _player?.stop());
  }

  @override
  Future<void> stopPlayback(String requestKey) async {
    final stream = _require(requestKey).stream;
    if (stream == _writing) _input?.control?.cancel(CancelReason.stopCurrent);
    await _stopAndObserve(stream.stop);
  }

  Future<void> _stopAndObserve(Future<void>? Function() stop) async {
    try {
      await stop();
    } on Object {
      // 设备清理或保留段恢复可能晚于逻辑停止报错。先解除已停止段的关联，
      // 再让 Flow 判断哪些请求仍需重试。
      await Future.wait([
        for (final entry in _streams.values)
          if (entry.stream.snapshot?.state == AudioState.stopped)
            entry.observed,
      ]);
      rethrow;
    }
  }

  @override
  Future<void> pausePlayback(String requestKey) async {
    await _require(requestKey).player.pause();
  }

  @override
  Future<void> resumePendingPlayback(String requestKey) async {
    if (_input?.requestKey != requestKey || _writing != null) return;
    final player = _player;
    // 仍有已接入的播放时走正常控制。等待名额或首块时只更新下一代的开流意图。
    if (player != null && player.currentStream?.snapshot == null) {
      await player.resume();
    }
  }

  @override
  Future<void> resumePlayback(String requestKey) async {
    await _require(requestKey).player.resume();
  }

  @override
  Future<void> dispose() => _disposal ??= _dispose();

  Future<void> _dispose() async {
    _cancelPendingOpen();
    _streams.clear();
    _input = null;
    _writing = null;
    // 初次创建无法撤回。等待连接落地再释放。
    try {
      await _initializing;
    } on Object {
      // 创建错误由 init 返回。
    }
    try {
      // 取消请求可提前返回，最终销毁仍须等所有在途连接完成清理。
      await Future.wait([..._reconnecting, ?_player?.dispose()]);
    } finally {
      // 暂停的外部订阅只会在恢复后收到 done，不应阻塞设备释放。
      unawaited(_states.close());
      unawaited(_position.close());
      unawaited(_completed.close());
      unawaited(_failed.close());
    }
  }
}
