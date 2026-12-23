"""从启用 CPU 回执计时的 package_config.json 生成独立的首句事件计时副本。"""
import json
from pathlib import Path
import shutil
import sys
from urllib.parse import unquote, urlparse


def generate(config, out):
    out.mkdir(parents=True, exist_ok=False)
    packages = json.loads(config.read_text())
    trace = out/'first_completion.dart'
    trace.write_text("""import 'dart:io';

final _first = List<int>.filled(6, 0);
void markFirst(int step) {
  if (_first[step] == 0) _first[step] = DateTime.now().microsecondsSinceEpoch;
}
void saveFirst(String dir) {
  File('$dir/first.json').writeAsStringSync(_first.toString());
}
""")
    paths = {}
    for package in packages['packages']:
        name = package['name']
        if name not in ('stream_audio', 'stream_audio_desktop', 'tts_flow_flutter', 'tts_flow_dart'):
            continue
        uri = urlparse(package['rootUri'])
        if uri.scheme != 'file' or uri.netloc or package['packageUri'] != 'lib/':
            raise ValueError('Absolute file package required')
        paths[name] = out/name/'lib'
        shutil.copytree(Path(unquote(uri.path))/'lib', paths[name])
        package['rootUri'] = (out/name).as_uri()

    def patch(package, file, changes, library=None):
        path = paths[package]/file
        root = paths[package]/library if library else path
        root.write_text(f"import '{trace.as_uri()}';\n" + root.read_text())
        source = path.read_text()
        for anchor, replacement in changes:
            if source.count(anchor) != 1:
                raise ValueError(f'Unexpected source at {anchor}')
            source = source.replace(anchor, replacement)
        path.write_text(source)

    def mark(anchor, step, *, after=False):
        indent = anchor[:len(anchor)-len(anchor.lstrip())]
        call = f'{indent}markFirst({step});'
        return anchor, (anchor+'\n'+call if after else call+'\n'+anchor)

    patch('stream_audio', 'src/pcm_run.dart', [
        ('  void complete(SequenceStream current) {',
         '  void complete(SequenceStream current) {\n    markFirst(0);'),
        mark('    current._finish(const AudioResult(AudioOutcome.completed));', 1, after=True),
    ], 'src/player.dart')
    patch('tts_flow_flutter', 'src/stream_audio_output.dart', [
        mark('        _completed.add(', 2),
    ])
    # 完成和失败回调的清理逻辑相同，使用订阅名限定完成分支。
    cleanup = """              unawaited(_finishPhysicalPlayback(requestKey));
            },
            onDone: () {
              _playbackCompletionSubscriptions"""
    patch('tts_flow_dart', 'src/service/internal/tts_utterance_queue_mixin.dart', [
        mark('              emitRequestEvent(\n                TtsRequestEventType.requestPlaybackCompleted,', 3),
        ('                playedDuration: event.playedDuration,\n              );',
         '                playedDuration: event.playedDuration,\n              );\n              markFirst(4);'),
        (cleanup, cleanup.replace('\n', '\n              markFirst(5);\n', 1)),
    ])
    patch('stream_audio_desktop', 'stream_audio_desktop.dart', [
        ("        final file = File('$dir/delivery_cpu.bin');",
         "        saveFirst(dir);\n        final file = File('$dir/delivery_cpu.bin');"),
    ])
    (out/'package_config.json').write_text(json.dumps(packages))


if __name__ == '__main__':
    generate(Path(sys.argv[1]), Path(sys.argv[2]).resolve())
