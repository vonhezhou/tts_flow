part of 'multicast_output.dart';

/// Tracks controllable child playbacks independently of write-session state.
final class _MulticastPlaybackControls {
  final _waits = PlaybackControlWaits();
  final Map<String, Set<PlaybackControllableOutput>> _byRequest =
      <String, Set<PlaybackControllableOutput>>{};

  void register(String requestKey, PlaybackControllableOutput output) {
    _byRequest
        .putIfAbsent(requestKey, () => <PlaybackControllableOutput>{})
        .add(output);
  }

  bool has(String requestKey) {
    final controls = _byRequest[requestKey];
    return controls != null && controls.isNotEmpty;
  }

  Future<void> pause(String requestKey) {
    return _control(requestKey, (output) => output.pausePlayback(requestKey));
  }

  Future<void> resume(String requestKey) {
    return _control(requestKey, (output) => output.resumePlayback(requestKey));
  }

  Future<void> stop(String requestKey) async {
    if (!has(requestKey)) {
      throw StateError('No active playback for "$requestKey".');
    }
    await _stopEach(requestKey, (output, key) => output.stopPlayback(key));
  }

  Future<void> stopForSession(String key, PlaybackStopBatch stop) =>
      _stopEach(key, stop.call);

  // 每个分支独立确认停止。重试只访问上一次未能停止的分支。
  Future<void> _stopEach(
    String key,
    Future<void> Function(PlaybackControllableOutput, String) stop,
  ) async {
    final controls = _byRequest[key]?.toList();
    if (controls == null) return;
    await Future.wait(
      controls.map(
        (output) => stopAndReleasePlayback(
          output,
          key,
          () => stop(output, key),
          () => remove(key, output),
        ),
      ),
    );
  }

  void remove(String requestKey, PlaybackControllableOutput output) {
    final controls = _byRequest[requestKey];
    if (controls == null) {
      return;
    }
    controls.remove(output);
    _waits.finish(requestKey, output);
    if (controls.isEmpty) {
      _byRequest.remove(requestKey);
    }
  }

  void removeRequest(String requestKey) {
    _waits.finish(requestKey);
    _byRequest.remove(requestKey);
  }

  void clear() {
    _byRequest.clear();
    _waits.finish();
  }

  Future<void> _control(
    String requestKey,
    Future<void> Function(PlaybackControllableOutput output) operation,
  ) async {
    final controls = _byRequest[requestKey];
    if (controls == null || controls.isEmpty) {
      throw StateError('No active playback for "$requestKey".');
    }
    // 独立设备同时接收命令，某一路的迟到回执不能阻断其他分支。
    await Future.wait(
      controls.toList().map(
        (output) =>
            _waits.run(requestKey, () => operation(output), branch: output),
      ),
    );
  }
}
