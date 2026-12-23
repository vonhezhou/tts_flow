import 'dart:convert';
import 'dart:typed_data';

/// Decodes MiMo's Server-Sent Events into raw PCM audio chunks.
///
/// Input boundaries are transport-dependent, so this parser buffers bytes until
/// an SSE event boundary is available and also processes a final unterminated
/// event when the response stream closes.
final class MimoSseAudioDecoder {
  const MimoSseAudioDecoder({this.maxEventBytes = 1024 * 1024});

  final int maxEventBytes;

  Stream<Uint8List> decode(
    Stream<List<int>> stream, {
    bool requireDone = false,
  }) async* {
    // 按原始字节找空行，跨块保留 CRLF 状态。只在事件完整时解码 UTF-8，
    // 避免把传输块大小当成事件长度或反复复制未完成的长字符串。
    final event = BytesBuilder();
    var afterCr = false;
    var hasText = false;
    await for (final bytes in stream) {
      for (final byte in bytes) {
        if (afterCr && byte == 10) {
          afterCr = false;
          continue;
        }
        afterCr = byte == 13;
        final newline = afterCr || byte == 10;
        if (newline && !hasText) {
          if (event.isEmpty) continue;
          final data = _data(event.takeBytes());
          if (data == '[DONE]') return;
          final audio = _decodeData(data);
          if (audio != null) yield audio;
          continue;
        }
        if (event.length >= maxEventBytes) {
          throw FormatException('MiMo SSE event exceeds $maxEventBytes bytes.');
        }
        event.addByte(newline ? 10 : byte);
        hasText = !newline;
      }
    }
    if (event.isNotEmpty) {
      final data = _data(event.takeBytes());
      if (data == '[DONE]') return;
      final audio = _decodeData(data);
      if (audio != null) yield audio;
    }
    if (requireDone) throw StateError('MiMo stream ended before [DONE].');
  }

  String _data(Uint8List bytes) {
    return utf8
        .decode(bytes)
        .split('\n')
        .where((line) => line.startsWith('data:'))
        .map((line) => line.substring(5).trim())
        .join('\n');
  }

  Uint8List? _decodeData(String data) {
    if (data.isEmpty || data == '[DONE]') {
      return null;
    }

    final payload = jsonDecode(data);
    if (payload is! Map<String, Object?>) {
      throw const FormatException('MiMo SSE event must contain a JSON object.');
    }
    final choices = payload['choices'];
    if (choices is! List<Object?> || choices.isEmpty) {
      return null;
    }
    final firstChoice = choices.first;
    if (firstChoice is! Map<String, Object?>) {
      return null;
    }
    final delta = firstChoice['delta'];
    if (delta is! Map<String, Object?>) {
      return null;
    }
    final audio = delta['audio'];
    if (audio is! Map<String, Object?>) {
      return null;
    }
    final encoded = audio['data'];
    if (encoded is! String || encoded.isEmpty) {
      return null;
    }
    return base64Decode(encoded);
  }
}
