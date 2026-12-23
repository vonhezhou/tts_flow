import 'dart:convert';

import 'package:test/test.dart';
import 'package:tts_flow_mimo/src/mimo_sse_audio_decoder.dart';

void main() {
  const decoder = MimoSseAudioDecoder();

  test('event budget resets across coalesced and byte-split CRLF', () async {
    final event = ': 语音\r\ndata: ${_audioEvent([7, 8])}\r\n';
    final size = utf8.encode(event.replaceAll('\r\n', '\n')).length;
    final bytes = utf8.encode('$event\r\n$event\r\n');
    for (final input in [
      Stream<List<int>>.value(bytes),
      Stream.fromIterable(bytes.map((b) => [b])),
    ]) {
      final exact = MimoSseAudioDecoder(maxEventBytes: size);
      expect(await exact.decode(input).toList(), [
        [7, 8],
        [7, 8],
      ]);
    }
    final small = MimoSseAudioDecoder(maxEventBytes: size - 1);
    await expectLater(
      small.decode(Stream.value(bytes)).toList(),
      throwsFormatException,
    );
  });

  test('DONE releases the source without waiting for HTTP EOF', () async {
    var reads = 0;
    Stream<List<int>> input() async* {
      reads++;
      yield utf8.encode('data: ${_audioEvent([1, 2])}\n\ndata: [DONE]\n\n');
      reads++;
      yield utf8.encode('data: broken\n\n');
    }

    expect(await decoder.decode(input()).single, [1, 2]);
    expect(reads, 1);
  });

  test('decodes fragmented CRLF events and ignores terminal markers', () async {
    final payload = _audioEvent([1, 2, 3]);
    final stream = Stream<List<int>>.fromIterable([
      utf8.encode('data: ${payload.substring(0, 12)}'),
      utf8.encode('${payload.substring(12)}\r\n\r\ndata: [DONE]\r\n\r\n'),
    ]);

    final chunks = await decoder.decode(stream).toList();

    expect(chunks, hasLength(1));
    expect(chunks.single, [1, 2, 3]);
  });

  test(
    'decodes the final event when the stream has no trailing blank line',
    () async {
      final stream = Stream<List<int>>.value(
        utf8.encode('data: ${_audioEvent([4, 5])}'),
      );

      final chunks = await decoder.decode(stream).toList();

      expect(chunks.single, [4, 5]);
    },
  );

  test('ignores non-audio events', () async {
    final stream = Stream<List<int>>.value(
      utf8.encode('data: {"choices":[{"delta":{"content":"ready"}}]}\n\n'),
    );

    await expectLater(decoder.decode(stream), emitsDone);
  });
}

String _audioEvent(List<int> bytes) {
  return jsonEncode({
    'choices': [
      {
        'delta': {
          'audio': {'data': base64Encode(bytes)},
        },
      },
    ],
  });
}
