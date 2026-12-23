import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_gemini/tts_flow_gemini.dart';
import 'package:tts_flow_mimo/tts_flow_mimo.dart';

import '../integration_test/support/provider_sse.dart';

/// 只阻塞设备写入。停止请求不依赖设备恢复。
final class _BlockedOutput implements TtsOutput {
  final started = Completer<void>();
  final resume = Completer<void>();
  final received = <int>[];
  final sink = NullOutput();
  late SynthesisControl control;

  @override
  String get outputId => sink.outputId;
  @override
  Set<AudioCapability> get inAudioCapabilities => sink.inAudioCapabilities;
  @override
  Future<void> init() => sink.init();
  @override
  Future<void> startWrite(TtsOutputWriteContext context) {
    control = context.control!;
    return sink.startWrite(context);
  }

  @override
  Future<void> writeChunk(TtsChunk chunk) async {
    await sink.writeChunk(chunk);
    received.add((chunk as TtsAudioChunk).bytes.first);
    if (!started.isCompleted) {
      started.complete();
      await Future.any<void>([resume.future, control.whenCanceled]);
    }
  }

  @override
  Future<void> cancelWrite(SynthesisControl control) =>
      sink.cancelWrite(control);
  @override
  Future<AudioArtifact> finishWrite() => sink.finishWrite();
  @override
  Future<void> dispose() => sink.dispose();
}

void main() {
  for (final gemini in [false, true]) {
    final name = gemini ? 'Gemini' : 'MiMo';
    for (final cancel in [false, true]) {
      test('$name blocked sink then ${cancel ? "cancel" : "resume"}', () async {
        final total = cancel ? 512 : 64;
        var reads = 0;
        final released = Completer<void>();
        Stream<List<int>> body() async* {
          try {
            for (var i = 0; i < total; i++) {
              reads++;
              yield audioEvent(gemini, [i & 255, i >> 8]);
            }
            if (gemini) yield geminiStop;
          } finally {
            released.complete();
          }
        }

        final client = MockClient.streaming((request, _) async {
          return http.StreamedResponse(body(), 200);
        });
        final output = _BlockedOutput();
        final flow = TtsFlow(
          engine: gemini
              ? GeminiTtsEngine(apiKey: 'fake', httpClient: client)
              : MimoTtsEngine(apiKey: 'fake', httpClient: client),
          defaultOutput: output,
        );
        await flow.init();
        addTearDown(flow.dispose);
        final handle = flow.speak('test');
        await output.started.future.timeout(const Duration(seconds: 2));
        // 让所有可继续读取的微任务排空。每个传输块恰好一个音频事件。
        await Future<void>.delayed(Duration.zero);
        expect(output.received, [0]);
        final pausedAt = reads;
        // googleai_dart 13.1.0 的异步响应队列还会预读三个传输块。
        expect(pausedAt, inInclusiveRange(2, gemini ? 5 : 2));
        await Future<void>.delayed(Duration.zero);
        expect(reads, pausedAt);
        if (cancel) {
          await handle.stopSynthesis();
          expect(
            await handle.synthesisResult,
            isA<TtsSynthesisStoppedResult>(),
          );
          expect(output.received, [0]);
          expect(reads, pausedAt);
        } else {
          output.resume.complete();
          expect(
            await handle.synthesisResult,
            isA<TtsSynthesisCompletedResult>(),
          );
          expect(output.received, List.generate(total, (i) => i));
        }
        await released.future.timeout(const Duration(seconds: 2));
      });
    }
  }
}
