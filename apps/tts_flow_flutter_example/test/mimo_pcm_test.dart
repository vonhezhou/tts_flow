import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import '../integration_test/support/mimo_pcm.dart';

void main() {
  test('keeps exact duration for silence including a partial final window', () {
    expect(quietIntervalsMs(Uint8List(105 * 48), dbfs: -50), [
      [0, 105],
    ]);
    expect(
      () => quietIntervalsMs(Uint8List(1), dbfs: -50),
      throwsFormatException,
    );
  });

  test('separates soft speech from quiet runs and ignores brief dips', () {
    final pcm = Uint8List(300 * 48);
    final data = ByteData.sublistView(pcm);
    for (var i = 100 * 48; i < 110 * 48; i += 2) {
      data.setInt16(i, -200, Endian.little);
    }
    data.setInt16(190 * 48, -32768, Endian.little);
    expect(quietIntervalsMs(pcm, dbfs: -50), [
      [0, 100],
      [200, 300],
    ]);
    expect(quietIntervalsMs(pcm, dbfs: -40), [
      [0, 190],
      [200, 300],
    ]);
  });
}
