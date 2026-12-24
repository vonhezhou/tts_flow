# tts_flow_flutter

Flutter 3.47+ 和 Dart 3.13+。在工作区根目录运行 `flutter pub get` 即可，无需克隆相邻仓库或配置 SSH。插件及实现包固定使用 [stream_audio v0.1.0](https://github.com/vonhezhou/stream_audio/tree/224aa7637c1a295b755dbae0badfa3354249a4d1)。适配包当前通过 Git 分发，仍未开放 pub.dev 发布。

### 独立项目接入

下面以 MiMo 为例。使用 Gemini 时将 `tts_flow_mimo` 换成 `tts_flow_gemini`，同时替换包路径和引擎类。只使用自定义引擎时可省略服务商包。

```yaml
dependencies:
  flutter:
    sdk: flutter
  tts_flow_flutter:
    git:
      url: https://github.com/vonhezhou/tts_flow.git
      ref: v0.3.1
      path: packages/tts_flow_flutter
  tts_flow_mimo:
    git:
      url: https://github.com/vonhezhou/tts_flow.git
      ref: v0.3.1
      path: packages/tts_flow_mimo
```

```dart
import 'package:tts_flow_flutter/tts_flow.dart';
import 'package:tts_flow_mimo/tts_flow_mimo.dart';

TtsFlow createReader(String apiKey) => TtsFlow(
  engine: MimoTtsEngine(apiKey: apiKey),
  defaultOutput: StreamAudioOutput(),
);
```

- `tts_flow.dart` 已导出配套核心 API，不需要再声明 `tts_flow_dart` 或添加 `dependency_overrides`。原有 `tts_flow_flutter.dart` 仍只导出适配层。
- 如果项目直接导入 `package:tts_flow_dart/tts_flow_dart.dart`，请对所有 tts_flow 包使用同一完整提交号。Pub 将仓库内相对依赖解析为 SHA，显式核心依赖使用标签会与 SHA 冲突。运行 `git ls-remote https://github.com/vonhezhou/tts_flow.git 'refs/tags/v0.3.1^{}'` 获取该标签的提交号。
- 需要下文的 `AudioBufferLimits` 时，按 [stream_audio 接入示例](https://github.com/vonhezhou/stream_audio/tree/v0.1.0) 添加 `stream_audio`，使用相同的 HTTPS 地址和 `ref: v0.1.0`。提交应用的 `pubspec.lock`。
- Android 最低 API 24，在线合成需在主清单声明 `android.permission.INTERNET`。iOS 最低 15，macOS 最低 12，沙盒应用需开启出站网络权限。

### Linux 构建

Ubuntu 24.04 安装 Flutter 桌面开发工具后，还需安装播放器和 `audio_decoder` 使用的开发库。即使应用只用播放接口，Flutter 也会编译转换插件。

```sh
sudo apt install libpulse-dev libavcodec-dev libavutil-dev libswresample-dev \
  libopus-dev libopusfile-dev libogg-dev libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev
```

### 播放

```dart
final flow = createReader(apiKey);
await flow.init();
final request = flow.speak('Hello');
final played = request.events.any(
  (event) => event.type == TtsRequestEventType.requestPlaybackCompleted,
);
final result = await request.synthesisResult;
final completed = await played;
```

`result` 表示合成与写入的结果。`completed` 为 `true` 才表示正常播完，停止和失败也会结束事件流。连续朗读时可先提交后继请求，避免每句等待前一句播放结束。output.playbackPositionEvents 提供请求进度。关闭页面时释放 Flow。暂停和恢复作用于整个播放序列，停止可以移除单个请求。

默认起播水位 60 ms、恢复水位 120 ms、解码容量 500 ms。写入容量包含已提交但尚未播放的 PCM。独立 MP3、ADTS 和 Ogg Opus 请求可共享兼容的 PCM 输出。文件内的网络分块继续按顺序写入同一个请求。

使用支持余量查询的 stream_audio 时，`StreamAudioOutput()` 与默认 TtsFlowConfig 自动为短 PCM 预取。同一输出的当前段剩余不足 60 ms、后续已封口内容也不足 60 ms 时，按设备上限逐条增加，最多六段。普通长句、压缩流和缺少查询能力的 v0.1.0 仍按两段合成。当前 Git 依赖锁定 v0.1.0，需要配套新版源码才能启用自适应。提前合成可能消耗网络额度，固定两条可设置 `TtsBoundedPlaybackBacklogPolicy(maxOutstandingPlaybackRequests: 2)`。

下例固定三段。显式传入 `prefetchThirdPcm: false` 保留旧双段模式。

```dart
final flow = TtsFlow(
  engine: engine,
  defaultOutput: StreamAudioOutput(prefetchThirdPcm: true),
  config: const TtsFlowConfig(
    synthesisAdmissionPolicy: TtsBoundedPlaybackBacklogPolicy(
      maxOutstandingPlaybackRequests: 3,
    ),
  ),
);
```

Linux、Windows 和新版 Android、iOS、macOS 输出支持三个边界。前两段已共享同一输出且三段均为同采样率同声道的裸 PCM 时，第三段才可提前提交。旧插件未声明容量时仍限两段。Android API 24–30 在不足设备起播门槛时仍会单独排空短段。仅启用上述选项时，混排仍按两个播放名额执行。详见[接缝验证](../../docs/stream_audio_migration.md#三段裸-pcm-提前写入)。

另可独立设置 `StreamAudioOutput(prefetchDecoderAfterPcm: true)`。前两条已封口的裸 PCM 共用输出，后端支持三个边界和独立解码时，第三条压缩请求可提前解码。首块格式不同则等待原输出完成。该选项默认关闭，仍需合成策略允许三个在途请求。见[混排对照](../../docs/stream_audio_migration.md#两段裸-pcm-后提前解码)。

页面关闭时等待 `flow.dispose()`，由 Flow 释放托管的输出。单独使用 `StreamAudioOutput` 时等待 `output.dispose()`。销毁会等待尚未返回的初次设备创建并清理连接，已销毁的实例不能再次初始化。暂停的订阅会保留待交付事件，恢复后才收到结束通知。页面不再使用时应取消订阅。

开流、写入或封口时的非取消音频错误会让合成返回 outputWriteFailed。通过错误的 cause 查看原始 AudioException，通过请求失败事件的 outputId 定位输出。播放失败单独上报 outputPlaybackFailed。同一次设备失效可能同时影响受阻的写入和已经开始的播放。

直接使用 StreamAudioOutput 或通过 PrioritizedOutput 主输出、MulticastOutput 分支嵌套使用时，flow.stopSession() 通过 PlaybackSessionStop 一次丢弃整个播放序列，避免为另一条也要停止的请求冻结游标和重开设备。单句跳过仍用 request.stopPlayback()，保留其余请求的播放进度。会话停止可以打断尚未确认的会话暂停和续播，清理结果以 stopSession() 为准。

恢复期间如果设备先返回 routeChanged，resumeSession() 会报告错误并保留会话暂停。旧请求播放失败后，可再次调用 resumeSession() 让排队请求在新输出播放，无需等待旧设备的控制回执。旧请求不会自动重播。

等待输入封口或输出重连时，可用 request.stopSynthesis() 取消合成。若封口被打断且未交付产物，后继请求仍能继续。迟到的重连结果会释放，旧请求的音频不会自动重放。已取得播放凭证后使用 request.stopPlayback() 停止播放。

每个输出最多同时处理两次重连，包含取消后仍在创建或释放的连接。清理失效连接期间若取消合成，后继请求可使用空余名额创建新连接，无需等待旧连接的释放回执。名额占满时，下一次重连会等待，仍可取消。最终销毁会等待仍在途的重连清理。若平台始终不返回，销毁也无法完成。

输入由设备能力决定，包含 8–192 kHz 单或双声道 s16le PCM、MP3、AAC-LC ADTS 和 Ogg Opus。每个压缩请求独立解码。相邻请求输出的 PCM 采样率和声道相同，且下一段及时就绪时，共用原生输出。供给中断、输出格式变化、旧插件回退和编码器填充仍可能产生段间间隙。宿主管理音频焦点、音频会话，Linux 系统依赖见 stream_audio README。

希望尽早起播时，可分别配置起播水位和解码容量。下面是 [Linux 三路混排对照](../../docs/stream_audio_migration.md#linux-短队列容量与起播水位)使用的一组参数。首批 PCM 达到 15 ms 即可起播，后续允许积累到 120 ms。实际首音还受输入到达、解码和系统输出延迟影响。若上游容易断供，可单独调高恢复水位。

```dart
import 'package:stream_audio/stream_audio.dart' show AudioBufferLimits;
import 'package:tts_flow_flutter/tts_flow_flutter.dart';

final output = StreamAudioOutput(
  buffers: AudioBufferLimits(
    decodedCapacity: const Duration(milliseconds: 120),
    startupWatermark: const Duration(milliseconds: 15),
    resumeWatermark: const Duration(milliseconds: 15),
  ),
);
```

显式 Decoder 输出仍用于完整音频转换。详见[迁移设计](../../docs/stream_audio_migration.md)和[原生回归](../../docs/playback_regression.md)。
