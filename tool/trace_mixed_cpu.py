"""对 delivery 和 reply 两个临时 Dart 文件附加应用线程 CPU 采样。"""
from pathlib import Path
import sys

path = Path(sys.argv[1])
source = path.read_text()
probe = """final _replyClock = DynamicLibrary.open('libstream_audio_linux.so')
    .lookupFunction<Int64 Function(Int32, Int32), int Function(int, int)>('flow_reply_clock');
"""
worker = path.name == 'worker.dart'
anchor = 'typedef WatchOutput' if worker else 'abstract class DesktopAudio'
changes = [
    ("import 'dart:async';", "import 'dart:async';\nimport 'dart:ffi';"),
    (anchor, probe + anchor),
]
if worker:
    changes += [
        ('Int64List(16384 * 2)', 'Int64List(16384 * 4)'),
        ('    _replies[_used++] = id;', '''    _replies[_used++] = id;
    _replies[_used++] = DateTime.now().microsecondsSinceEpoch;
    _replies[_used++] = _replyClock(id, 1);'''),
        ('replies.bin', 'reply_cpu.bin'),
    ]
else:
    changes += [
        ('Int64List(16384 * 7)', 'Int64List(16384 * 9)'),
        ('    trace[owner._used++] = owner._id + 1;', '''    if (_replyClock(owner._id + 1, 0) != 0) throw StateError('Clock registration');
    trace[owner._used++] = owner._id + 1;
    trace[owner._used++] = 0;
    trace[owner._used++] = 0;'''),
        ('_delivery[_used - 2]', '_delivery[_used - 4]'),
        ('          _delivery[_used - 1] = DateTime.now()', '''          _delivery[_used - 3] = DateTime.now().microsecondsSinceEpoch;
          _delivery[_used - 2] = _replyClock(reply.$1, 2);
          _delivery[_used - 1] = DateTime.now()'''),
        ('delivery.bin', 'delivery_cpu.bin'),
    ]
for before, after in changes:
    if source.count(before) != 1:
        raise ValueError(f'Unexpected source at {before}')
    source = source.replace(before, after)
print(source)
