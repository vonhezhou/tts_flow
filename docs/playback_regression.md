# 原生播放回归

[默认参数业务验收与复现步骤](default_playback_acceptance.md)

在示例目录运行下列命令。使用仓库内的本地音频，不需要服务凭证。Windows 需要可用的音频设备。

```sh
flutter test integration_test/stream_audio_jitter_test.dart -d macos
flutter test integration_test/playback_regression_test.dart -d macos
flutter test integration_test/example_ui_test.dart -d macos
```

## Windows 和 Linux 桌面回归

在 GitHub Actions 手动启动 [Desktop playback](../.github/workflows/desktop-playback.yml)，或在仓库根目录运行
`gh workflow run desktop-playback.yml --ref main`。无需供应商密钥。测试复制 Pub 实际解析出的插件工作树，核对提交后再运行插件示例，避免改动缓存。

- 插件检查 PCM 分段位置、独立解码、暂停与撤回。波形用例逐字节比较分段提交给系统的 PCM 和独立解码基准，检查是否复用同一个输出。
- Linux 使用 Xvfb 和 PulseAudio 的 `sa1` 虚拟输出，按插件验证流程持续以 10 ms 延迟读取 `sa1.monitor`，避免虚拟输出空闲后启动过慢。另行回采六种输入，核对频率和声道。不会录制麦克风。
- Windows 在一次性托管运行器上安装 VB-CABLE。脚本校验压缩包与 DevCon 的 SHA-256 和驱动目录签名，要求唯一可用的输出为虚拟声卡。此处检查 WinMM 提交与播放进度，不回采系统混音。
- 朗读示例验证 MP3 转单声道 WAV、暂停恢复、停止、切句、分块与供给中断。损坏输入若在写入期被拒绝，应报告一次合成失败并携带写入错误。封口后才发现的损坏应报告一次播放失败。两种路径均不应报告播放完成。虚拟输出结果不覆盖扬声器听感、蓝牙切换或物理设备延迟。

## Android 离线回放的首帧

在示例目录设置 `DEVICE` 为 Android 模拟器 ID。Gradle 8.14 使用 JDK 17。如果 Flutter 取到了 Android Studio 自带的 JDK 25，可在当前终端为 Gradle 指定本机 JDK 17。

```sh
export GRADLE_OPTS="-Dorg.gradle.java.home=$(/usr/libexec/java_home -v 17)"
flutter test --no-pub -d "$DEVICE" integration_test/stream_audio_jitter_test.dart -r expanded
flutter test --no-pub -d "$DEVICE" integration_test/playback_regression_test.dart -r expanded
flutter test --no-pub -d "$DEVICE" integration_test/mimo_mp3_replay_test.dart -r expanded
```

这三组用例默认通过 [playbackTest](../apps/tts_flow_flutter_example/integration_test/support/playback_test_host.dart) 绘制空白首帧，再启动播放和计时。没有预播音频，也不改变输入到达时间。API 37 模拟器上，原先未绘制首帧的连续 Opus 分片测试出现一次等待，MiMo 单流 MP3 在启动画面下也反复耗尽。绘制首帧后，分片和合成 MP3 的 9 项测试均通过，包括 AAC 和 Opus 的 2.5 秒断供及恢复。详见[首帧时序对照](mimo_mp3_probe_2026-10-22.md#android-首帧和通道调度对照)。

API 37 模拟器完整复测中，分片与抖动 33 项、播放控制 10 项、MiMo 双边界回放 2 项均通过。共用首帧入口后，单请求和逐事件请求分别耗时 55.924、52.661 秒，播放时钟仍为 55.848、52.584 秒。两组均消费 137 个音频事件共 448,032 字节，按序完成，应用层缓冲回退均为零。

验证启动期播放时，单独启动测试进程并添加 `--dart-define=PLAY_BEFORE_FIRST_FRAME=true`。这个开关只影响离线测试宿主，保留原有断供断言、输入容量与超时。Android 插件调整后，原先失败的连续 Opus 和长 MP3 已在启动窗口仍存在时通过。见[未绘制首帧的复测](mimo_mp3_probe_2026-10-22.md#android-首帧前播放复测)。

### API 24 长 MP3 断供

2026-12-22，Android API 24 default arm64，Debug，关闭宿主音频和麦克风。首次播放控制回归通过 12 项，长 MP3 第二次等待耗尽时超过 15 秒。异常为 underflow 1 超时，当时仍在 playing，位置 27.804625 秒，缓冲 500 ms。按本地录音 MPEG 帧头逐帧计数，原始事件区间 [35, 70) 和 [70, 105) 各 595 帧，24 kHz 下每帧 576 个样本，各 14.280 秒。模拟器的墙钟耗时可能超过这段时长。

[断供测试](../apps/tts_flow_flutter_example/integration_test/playback_regression_test.dart)改为等待耗尽时检查播放位置，连续 5 秒没有推进即失败。保留交付 75 秒和整例 100 秒的上限。每次停止供给前检查已有的耗尽次数，最终只接受三次耗尽，每次必须有唯一一次恢复且覆盖注入的 700 ms。

| 已交付事件数 | 等待耗尽的墙钟时间 | 播放位置 | 耗尽到恢复 |
| ---: | ---: | ---: | ---: |
| 35 | 13.178356 s | 14.065958 s | 733 ms |
| 70 | 15.573709 s | 28.345958 s | 755 ms |
| 105 | 15.570310 s | 42.625958 s | 736 ms |

整组 13 项通过，长 MP3 播放时长 55,848 ms。第二、三段等待均超过旧期限，位置增量各 14.280 秒。本次调整只涉及测试，未修改播放器或缓冲配置。设备调度较慢的具体原因未定位，播放位置不证明物理输出无缺帧。

## 提供方背压与取消

在示例目录执行以下测试。原生测试播放本地 MP3 和合成静音，已纳入手动 macOS 工作流。在 Android 上沿用上文的 JDK 配置和模拟器 ID。

```sh
flutter test --no-pub test/provider_backpressure_test.dart
flutter test --no-pub -d macos integration_test/provider_backpressure_test.dart
flutter test --no-pub -d "$DEVICE" integration_test/provider_backpressure_test.dart -r expanded
```

- 可控 HTTP 流每个传输块含一个音频事件，阻塞首个输出写入。MiMo 为判断末块预读，首块阻塞时共读 2 份。Gemini 使用 googleai_dart 13.1.0 实测共读 5 份。恢复后 64 份按序交付，512 份取消组停止读取并释放订阅。预读量仅适用于本夹具和当前 SDK。
- 原生回归使用真实 TtsFlow、提供方适配器、StreamAudioOutput 和 AudioSequence，仅替换 HTTP 来源。两个 10 ms 小块之后暂停播放器，继续提供每份 48,000 字节的 PCM。连续两个暂停快照的缓冲与读取计数相同。MiMo 和 Gemini 本次分别读取 7 和 9 份大块，原生缓冲均为 5,961,333 微秒，含输入环形队列和已排定 PCM。stopSession 释放响应体，无需恢复播放。后续新请求完整播放 200 ms。
- 在两个提供方包内分别运行 `dart test`。本地回环 HTTP 服务保持超限事件未结束，两端均主动报 unsupportedFormat，新请求可复用客户端。Gemini 回归确认默认 failFast 会停止先前排队的请求。上限针对单个 SSE 事件，默认 1 MiB，错误正文处理最多 16 KiB。与离线 MP3 探针的编码队列预算独立。
- 在 tts_flow_dart 内运行 `dart test test/m3_engine_test.dart test/m2_service_test.dart`。文件源停供和限速取消在修复前均超过 1 秒，修复后原期限内结束并释放订阅。自定义提供方仍须自行响应订阅取消。
- 没有访问付费服务或移动真机。客户端停读不能证明代理、操作系统或服务端停止缓存。

### API 24 编码输入与取消

2026-12-22，[原生背压回归](../apps/tts_flow_flutter_example/integration_test/provider_backpressure_test.dart)在 Android API 24 default arm64 临时模拟器通过 3 项。MiMo 和 Gemini 的 HTTP 桩分别读取 7 和 9 份大块，两个暂停快照均为 5,961,333 微秒，恢复请求均完成 200 ms。

MP3 单独用 FileTtsEngine 回放已有录音。137 个事件共 448,032 字节，按原始到达偏移交付一个连续请求。首次出现播放进度后只暂停设备，等待超过最后一块的到达偏移 8,883 ms。源读到 85 块共 273,744 字节，公开 chunks 收到写入确认的 83 块共 267,576 字节。另有一块等待写入和一块末尾判断预读。以上均为累计量，不能用来表示队列驻留字节数。

调用 stopSession 后源退出，原请求为停止，读取计数保持不变。下一条使用独立短录音，完成于 2,976 ms。该回归验证编码流背压和释放，不调用 MiMo 网络接口，也不将传输块当成独立文件。尚未在其他宿主运行新增 MP3 用例。

## 移动端会话与路由

在示例目录设置 `DEVICE` 为 Flutter 设备 ID，运行离线 MP3 会话用例。Android 示例的 Gradle 8.14 使用 JDK 17。

```sh
flutter test --no-pub -d "$DEVICE" integration_test/playback_regression_test.dart --plain-name 'session pause' -r expanded
```

在 `packages/tts_flow_flutter` 执行 `flutter test --no-pub test/src/stream_audio_output_test.dart`。共享 PCM 连接桩模拟暂停期间的路由失效，验证当前段与预存段分别收到一次带 `routeChanged` 原因的播放失败，第三段等待显式恢复，旧设备迟到的失败事件不影响新一代播放。

同一测试文件还覆盖 MP3 创建未返回时取消 startWrite，随后播放 PCM，再交付旧创建错误。macOS 示例用本地样本执行下列 5 项，覆盖 PCM、MP3、ADTS、Ogg Opus 双请求及预存时暂停、清空和重启。2026-12-21 全部通过，构建输出含 Swift 弱引用捕获与窗口未置前提示，测试命令退出 0。

```sh
flutter test --no-pub -d macos integration_test/playback_regression_test.dart --name 'prefetched|session pause' -r expanded
```

下列 6 项在 macOS Debug 通过。嵌套用例把扬声器和单独包装的 MemoryOutput 放进 MulticastOutput，再作为 PrioritizedOutput 的主输出。暂停会话后确认位置，恢复并观察到进度前进超过 100 ms 再停止会话。两条预存 MP3 各收到一次停止事件，第三条重启播放。三份内存副本逐字节匹配原始分块拼接结果。窗口未置前提示不影响测试退出码，未测物理声卡回采。

```sh
flutter test --no-pub -d macos integration_test/playback_regression_test.dart --name 'nested skip|session pause|nested session stop|stop followed immediately' -r expanded
```

两项 nested skip 分别跳过正在播放和已预存的 MP3。确认停止事件仅对应被跳过的请求，保留段和新追加段依次完成，播放时长相同且在 2600–3000 ms 内。此处比较的是播放器时钟，无法据此判断有无音频缺口。移动端模拟器可单独执行以下三项。

```sh
flutter test --no-pub -d "$DEVICE" integration_test/playback_regression_test.dart --name 'nested skip|nested session stop' -r expanded
```

原生路由注入由相邻仓库的测试宿主提供，命令见 `stream_audio/docs/VALIDATION.md`。模拟通知只覆盖应用接收事件后的处理。蓝牙连接、拔插和系统路由检测需要实物设备验证。

## 回归范围

- 分片回归覆盖 PCM、MP3、ADTS、Ogg Opus 的供给间隔、错误与完成事件。欠载按播放后重新进入 buffering 统计。
- 双请求回归覆盖 PCM、MP3、ADTS、Ogg Opus 的完成顺序和每段独立时长。
- 会话回归使用两段预存 MP3 和一条排队文本，检查暂停时的位置漂移、恢复、停止事件和重新播放。
- 控制回归覆盖暂停保持、恢复、停止后立即换段，以及长 MP3 在三个供给间隔后的恢复。
- PLAYBACK_METRICS 的 requestToFirstAudioMs 从请求到首块写入确认，firstAudioToPlayingMs 从首块确认到原生状态变化。两者均不能推断实际出声时刻。
- 界面回归覆盖桌面与窄屏布局、阅读器和音源切换。

macOS Debug 的长 MP3 曾在第二次断供时等待欠载超时。Apple PCM 输出修复不足 10 ms 的短尾调度后，原有三次断供和等待期限保持不变，播放时长为 55,848 ms。三次从进入 buffering 到恢复的耗时分别为 724、714、724 ms，包含每次主动停供的 700 ms。可在 stream_audio 的 pcm_sequence_test.dart 中用独立 PCM 用例复现短尾边界。

单测通过可控 AudioConnection 检查背压下取消、请求归属、能力协商和播放终态。跨段缺帧、静音或重复需要额外的已知波形回采，见[迁移计划](stream_audio_migration.md)。

### Apple 冻结位置和暂停续播

2026-12-22，macOS 27.3 Debug 加载含[冻结与续播修正](../../stream_audio/docs/VALIDATION.md#apple-播放中冻结与暂停续播)的相邻工作树。在示例目录运行以下命令，10 项通过。构建后提示 Failed to foreground app，测试进程完整退出 0。期间另有 macOS 和 iOS 模拟器的独立原生静音长播。

```sh
flutter test --no-pub -d macos integration_test/playback_regression_test.dart --name 'prefetched|nested skip|session pause|nested session stop|stop followed immediately' -r expanded
```

覆盖四种格式的预存与独立时钟、会话暂停恢复、嵌套输出停止与重启、跳过当前或后继 MP3、停止后立即提交下一条。该回归核对上层归属与状态，逐帧内容由原生探针另行核对。

同日使用更新后的[断供恢复逻辑](../../stream_audio/docs/VALIDATION.md#apple-断供后冻结位置)复测本地长 MP3。在上述命令中改用 `--name 'long MiMo MP3 stream recover from three supply gaps'`，时长 55,848 ms，三次恢复分别为 724、745、725 ms，包含每次主动停供 700 ms。应用共报告四次进入 playing。窗口置前命令返回 1，测试退出 0。这条用例检查输出时长与恢复事件，节点上的重复帧另由原生探针核对。

普通暂停引入[短时渲染等待](../../stream_audio/docs/VALIDATION.md#apple-连续暂停与立即冻结)后，在 macOS 27.3 和 iOS 27.2 模拟器的 Debug 构建上复测本地夹具，使用 `--name 'session pause, resume and stop|nested session stop|native pause resumes finalized audio|native stop followed immediately'`，每端 6 项通过。覆盖预存期间的会话控制、嵌套停止与重启，以及 PCM 和 MP3 暂停续播与立即重开。另用 `--name 'nested skip'` 分别跳过当前和预存的 MP3，每端 2 项通过，保留的请求和下一条均按序完成。macOS 仍有窗口置前提示，四次测试命令均退出 0。
