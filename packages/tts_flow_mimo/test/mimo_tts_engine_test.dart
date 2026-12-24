import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_mimo/tts_flow_mimo.dart';

const _pcm = TtsAudioSpec.pcm(
  PcmDescriptor(sampleRateHz: 24000, bitsPerSample: 16, channels: 1),
);

void main() {
  test(
    'body idle deadline releases a stalled response and allows reuse',
    () async {
      final body = StreamController<List<int>>();
      var calls = 0;
      final engine = MimoTtsEngine(
        apiKey: 'fake',
        requireDone: true,
        bodyIdleTimeout: const Duration(milliseconds: 30),
        httpClient: MockClient.streaming(
          (_, _) async => http.StreamedResponse(
            ++calls == 1
                ? body.stream
                : Stream.value(
                    utf8.encode(
                      'data: {"choices":[{"delta":{"audio":{"data":"AQI="}}}]}\n\ndata: [DONE]',
                    ),
                  ),
            200,
          ),
        ),
      );
      addTearDown(engine.dispose);
      Stream<TtsChunk> run() => engine.synthesize(
        const TtsRequest(requestKey: 'stall', text: 'test'),
        SynthesisControl(),
        _pcm,
      );
      await expectLater(
        run().toList().timeout(const Duration(seconds: 2)),
        throwsA(
          isA<TtsError>().having((e) => e.code, 'code', TtsErrorCode.timeout),
        ),
      );
      expect(body.hasListener, isFalse);
      await body.close();
      expect((await run().single as TtsAudioChunk).bytes, [1, 2]);
    },
  );

  test(
    'response headers, SSE metadata and first PCM are distinct milestones',
    () async {
      final body = StreamController<List<int>>();
      final stages = <MimoStage>[];
      final firstByte = Completer<void>();
      final engine = MimoTtsEngine(
        apiKey: 'fake',
        httpClient: MockClient.streaming(
          (_, _) async => http.StreamedResponse(
            body.stream,
            200,
            headers: {'server-timing': 'app;dur=23'},
          ),
        ),
      );
      addTearDown(engine.dispose);
      engine.onStage = (_, phase) {
        stages.add(phase);
        if (phase == MimoStage.firstBody) firstByte.complete();
        if (phase == MimoStage.headers) throw StateError('observer failure');
      };
      final result = engine
          .synthesize(
            const TtsRequest(requestKey: 'stages', text: 'test'),
            SynthesisControl(),
            _pcm,
          )
          .cast<TtsAudioChunk>()
          .toList();
      body.add([]);
      body.add(utf8.encode(': keepalive\n\n'));
      await firstByte.future.timeout(const Duration(seconds: 2));
      expect(stages, [
        MimoStage.send,
        MimoStage.headers,
        MimoStage.serverTimingPresent,
        MimoStage.firstBody,
      ]);
      body.add(
        utf8.encode(
          'data: {"choices":[{"delta":{"audio":{"data":"AQIDBA=="}}}]}\n\n' * 2,
        ),
      );
      await body.close();
      expect((await result).expand((c) => c.bytes), [1, 2, 3, 4, 1, 2, 3, 4]);
      expect(stages.skip(4), [MimoStage.firstPcm]);
    },
  );

  for (final mode in ['single', 'multiple', 'cancel']) {
    test('first PCM event is playable before the next event: $mode', () async {
      final body = StreamController<List<int>>();
      final engine = MimoTtsEngine(
        apiKey: 'fake',
        httpClient: MockClient.streaming(
          (_, _) async => http.StreamedResponse(body.stream, 200),
        ),
      );
      addTearDown(engine.dispose);
      final control = SynthesisControl();
      final first = Completer<TtsAudioChunk>();
      final chunks = engine
          .synthesize(
            const TtsRequest(requestKey: 'startup', text: 'test'),
            control,
            _pcm,
          )
          .cast<TtsAudioChunk>()
          .map((chunk) {
            if (!first.isCompleted) first.complete(chunk);
            return chunk;
          })
          .toList();

      void send(List<int> bytes) {
        final data = base64Encode(bytes);
        body.add(
          utf8.encode(
            'data: {"choices":[{"delta":{"audio":{"data":"$data"}}}]}\n\n',
          ),
        );
      }

      send([1, 2, 3, 4, 5, 6]);
      final initial = await first.future.timeout(const Duration(seconds: 2));
      expect(initial.bytes, [1, 2, 3, 4]);
      expect(initial.isLastChunk, isFalse);
      if (mode == 'cancel') {
        control.cancel(CancelReason.stopCurrent);
        expect(await chunks.timeout(const Duration(seconds: 2)), [initial]);
        await body.close();
        return;
      }
      if (mode == 'multiple') send([7, 8, 9, 10]);
      await body.close();
      final result = await chunks;
      expect(result.expand((c) => c.bytes), [
        1,
        2,
        3,
        4,
        5,
        6,
        if (mode == 'multiple') ...[7, 8, 9, 10],
      ]);
      expect(
        result.map((c) => c.sequenceNumber),
        List.generate(result.length, (i) => i),
      );
      expect(result.where((c) => c.isLastChunk).single, result.last);
    });
  }

  test('每个 PCM16 包到达就交付可播内容，无需等待下一包或 DONE', () async {
    final body = StreamController<List<int>>();
    final engine = MimoTtsEngine(
      apiKey: 'fake',
      requireDone: true,
      httpClient: MockClient.streaming(
        (_, _) async => http.StreamedResponse(body.stream, 200),
      ),
    );
    final chunks = StreamIterator(
      engine
          .synthesize(
            const TtsRequest(requestKey: 'jitter', text: 'test'),
            SynthesisControl(),
            _pcm,
          )
          .cast<TtsAudioChunk>(),
    );
    addTearDown(() async {
      await chunks.cancel();
      await body.close();
      await engine.dispose();
    });
    final pcm = <int>[];
    for (final length in [7680, 15360, 2, 7680]) {
      final packet = List.generate(length, (i) => (pcm.length + i) % 251);
      final offset = pcm.isEmpty ? 0 : pcm.length - 2;
      pcm.addAll(packet);
      final data = base64Encode(packet);
      body.add(
        utf8.encode(
          'data: {"choices":[{"delta":{"audio":{"data":"$data"}}}]}\n\n',
        ),
      );
      expect(await chunks.moveNext(), isTrue);
      final chunk = chunks.current;
      expect(chunk.isLastChunk, isFalse);
      expect(chunk.bytes.length, pcm.length - 2 - offset);
      expect(chunk.bytes, pcm.sublist(offset, pcm.length - 2));
    }
    body.add(utf8.encode('data: [DONE]\n\n'));
    expect(await chunks.moveNext(), isTrue);
    expect(chunks.current.bytes, pcm.sublist(pcm.length - 2));
    expect(chunks.current.isLastChunk, isTrue);
    expect(await chunks.moveNext(), isFalse);
  });

  for (final status in [200, 401]) {
    test('bounded response $status stops reading and allows reuse', () async {
      var reads = 0;
      var calls = 0;
      final released = Completer<void>();
      Stream<List<int>> oversized() async* {
        try {
          reads++;
          yield List.filled(status == 200 ? 128 : 16383, 65);
          reads++;
          yield [66, 67];
          reads++;
          yield [68];
        } finally {
          released.complete();
        }
      }

      final engine = MimoTtsEngine(
        apiKey: 'fake',
        maxSseEventBytes: 128,
        httpClient: MockClient.streaming((_, _) async {
          if (++calls == 1) return http.StreamedResponse(oversized(), status);
          const event =
              'data: {"choices":[{"delta":{"audio":{"data":"AQI="}}}]}\n\n';
          return http.StreamedResponse(Stream.value(utf8.encode(event)), 200);
        }),
      );
      addTearDown(engine.dispose);
      Future<TtsAudioChunk> run() => engine
          .synthesize(
            const TtsRequest(requestKey: 'bounded', text: 'test'),
            SynthesisControl(),
            _pcm,
          )
          .cast<TtsAudioChunk>()
          .single;

      await expectLater(
        run(),
        throwsA(
          isA<TtsError>().having(
            (e) => e.code,
            'code',
            status == 200
                ? TtsErrorCode.unsupportedFormat
                : TtsErrorCode.authFailed,
          ),
        ),
      );
      await released.future.timeout(const Duration(seconds: 2));
      expect(reads, 2);
      expect((await run()).bytes, [1, 2]);
    });
  }

  for (final headers in [true, false]) {
    test(
      'cancel while waiting for ${headers ? 'headers' : 'idle SSE'} releases request',
      () async {
        final sent = Completer<http.Abortable>();
        final listening = Completer<void>();
        final released = Completer<void>();
        final body = StreamController<List<int>>(
          onListen: listening.complete,
          onCancel: released.complete,
        );
        final response = Completer<http.StreamedResponse>();
        final client = MockClient.streaming((request, _) {
          sent.complete(request as http.Abortable);
          return response.future;
        });
        final engine = MimoTtsEngine(apiKey: 'fake', httpClient: client);
        addTearDown(engine.dispose);
        final control = SynthesisControl();
        final result = engine
            .synthesize(
              const TtsRequest(requestKey: 'abort', text: 'hi'),
              control,
              _pcm,
            )
            .toList();
        final request = await sent.future;
        if (!headers) {
          response.complete(http.StreamedResponse(body.stream, 200));
          await listening.future;
          body.add(utf8.encode('data: {'));
        }
        control.cancel(CancelReason.stopCurrent);
        expect(await result.timeout(const Duration(seconds: 2)), isEmpty);
        await request.abortTrigger!.timeout(const Duration(seconds: 2));
        if (headers) response.complete(http.StreamedResponse(body.stream, 200));
        await released.future.timeout(const Duration(seconds: 2));
        await body.close();
      },
    );
  }

  test('loopback cancellation and overflow keep the client usable', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var sent = 0;
    const event = 'data: {"choices":[{"delta":{"audio":{"data":"AQI="}}}]}\n\n';
    server.listen((request) async {
      await request.drain<void>();
      final response = request.response;
      if (++sent == 1) {
        // 首个请求发出一个可交付块之后保持连接，不发送 EOF。
        response.bufferOutput = false;
        response.write(event + event);
        await response.flush();
        return;
      }
      if (sent == 2) {
        response.statusCode = 401;
      } else if (sent == 3) {
        // 未完成的超长事件不会主动发出 EOF，适配器必须自行结束等待。
        response.bufferOutput = false;
        response.write('data: ${'a' * 128}');
        await response.flush();
        return;
      } else {
        response.write(event);
      }
      await response.close();
    });
    final engine = MimoTtsEngine(
      apiKey: 'fake',
      maxSseEventBytes: 128,
      endpoint: 'http://127.0.0.1:${server.port}/',
    );
    addTearDown(engine.dispose);
    Stream<TtsAudioChunk> run(SynthesisControl control) => engine
        .synthesize(
          const TtsRequest(requestKey: 'loop', text: 'hello'),
          control,
          _pcm,
        )
        .cast<TtsAudioChunk>();
    final first = SynthesisControl();
    final chunks = await run(first)
        .map((chunk) {
          first.cancel(CancelReason.stopCurrent);
          return chunk;
        })
        .toList()
        .timeout(const Duration(seconds: 2));
    expect(chunks.single.isLastChunk, isFalse);
    await expectLater(
      run(SynthesisControl()).toList(),
      throwsA(
        isA<TtsError>().having((e) => e.code, 'code', TtsErrorCode.authFailed),
      ),
    );
    await expectLater(
      run(SynthesisControl()).toList().timeout(const Duration(seconds: 2)),
      throwsA(
        isA<TtsError>().having(
          (e) => e.code,
          'code',
          TtsErrorCode.unsupportedFormat,
        ),
      ),
    );
    expect((await run(SynthesisControl()).single).bytes, [1, 2]);
  });

  test(
    'a header deadline aborts transport and preserves timeout classification',
    () async {
      final sent = Completer<http.Abortable>();
      final engine = MimoTtsEngine(
        apiKey: 'fake',
        requestTimeout: const Duration(milliseconds: 20),
        httpClient: MockClient.streaming((request, _) async {
          final abortable = request as http.Abortable;
          sent.complete(abortable);
          await abortable.abortTrigger;
          throw http.RequestAbortedException(request.url);
        }),
      );
      addTearDown(engine.dispose);
      await expectLater(
        engine
            .synthesize(
              const TtsRequest(requestKey: 'deadline', text: 'hello'),
              SynthesisControl(),
              _pcm,
            )
            .toList(),
        throwsA(
          isA<TtsError>().having((e) => e.code, 'code', TtsErrorCode.timeout),
        ),
      );
      await (await sent.future).abortTrigger!.timeout(
        const Duration(seconds: 2),
      );
    },
  );

  test(
    'sends MiMo chat-completions PCM stream and decodes audio events',
    () async {
      late http.BaseRequest captured;
      final first = base64Encode([1, 2]);
      final second = base64Encode([3, 4, 5]);
      final client = MockClient((request) async {
        captured = request;
        final body = [
          'data: {"choices":[{"delta":{"audio":{"data":"$first"}}}]}',
          '',
          'data: {"choices":[{"delta":{"audio":{"data":"$second"}}}]}',
          '',
          'data: [DONE]',
          '',
        ].join('\n');
        return http.Response(body, 200);
      });
      final engine = MimoTtsEngine(apiKey: 'secret', httpClient: client);

      final chunks = await engine
          .synthesize(
            const TtsRequest(
              requestKey: 'mimo-1',
              text: '你好',
              voice: TtsVoice(voiceId: '冰糖'),
              params: {'mimoInstruction': '语速稍快'},
            ),
            SynthesisControl(),
            _pcm,
          )
          .cast<TtsAudioChunk>()
          .toList();

      expect(
        captured.url.toString(),
        'https://api.xiaomimimo.com/v1/chat/completions',
      );
      expect(captured.headers['authorization'], 'Bearer secret');
      final payload =
          jsonDecode((captured as http.Request).body) as Map<String, Object?>;
      expect(payload['stream'], isTrue);
      expect((payload['audio'] as Map<String, Object?>)['format'], 'pcm16');
      expect((payload['audio'] as Map<String, Object?>)['voice'], '冰糖');
      expect(payload['messages'], [
        {'role': 'user', 'content': '语速稍快'},
        {'role': 'assistant', 'content': '你好'},
      ]);
      expect(chunks.map((chunk) => chunk.bytes.toList()), [
        [1, 2],
        [3, 4, 5],
      ]);
      expect(chunks.last.isLastChunk, isTrue);
    },
  );

  test('maps an authentication response to authFailed', () async {
    final engine = MimoTtsEngine(
      apiKey: 'bad',
      httpClient: MockClient((_) async => http.Response('denied', 401)),
    );

    await expectLater(
      engine
          .synthesize(
            const TtsRequest(requestKey: 'mimo-2', text: 'hello'),
            SynthesisControl(),
            _pcm,
          )
          .toList(),
      throwsA(
        isA<TtsError>().having(
          (error) => error.code,
          'code',
          TtsErrorCode.authFailed,
        ),
      ),
    );
  });

  test('does not close an application-provided HTTP client', () async {
    final client = _CloseTrackingClient();
    final engine = MimoTtsEngine(apiKey: 'test-key', httpClient: client);

    await engine.dispose();

    expect(client.isClosed, isFalse);
  });
}

final class _CloseTrackingClient extends http.BaseClient {
  var isClosed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    throw UnimplementedError();
  }

  @override
  void close() {
    isClosed = true;
  }
}
