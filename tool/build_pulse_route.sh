#!/bin/sh
# 与 Linux flutter_tester 使用同版 SDK。保留现有测试的编译期路由分支。
set -eu
: "${FLUTTER_ROOT:?Set FLUTTER_ROOT to the matching SDK}"
: "${1:?Usage: build_pulse_route.sh OUTPUT_DIRECTORY}"
mkdir -p "$1"
out=$(cd "$1" && pwd)
cd "$(dirname "$0")/.."
cache="$FLUTTER_ROOT/bin/cache"
build_case() {
  mode=$1
  shift
  "$cache/dart-sdk/bin/dartaotruntime" \
    "$cache/dart-sdk/bin/snapshots/frontend_server_aot.dart.snapshot" \
    --sdk-root "$cache/artifacts/engine/common/flutter_patched_sdk/" \
    --target=flutter --packages "$PWD/.dart_tool/package_config.json" \
    --output-dill "$out/$mode.dill" -DFLUTTER_TEST=true "$@" \
    packages/tts_flow_flutter/tool/pulse_route_test.dart
}
case "${TTS_FLOW_LOOKAHEAD:-}" in
  mixed)
    python3 -B tool/linux_mixed.py "$out" --prepare
    build_case MIXED -DFLOW_REQUESTS=180 -DFLOW_SIGNALS=signals.json
    exit 0
    ;;
  route3)
    build_case ROUTE3 -DFLOW_ROUTE_THREE=true
    exit 0
    ;;
  soak3)
    build_case SOAK3 -DFLOW_SHORT_SOAK=true
    exit 0
    ;;
  short|1|tail|repeat)
    build_case AHEAD2 -DPULSE_LOOKAHEAD=2
    build_case AHEAD3 -DPULSE_LOOKAHEAD=3
    exit 0
    ;;
esac
build_case CONTROL
build_case STEREO -DPULSE_WAVE=true
build_case MONO -DPULSE_WAVE=true -DPULSE_MONO=true
build_case RESTART -DPULSE_RESTART=true
build_case REMOVE -DPULSE_REMOVE=true
