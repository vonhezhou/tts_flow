import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter_example/reader/mimo_reader_engine.dart';

import '../../integration_test/support/provider_sse.dart';

const _pcm = TtsAudioSpec.pcm(
  PcmDescriptor(sampleRateHz: 24000, bitsPerSample: 16, channels: 1),
);
final _done = utf8.encode('data: [DONE]\n\n');

void main() {
  late int calls;
  late MimoReaderEngine engine;
  late int bytes;
  late bool complete;
  setUp(() {
    calls = 0;
    bytes = 8000;
    complete = true;
    final client = MockClient.streaming((request, _) async {
      calls++;
      final audio = Uint8List(bytes)..first = calls;
      return http.StreamedResponse(
        Stream.fromIterable([audioEvent(false, audio), if (complete) _done]),
        200,
      );
    });
    engine = MimoReaderEngine.withClient(client);
    addTearDown(() async {
      await engine.dispose();
      client.close();
    });
  });
  Stream<TtsAudioChunk> read(
    String text, {
    String? id,
    String voice = 'mimo_default',
    SynthesisControl? control,
  }) => engine
      .synthesize(
        TtsRequest(
          requestKey: id ?? text,
          text: text,
          voice: TtsVoice(voiceId: voice),
        ),
        control ?? SynthesisControl(),
        _pcm,
      )
      .cast<TtsAudioChunk>();

  test(
    'cached PCM rebinds identity and is isolated from downstream writes',
    () async {
      final first = await read('A').toList();
      final replay = await read('A', id: 'new').toList();
      expect(
        replay.expand((c) => c.bytes),
        orderedEquals(first.expand((c) => c.bytes)),
      );
      expect(replay.every((c) => c.requestKey == 'new'), isTrue);
      expect(replay.map((c) => c.sequenceNumber), [0, 1]);
      expect(replay.map((c) => c.isLastChunk), [false, true]);
      replay.first.bytes[0] = 99;
      expect((await read('A').first).bytes.first, 1);
      await read('A', voice: 'other').drain<void>();
      expect(calls, 2);
    },
  );

  test('partial disconnect and cancelled audio are never reused', () async {
    complete = false;
    await expectLater(
      read('B').drain<void>(),
      throwsA(
        isA<TtsError>().having(
          (e) => e.code,
          'code',
          TtsErrorCode.networkError,
        ),
      ),
    );
    complete = true;
    final control = SynthesisControl();
    await read(
      'B',
      control: control,
    ).listen((_) => control.cancel(CancelReason.stopCurrent)).asFuture<void>();
    await read('B').drain<void>();
    expect(calls, 3);
  });

  test(
    'least recently read item is evicted and oversized audio only streams',
    () async {
      for (var i = 0; i < 16; i++) {
        await read('$i').drain<void>();
      }
      await read('0').drain<void>();
      await read('16').drain<void>();
      await read('0').drain<void>();
      expect(calls, 17);
      await read('1').drain<void>();
      expect(calls, 18);
      bytes = 512 * 1024 + 2;
      await read('big').drain<void>();
      await read('big').drain<void>();
      expect(calls, 20);
    },
  );
  test('缓存只持有有效 PCM，淘汰后底层缓冲区也受总预算限制', () async {
    bytes = 360960;
    for (var i = 0; i < 6; i++) {
      await read('$i').drain<void>();
    }
    expect(engine.cachedBufferBytes, 5 * bytes);
    await read('1').drain<void>();
    expect(calls, 6);
  });

  test('PCM byte budget evicts before the entry count limit', () async {
    bytes = 512 * 1024;
    for (var i = 0; i < 5; i++) {
      await read('$i').drain<void>();
    }
    await read('0').drain<void>();
    expect(calls, 6);
  });
}
