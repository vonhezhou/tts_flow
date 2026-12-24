"""验证独立应用中的 Git 版本、依赖边界和公开 API。"""

import argparse
import json
import re
from pathlib import Path
import shutil
import subprocess
import tempfile
from urllib.parse import unquote, urljoin, urlparse


ROOT = Path(__file__).resolve().parents[1]
PLUGINS = {
    "android": "stream_audio_android",
    "ios": "stream_audio_darwin",
    "macos": "stream_audio_darwin",
    "linux": "stream_audio_linux",
    "windows": "stream_audio_windows",
}


AUDIO_URL = "https://github.com/vonhezhou/stream_audio.git"
FLOW_URL = "https://github.com/vonhezhou/tts_flow.git"


def audio_revision():
    # 工作区可直接引用插件子包，但所有声明必须与主包固定在同一提交。
    refs = set()
    for spec in [ROOT / "packages/tts_flow_flutter/pubspec.yaml",
                 ROOT / "apps/tts_flow_flutter_example/pubspec.yaml"]:
        text = spec.read_text(encoding="utf-8")
        names = re.findall(r"^  (stream_audio\w*):$", text, re.M)
        for name in names:
            match = re.search(rf"^  {name}:\n    git:\n      url: {re.escape(AUDIO_URL)}\n"
                              rf"      ref: ([0-9a-f]{{40}})\n      path: packages/{name}$", text, re.M)
            if not match:
                raise SystemExit(f"Invalid Git pin for {name} in {spec}")
            refs.add(match[1])
    if len(refs) != 1:
        raise SystemExit(f"Expected one stream_audio revision: {refs}")
    return refs.pop()


def git_dependency(name, url, revision):
    return f"  {name}:\n    git:\n      url: {url}\n      ref: {revision}\n      path: packages/{name}"


def check(app, dependencies, source, expected, *, flutter, online=False):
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
    subprocess.run([sdk, "pub", "get"] + ([] if online else ["--offline"]), cwd=app, check=True)
    config = app / ".dart_tool/package_config.json"
    packages = json.loads(config.read_text(encoding="utf-8"))["packages"]
    roots = {p["name"]: urljoin(config.as_uri(), p["rootUri"]).rstrip("/")
             for p in packages}
    local = {name: uri for name, uri in roots.items()
             if name.startswith(("stream_audio", "tts_flow", "just_audio"))}
    if set(local) != set(expected) or ("flutter" in roots) != flutter:
        raise SystemExit(f"{app.name} 依赖边界异常: {local}, flutter={'flutter' in roots}")
    for name, revision in expected.items():
        package = Path(unquote(urlparse(local[name]).path))
        if revision.startswith("file:"):
            if local[name] != revision:
                raise SystemExit(f"{name} is not from the isolated copy")
        else:
            actual = subprocess.check_output(["git", "-C", str(package), "rev-parse", "HEAD"],
                                             text=True).strip()
            if actual != revision or package.parts[-2:] != ("packages", name):
                raise SystemExit(f"{name} expected {revision}, got {actual} at {package}")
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
    parser = argparse.ArgumentParser()
    parser.add_argument("--git-ref", help="Use this pushed tts_flow commit instead of local sources")
    ref = parser.parse_args().git_ref
    if ref and not re.fullmatch("[0-9a-f]{40}", ref):
        parser.error("--git-ref requires a full commit SHA")
    revision = audio_revision()
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory).resolve()
        audio = {name: revision for name in ["stream_audio", "stream_audio_platform_interface",
                                             "stream_audio_desktop", *PLUGINS.values()]}
        flow = {}
        for name in ("tts_flow_dart", "tts_flow_flutter"):
            dest = root / "tts_flow/packages" / name
            if not ref:
                shutil.copytree(ROOT / "packages" / name, dest,
                                ignore=shutil.ignore_patterns(".dart_tool", "build", "test",
                                                             ".gradle", "Pods", ".symlinks"))
            flow[name] = ref or dest.as_uri()

        def dependency(name):
            if ref:
                return git_dependency(name, FLOW_URL, ref)
            return f"  {name}:\n    path: ../tts_flow/packages/{name}"

        check(root / "core_check", dependency("tts_flow_dart"),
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
""", {"tts_flow_dart": flow["tts_flow_dart"]}, flutter=False, online=bool(ref))
        sdk = "  flutter:\n    sdk: flutter"
        check(root / "audio_check", sdk + "\n" + git_dependency("stream_audio", AUDIO_URL, revision),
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
""", audio, flutter=True, online=bool(ref))
        check(root / "adapter_check", sdk + "\n" + dependency("tts_flow_flutter"),
              """import 'package:tts_flow_flutter/tts_flow_flutter.dart';

Future<void> main() async {
  final output = StreamAudioOutput();
  await output.init();
  await output.dispose();
}
""", {**audio, **flow}, flutter=True, online=bool(ref))


if __name__ == "__main__":
    main()
