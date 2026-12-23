// 由 tool/check_pulse_codecs.py 在私有空输出上驱动。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio_linux/stream_audio_linux.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter/tts_flow_flutter.dart';

import 'mixed_playback.dart';

void main() {
  final env = Platform.environment;
  final runtime = env['PULSE_RUNTIME_PATH'] ?? '';
  if (!runtime.startsWith('/') ||
      env['PULSE_SERVER'] != 'unix:$runtime/native' ||
      env['PULSE_SINK'] != 'converted' ||
      env['PULSE_COOKIE'] != '${Directory(runtime).parent.path}/cookie') {
    throw StateError('Expected private PulseAudio server');
  }
  test(
    'Flow completes mixed requests at independent decoder positions',
    () async {
      final root = env['CLIENT_ROOT']!;
      final original = StreamAudioPlatform.instance;
      StreamAudioLinux.registerWith();
      addTearDown(() => StreamAudioPlatform.instance = original);
      final limit = int.tryParse(env['CLIENT_CAPACITY_US'] ?? '');
      final capacity = limit == null ? null : Duration(microseconds: limit);
      final output = StreamAudioOutput(
        buffers: capacity == null
            ? null
            : AudioBufferLimits(
                decodedCapacity: capacity,
                startupWatermark: capacity,
                resumeWatermark: capacity,
              ),
      );
      final flow = TtsFlow(
        engine: MixedFiles({
          for (final pair in const {
            'MP3': 'mp3',
            'ADTS': 'aac',
            'OGG': 'ogg',
          }.entries)
            pair.key: base64Encode(
              await File('$root/a.${pair.value}').readAsBytes(),
            ),
        }),
        defaultOutput: output,
      );
      await flow.init();
      addTearDown(flow.dispose);
      flow.sampleRateHz = 48000;
      final done = output.playbackCompletedEvents.take(3).toList();
      final handles = <TtsRequestHandle>[];
      for (final format in [
        TtsAudioFormat.mp3,
        TtsAudioFormat.aac,
        TtsAudioFormat.opus,
      ]) {
        flow.preferredFormat = format;
        handles.add(flow.speak(format.name));
      }
      final events = await done.timeout(const Duration(seconds: 8));
      expect(events.map((e) => e.requestKey), handles.map((h) => h.requestKey));
      final baseline = jsonDecode(
        await File('$root/sequence.json').readAsString(),
      ) as Map<String, dynamic>;
      final positions = events
          .map((e) => e.playedDuration?.inMicroseconds)
          .toList();
      expect(positions, baseline['positionsUs']);
      for (final item in handles) {
        expect(await item.synthesisResult, isA<TtsSynthesisCompletedResult>());
      }
      await File('$root/flow.json').writeAsString(jsonEncode(positions));
    },
  );
}
