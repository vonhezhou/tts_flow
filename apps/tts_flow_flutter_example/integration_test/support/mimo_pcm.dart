import 'dart:math' as math;
import 'dart:typed_data';

/// 24 kHz 单声道 PCM16LE。以 10 ms RMS 窗口记录低能量区间 [起点, 终点)，单位毫秒。
/// 只用于分析源录音，不推断句界、不修改播放数据。
List<List<num>> quietIntervalsMs(Uint8List pcm, {required int dbfs}) {
  if (pcm.length.isOdd) throw const FormatException('Partial PCM16 sample');
  final samples = ByteData.sublistView(pcm);
  final limit = 32768 * 32768 * math.pow(10, dbfs / 10);
  final intervals = <List<num>>[];
  final count = pcm.length ~/ 2;
  int? start;
  void close(int end) {
    final from = start;
    if (from != null && end - from >= 2400) {
      intervals.add([from / 24, end / 24]);
    }
    start = null;
  }

  for (var i = 0; i < count; i += 240) {
    final end = math.min(i + 240, count);
    var energy = 0;
    for (var j = i; j < end; j++) {
      final value = samples.getInt16(j * 2, Endian.little);
      energy += value * value;
    }
    if (energy <= limit * (end - i)) {
      start ??= i;
    } else {
      close(i);
    }
  }
  close(count);
  return intervals;
}
