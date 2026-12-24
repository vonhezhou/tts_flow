#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
src="$(python3 -B tool/stream_audio_source.py)"/packages/stream_audio_darwin/darwin/stream_audio_darwin/Sources/stream_audio_darwin
sdk=$(cd "$(dirname "$(command -v flutter)")/.." && pwd -P)
framework="$sdk/bin/cache/artifacts/engine/darwin-x64/FlutterMacOS.xcframework/macos-arm64_x86_64"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
# 仅在可选对照构建的临时副本加入 prepare，仓库里的播放器源码保持原样。
if [ "${1:-}" = --compare ]; then
  awk '
    /^        node[.]play[(][)]$/ {
      n++
      print "        if CommandLine.arguments.contains(\"--prepare\") { node.prepare(withFrameCount: AVAudioFrameCount(min(maxBlock, scheduled))) }"
    }
    { print }
    END { if (n != 1) exit 1 }
  ' "$src/PcmOutput.swift" > "$out/Startup.swift"
else
  cp "$src/PcmOutput.swift" "$out/Startup.swift"
fi
cat tool/pcm_startup_macos.swift >> "$out/Startup.swift"
swiftc -parse-as-library -F "$framework" -framework FlutterMacOS -Xlinker -rpath -Xlinker "$framework" \
  "$out/Startup.swift" "$src/NativeOutput.swift" "$src/OutputGuard.swift" "$src/DefaultOutputObserver.swift" -o "$out/probe"
if [ "${1:-}" = --compare ]; then
  for pass in 1 2 3; do
    "$out/probe"
    "$out/probe" --prepare
  done
else
  "$out/probe"
  "$out/probe" --split
fi
