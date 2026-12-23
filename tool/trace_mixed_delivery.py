"""临时桌面包的应用侧交付计时。仅用于无撤销、无重播的独立解码连续流。"""
from pathlib import Path
import sys

source = Path(sys.argv[1]).read_text()
for before, after in [
    ('  int _nextKey = 0;', '''  int _nextKey = 0;
  late final _delivery = Int64List(16384 * 7);
  int _used = 0;
  int _receivedUs = 0;
  int _previousAckUs = 0;'''),
    ('      await _receive!(format, count);', '''      _receivedUs = DateTime.now().microsecondsSinceEpoch;
      await _receive!(format, count);'''),
    ("        _send((0, 'acceptDecoded'", """        _previousAckUs = DateTime.now().microsecondsSinceEpoch;
        _send((0, 'acceptDecoded'"""),
    ("    return _parent!._call('writeDecoded'", """    final owner = _parent!;
    final trace = owner._delivery;
    trace[owner._used++] = _key;
    trace[owner._used++] = length;
    trace[owner._used++] = _previousAckUs;
    trace[owner._used++] = _receivedUs;
    trace[owner._used++] = DateTime.now().microsecondsSinceEpoch;
    trace[owner._used++] = owner._id + 1;
    trace[owner._used++] = 0;
    return owner._call('writeDecoded'"""),
    ('      case Reply reply:', """      case Reply reply:
        if (_used > 0 && _delivery[_used - 2] == reply.$1) {
          _delivery[_used - 1] = DateTime.now().microsecondsSinceEpoch;
        }"""),
    ("      await _call('dispose', 0);", """      await _call('dispose', 0);
      if (_used > 0) {
        final dir = Platform.environment['TTS_FLOW_SOAK_RESULTS']!;
        final file = File('$dir/delivery.bin');
        file.createSync(exclusive: true);
        file.writeAsBytesSync(_delivery.buffer.asUint8List(0, _used * 8));
      }"""),
]:
    if source.count(before) != 1:
        raise ValueError(f'Unexpected source at {before}')
    source = source.replace(before, after)
print(source)
