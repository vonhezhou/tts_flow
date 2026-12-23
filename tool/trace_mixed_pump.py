"""在临时桌面包副本记录短队列回执、合并等待和补写时刻。"""
from pathlib import Path
import sys

source = Path(sys.argv[1]).read_text()
for before, after in [
    ('  int get free =>', '''  final _clock = Stopwatch()..start();
  final _blocks = Int64List(16384 * 3);
  int _blockUsed = 0;
  final _trace = Int64List(131072 * 8);
  int _used = 0;
  void _record(int start, int collected, int held, bool waiting) {
    final end = _clock.elapsedMicroseconds;
    final frame = input.bytesPerFrame;
    _trace[_used++] = start;
    _trace[_used++] = collected;
    _trace[_used++] = end;
    _trace[_used++] = (played + scheduled) ~/ frame;
    _trace[_used++] = played ~/ frame;
    _trace[_used++] = length ~/ frame;
    _trace[_used++] = held;
    _trace[_used++] = waiting ? 1 : 0;
  }

  int get free =>'''),
    ('      output.close();', '''      output.close();
      final dir = Platform.environment['TTS_FLOW_SOAK_RESULTS']!;
      if (_blockUsed > 0) {
        final blocks = File('$dir/blocks.bin');
        blocks.createSync(exclusive: true);
        blocks.writeAsBytesSync(_blocks.buffer.asUint8List(0, _blockUsed * 8));
      }
      final file = File('$dir/pump.bin');
      file.createSync(exclusive: true);
      file.writeAsBytesSync(_trace.buffer.asUint8List(0, _used * 8));'''),
    ('  DecodedWrite(this.bytes);', '''  DecodedWrite(this.bytes);
  final receivedUs = DateTime.now().microsecondsSinceEpoch;'''),
    ('      return data.offset == data.bytes.length;', '''      if (data.offset != data.bytes.length) return false;
      _blocks[_blockUsed++] = (played + scheduled + length) ~/ input.bytesPerFrame;
      _blocks[_blockUsed++] = data.receivedUs;
      _blocks[_blockUsed++] = DateTime.now().microsecondsSinceEpoch;
      return true;'''),
    ('    final returned = output.collect();', '''    final start = _clock.elapsedMicroseconds;
    final returned = output.collect();
    final collected = _clock.elapsedMicroseconds;
    var held = 0;'''),
    ('          // 后继未封口时也保留合并', '''          held = count ~/ frame;
          // 后继未封口时也保留合并'''),
    ('    final done = eof && length + scheduled == 0;', '''    _record(start, collected, held, afterCollect != null);
    final done = eof && length + scheduled == 0;'''),
]:
    if source.count(before) != 1:
        raise ValueError(f'Unexpected source at {before}')
    source = source.replace(before, after)
print(source)
