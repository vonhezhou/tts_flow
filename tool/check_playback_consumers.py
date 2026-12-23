"""离线验证两个工作树在独立应用中的依赖边界和公开 API。"""

import json
from pathlib import Path
import shutil
import subprocess
import tempfile
from urllib.parse import urljoin


ROOT = Path(__file__).resolve().parents[1]
PLUGINS = {
    "android": "stream_audio_android",
    "ios": "stream_audio_darwin",
    "macos": "stream_audio_darwin",
    "linux": "stream_audio_linux",
    "windows": "stream_audio_windows",
}


def check(app, dependencies, source, expected, *, flutter):
    if flutter:
        subprocess.run(["flutter", "create", "--empty", "--no-pub",
                        "--platforms=" + ",".join(PLUGINS), str(app)], check=True)
        # 临时应用不依赖模板附带的 flutter_lints。
        (app / "analysis_options.yaml").unlink(missing_ok=True)
    else:
        app.mkdir()
    sdk = "flutter" if flutter else "dart"
    (app / "pubspec.yaml").write_text(f"""name: {app.name}
publish_to: none
environment:
  sdk: ^3.13.0
dependencies:
{dependencies}
""", encoding="utf-8")
    (app / ("lib/main.dart" if flutter else "main.dart")).write_text(source, encoding="utf-8")
    subprocess.run([sdk, "pub", "get", "--offline"], cwd=app, check=True)
    config = app / ".dart_tool/package_config.json"
    packages = json.loads(config.read_text(encoding="utf-8"))["packages"]
    roots = {p["name"]: urljoin(config.as_uri(), p["rootUri"]).rstrip("/")
             for p in packages}
    local = {name: uri for name, uri in roots.items()
             if name.startswith(("stream_audio", "tts_flow", "just_audio"))}
    if local != expected or ("flutter" in roots) != flutter:
        raise SystemExit(f"{app.name} 依赖边界异常: {local}, flutter={'flutter' in roots}")
    if flutter:
        manifest = app / ".flutter-plugins-dependencies"
        plugins = json.loads(manifest.read_text(encoding="utf-8"))["plugins"]
        for platform, name in PLUGINS.items():
            if name not in {p["name"] for p in plugins[platform]}:
                raise SystemExit(f"{app.name} 的 {platform} 缺少 {name}")
        subprocess.run(["flutter", "analyze", "--no-pub"], cwd=app, check=True)
    else:
        subprocess.run(["dart", "main.dart"], cwd=app, check=True)
    print(f"{app.name} passed", flush=True)


def main():
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory).resolve()
        audio = {}
        flow = {}
        for repo, packages, paths in [
            ("stream_audio", ["stream_audio", "stream_audio_platform_interface",
                              "stream_audio_desktop", *sorted(set(PLUGINS.values()))], audio),
            ("tts_flow", ["tts_flow_dart", "tts_flow_flutter"], flow),
        ]:
            for name in packages:
                path = Path(repo, "packages", name)
                source = ROOT if repo == "tts_flow" else ROOT.parent / repo
                shutil.copytree(source / "packages" / name, root / path,
                                ignore=shutil.ignore_patterns(".dart_tool", "build", "test",
                                                             ".gradle", "Pods", ".symlinks"))
                paths[name] = (root / path).as_uri()

        core = flow["tts_flow_dart"]
        check(root / "core_check", "  tts_flow_dart:\n    path: ../tts_flow/packages/tts_flow_dart",
              """import 'package:tts_flow_dart/tts_flow_dart.dart';

Future<void> main() async {
  final flow = TtsFlow(
    engine: SineTtsEngine(engineId: 'offline', supportsStreaming: true, chunkCount: 3),
    defaultOutput: MemoryOutput(),
  );
  await flow.init();
  try {
    flow.preferredFormat = TtsAudioFormat.pcm;
    final request = flow.speak('offline', utteranceId: 'one');
    final chunks = await request.chunks.toList();
    if (await request.synthesisResult is! TtsSynthesisCompletedResult ||
        !chunks.whereType<TtsAudioChunk>().any((chunk) => chunk.bytes.isNotEmpty)) {
      throw StateError('Missing synthesized audio');
    }
  } finally {
    await flow.dispose();
  }
}
""", {"tts_flow_dart": core}, flutter=False)
        sdk = "  flutter:\n    sdk: flutter"
        check(root / "audio_check", sdk + """
  stream_audio:
    path: ../stream_audio/packages/stream_audio""",
              """import 'package:stream_audio/stream_audio.dart';

Future<void> main() async {
  final sequence = await AudioSequence.create();
  try {
    await sequence.openStream(const Mp3Input());
    await sequence.stop();
  } finally {
    await sequence.dispose();
  }
}
""", audio, flutter=True)
        # 适配包声明的是 hosted 核心，显式选择本次工作树的版本。
        check(root / "adapter_check", sdk + """
  tts_flow_flutter:
    path: ../tts_flow/packages/tts_flow_flutter
dependency_overrides:
  tts_flow_dart:
    path: ../tts_flow/packages/tts_flow_dart""",
              """import 'package:tts_flow_flutter/tts_flow_flutter.dart';

Future<void> main() async {
  final output = StreamAudioOutput();
  await output.init();
  await output.dispose();
}
""", {**audio, **flow}, flutter=True)


if __name__ == "__main__":
    main()
