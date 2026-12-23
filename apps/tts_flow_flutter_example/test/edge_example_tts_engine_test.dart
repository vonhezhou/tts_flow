import 'dart:async';
import 'dart:typed_data';

import 'package:dart_edge_tts/dart_edge_tts.dart' as edge;
import 'package:dart_edge_tts/exceptions.dart' show WebsocketCloseException;
import 'package:flutter_test/flutter_test.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_flutter_example/edge_example_tts_engine.dart';

void main() {
  const spec = TtsAudioSpec.mp3();
  const request = TtsRequest(requestKey: 'request-1', text: '固定测试语句');

  test(
    'maps fetched voices and request options while retaining MP3 events',
    () async {
      final client = _FakeEdgeClient(
        () => Stream.fromIterable([
          edge.TtsAudioChunk('request-1', Uint8List.fromList([1, 2])),
          edge.TtsAudioChunk('request-1', Uint8List.fromList([3, 4])),
          const edge.TtsUtteranceCompleted('request-1'),
        ]),
      );
      final engine = EdgeExampleTtsEngine(client: client);
      await engine.init();
      expect((await engine.getDefaultVoice()).voiceId, 'zh-CN-XiaoxiaoNeural');
      expect(
        (await engine.getAvailableVoices(locale: 'en_US')).single.voiceId,
        'en-US-AriaNeural',
      );
      final arrivals = <String>[];
      engine.onFirstAudio = arrivals.add;
      final chunks = await engine
          .synthesize(
            const TtsRequest(
              requestKey: 'request-1',
              text: '固定测试语句',
              options: TtsOptions(speed: 1.2, volume: 0.8, pitch: 1.1),
            ),
            SynthesisControl(),
            spec,
          )
          .cast<TtsAudioChunk>()
          .toList();
      expect(arrivals, ['request-1']);
      expect(chunks.map((c) => c.bytes.toList()), [
        [1, 2],
        [3, 4],
      ]);
      expect(chunks.map((c) => c.sequenceNumber), [0, 1]);
      expect(chunks.map((c) => c.isLastChunk), [false, true]);
      expect(
        chunks.every((c) => c.requestKey == 'request-1' && c.audioSpec == spec),
        isTrue,
      );
      expect(client.lastUtterance?.text, request.text);
      expect(client.lastOptions?.rate, 1.2);
      expect(client.lastOptions?.volume, 0.8);
      expect(client.lastOptions?.pitch, 1.1);
      await engine.dispose();
      expect(client.closed, isTrue);
    },
  );

  test(
    'rejects unsupported format before starting a provider stream',
    () async {
      final client = _FakeEdgeClient(Stream.empty);
      final engine = EdgeExampleTtsEngine(client: client);
      await engine.init();
      await expectLater(
        engine.synthesize(
          request,
          SynthesisControl(),
          TtsAudioSpec.pcm(const PcmDescriptor.s16Mono24KHz()),
        ),
        emitsError(
          isA<TtsError>().having(
            (e) => e.code,
            'code',
            TtsErrorCode.formatNegotiationFailed,
          ),
        ),
      );
      expect(client.lastUtterance, isNull);
      await engine.dispose();
    },
  );

  for (final audio in [false, true]) {
    test(
      'does not accept ${audio ? 'incomplete' : 'empty'} synthesis',
      () async {
        final client = _FakeEdgeClient(
          () => Stream.fromIterable([
            if (audio)
              edge.TtsAudioChunk('request-1', Uint8List.fromList([1, 2])),
            if (!audio) const edge.TtsUtteranceCompleted('request-1'),
          ]),
        );
        final engine = EdgeExampleTtsEngine(client: client);
        await engine.init();
        await expectLater(
          engine.synthesize(request, SynthesisControl(), spec),
          emitsError(isA<TtsError>()),
        );
        await engine.dispose();
      },
    );
  }

  test('streams the first packet without waiting for EOF', () async {
    final source = StreamController<edge.TtsEvent>();
    final opened = Completer<void>();
    final client = _FakeEdgeClient(() {
      opened.complete();
      return source.stream;
    });
    final engine = EdgeExampleTtsEngine(client: client);
    await engine.init();
    addTearDown(engine.dispose);
    final frame = Uint8List(144)..setAll(0, [0xff, 0xf3, 0x64, 0xc0]);
    final packet = Uint8List.fromList([for (var i = 0; i < 5; i++) ...frame]);
    final first = Completer<void>();
    final chunks = engine
        .synthesize(request, SynthesisControl(), spec)
        .cast<TtsAudioChunk>()
        .map((c) {
          if (!first.isCompleted) first.complete();
          return c;
        })
        .toList();
    await opened.future;
    source.add(edge.TtsAudioChunk('request-1', packet));
    await first.future.timeout(const Duration(seconds: 1));
    source.add(const edge.TtsUtteranceCompleted('request-1'));
    await source.close();
    final result = await chunks;
    expect(result.expand((e) => e.bytes), orderedEquals(packet));
    expect(result.map((e) => e.isLastChunk), [false, true]);
  });

  for (final (mode, code, reason) in [
    ('before audio', 1002, null),
    ('partial', 1002, null),
    ('explicit', 1002, 'bad frame'),
    ('different code', 1008, null),
  ]) {
    test('forwards SDK failure without another subscription: $mode', () async {
      final failure = edge.TtsSynthesisException(
        request.requestKey,
        WebsocketCloseException(code, reason),
      );
      var attempts = 0;
      final client = _FakeEdgeClient(() async* {
        attempts++;
        if (mode == 'partial') {
          yield edge.TtsAudioChunk('request-1', Uint8List(1));
        }
        throw failure;
      });
      final engine = EdgeExampleTtsEngine(client: client);
      await engine.init();
      addTearDown(engine.dispose);
      await expectLater(
        engine.synthesize(request, SynthesisControl(), spec),
        emitsError(
          isA<TtsError>()
              .having((e) => e.code, 'code', TtsErrorCode.networkError)
              .having((e) => e.cause, 'cause', same(failure)),
        ),
      );
      expect(attempts, 1);
    });
  }

  test(
    'cancellation stops a silent transport without waiting for an audio event',
    () async {
      var canceled = false;
      final transport = StreamController<edge.TtsEvent>(
        onCancel: () => canceled = true,
      );
      final client = _FakeEdgeClient(() => transport.stream);
      final engine = EdgeExampleTtsEngine(client: client);
      await engine.init();
      final control = SynthesisControl();
      final done = engine.synthesize(request, control, spec).toList();
      await Future<void>.delayed(Duration.zero);
      control.cancel(CancelReason.stopCurrent);
      expect(await done.timeout(const Duration(seconds: 1)), isEmpty);
      expect(canceled, isTrue);
      await transport.close();
      await engine.dispose();
    },
  );
}

class _FakeEdgeClient extends edge.EdgeTts {
  _FakeEdgeClient(this.events);
  final Stream<edge.TtsEvent> Function() events;
  edge.TtsUtterance? lastUtterance;
  edge.TtsOptions? lastOptions;
  bool closed = false;

  @override
  Future<List<edge.Voice>> listVoices({bool refresh = false}) async => [
    for (final (name, locale) in [
      ('en-US-AriaNeural', 'en-US'),
      ('zh-CN-XiaoxiaoNeural', 'zh-CN'),
    ])
      edge.Voice(
        name: name,
        shortName: name,
        locale: locale,
        gender: 'Female',
        status: 'GA',
      ),
  ];

  @override
  Stream<edge.TtsEvent> stream(
    edge.TtsUtterance utterance, {
    required edge.Voice voice,
    edge.TtsOptions options = const edge.TtsOptions(),
  }) {
    lastUtterance = utterance;
    lastOptions = options;
    return events();
  }

  @override
  Future<void> close() async => closed = true;
}
