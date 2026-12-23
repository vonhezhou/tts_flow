"""给临时 worker.dart 的两处解码写入成功回执加发送前时间，不改变消息。"""
from pathlib import Path
import sys

source = Path(sys.argv[1]).read_text()
for before, after in [
    ("import 'dart:async';", "import 'dart:async';\nimport 'dart:io';"),
    ('  (int, Object)? pending;', '''  (int, Object)? pending;
  late final _replies = Int64List(16384 * 2);
  int _used = 0;
  void _recordReply(int id) {
    _replies[_used++] = id;
    _replies[_used++] = DateTime.now().microsecondsSinceEpoch;
  }'''),
    ("      if (method != 'acceptDecoded')", """      if (method == 'writeDecoded') _recordReply(id);
      if (method != 'acceptDecoded')"""),
    ('        send((write!.$1, null));', '''        if (write!.$2 is DecodedWrite) _recordReply(write.$1);
        send((write.$1, null));'''),
    ('          _decoders.clear();', '''          _decoders.clear();
          if (_used > 0) {
            final dir = Platform.environment['TTS_FLOW_SOAK_RESULTS']!;
            final file = File('$dir/replies.bin');
            file.createSync(exclusive: true);
            file.writeAsBytesSync(_replies.buffer.asUint8List(0, _used * 8));
          }'''),
]:
    if source.count(before) != 1:
        raise ValueError(f'Unexpected source at {before}')
    source = source.replace(before, after)
print(source)
