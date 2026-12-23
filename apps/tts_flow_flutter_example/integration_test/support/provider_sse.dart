import 'dart:convert';

List<int> audioEvent(bool gemini, List<int> bytes) {
  final data = base64Encode(bytes);
  final json = gemini
      ? '{"candidates":[{"content":{"role":"model","parts":[{"inlineData":{"mimeType":"audio/L16;codec=pcm;rate=24000","data":"$data"}}]}}]}'
      : '{"choices":[{"delta":{"audio":{"data":"$data"}}}]}';
  return utf8.encode('data: $json\n\n');
}

final geminiStop = utf8.encode(
  'data: {"candidates":[{"finishReason":"STOP"}]}\n\n',
);
