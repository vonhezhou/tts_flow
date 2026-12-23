import 'dart:async';

import 'package:tts_flow_dart/src/core/audio_artifact.dart';
import 'package:tts_flow_dart/src/core/tts_output.dart';

/// 组合输出只转发实际子输出的能力，不要求普通播放器支持整队停止。
abstract interface class SessionPlaybackGroup
    implements PlaybackControllableOutput {
  bool forwardsPlayback<T>(AudioArtifact? artifact);

  Future<void> stopForSession(String key, PlaybackStopBatch stop);

  /// 子输出发出终态后，是否还有同一请求的其他播放需要控制。
  bool retainsPlayback(String key);
}

/// 包装类型始终声明播放接口，只有实际接收音频的分支决定能力。
bool supportsPlayback<T>(TtsOutput output, [AudioArtifact? artifact]) =>
    output is SessionPlaybackGroup
    ? (output as SessionPlaybackGroup).forwardsPlayback<T>(artifact)
    : output is T;

/// bestEffort 可能只交付存档，此时不会再收到播放终态。
bool lostPlayback(TtsOutput output, AudioArtifact artifact) =>
    output is SessionPlaybackGroup &&
    supportsPlayback<PlaybackControllableOutput>(output) &&
    !supportsPlayback<PlaybackControllableOutput>(output, artifact);

/// 只登记在途命令。终态可以先于控制回执，结束后不再等待设备。
final class PlaybackControlWaits {
  final _pending = <(String, PlaybackControllableOutput?, Completer<void>)>{};

  Future<void> run(
    String key,
    Future<void> Function() send, {
    PlaybackControllableOutput? branch,
    Future<void>? interrupt,
  }) async {
    final done = Completer<void>();
    final wait = (key, branch, done);
    _pending.add(wait);
    try {
      await Future.any([Future<void>.sync(send), done.future, ?interrupt]);
    } catch (_) {
      if (!done.isCompleted) rethrow;
    } finally {
      _pending.remove(wait);
    }
  }

  void finish([String? key, PlaybackControllableOutput? branch]) {
    for (final (request, output, done) in _pending) {
      if (key != null && request != key) continue;
      if (branch != null && !identical(output, branch)) continue;
      if (!done.isCompleted) done.complete();
    }
  }
}

/// 撤销生效后恢复其他请求仍可能失败。仅保留仍在播放的分支供重试。
Future<void> stopAndReleasePlayback(
  PlaybackControllableOutput output,
  String key,
  Future<void> Function() stop,
  FutureOr<void> Function() release,
) async {
  var stopped = false;
  try {
    await stop();
    stopped = true;
  } finally {
    if (stopped || !output.hasActivePlayback(key)) await release();
  }
}

/// 一次 stopSession 共用，包含嵌套包装和逐请求指定的输出。
final class PlaybackStopBatch {
  PlaybackStopBatch(this.writer);
  final Future<void>? writer;
  final _groups = Map<PlaybackSessionStop, Future<void>>.identity();
  final _individual = Map<PlaybackControllableOutput, Future<void>>.identity();

  Future<void> call(PlaybackControllableOutput output, String key) {
    if (output is PlaybackSessionStop) {
      return _groups.putIfAbsent(
        output,
        () => Future.sync(output.stopAllPlayback),
      );
    }
    if (output is SessionPlaybackGroup) return output.stopForSession(key, this);
    // 普通输出等写入者退出后串行停止。同一设备前一次失败不阻断其他请求。
    final previous = _individual[output] ?? writer ?? Future<void>.value();
    final current = previous.then((_) async {
      if (output.hasActivePlayback(key)) await output.stopPlayback(key);
    });
    _individual[output] = current.catchError((Object _) {});
    return current;
  }
}
