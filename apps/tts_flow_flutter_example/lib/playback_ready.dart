import 'package:flutter/widgets.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter/tts_flow_flutter.dart';

/// 让应用宿主在首次提交前订阅当前音源的播放事件。
class PlaybackReady extends Notification {
  const PlaybackReady(this.flow, this.output, {this.reader = false});

  final bool reader;

  final TtsFlow flow;
  final StreamAudioOutput output;
}
