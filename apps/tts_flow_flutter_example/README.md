# tts_flow_flutter_example

Deterministic playback and online-TTS integration example for
`tts_flow_flutter`.

Development in this workspace requires Flutter 3.47 / Dart 3.13 or newer
(analysis-tooling baseline). CI and local native regressions use Flutter 3.47.8
/ Dart 3.13.7, pinned by the repository's `.fvmrc`. Prefix Flutter/Dart commands
below with `fvm` when your global SDK differs.

## 播放验证

换机后可直接运行[移动端真机验收脚本](../../docs/mobile_acceptance.md)，采集默认预取、播放控制、故障恢复与缓存指标。

换机时只需克隆 tts_flow。v0.4.0 通过 HTTPS 获取 stream_audio v0.2.0 及同一提交的各平台实现。移除旧的本地路径覆盖，在仓库根目录执行以下命令，最后一行按提示选择已连接设备。

```sh
flutter pub get
cd apps/tts_flow_flutter_example
flutter devices
flutter run --dart-define=TTS_SOURCE=replay
```

Android 使用 JDK 17 验证。若 Flutter 默认选用 Java 25，Gradle 8.14 会报版本不兼容，请为 Gradle 指定 JDK 17。iOS 真机需要在 Xcode 的 Runner 目标中配置开发团队与签名。其他测试见[原生播放回归](../../docs/playback_regression.md)。

### 在应用里验收默认播放路径

从本目录执行 `flutter run --dart-define=TTS_SOURCE=replay`，或在 Speaker 页选择 `Edge MP3 (offline)`。这项使用仓库内的脱敏录音，按原始到达偏移交付 65 个分块，不读取密钥、不发送文本。线上 Edge 仍为单独的实验选项。

1. 点击 Play recording，暂停、恢复、停止，随后重新播放。收到全部音频后仍可能有待播内容，设备确认后才显示 Playback completed。Session & output 显示辅助录音文件位置。
2. 切到 Reader，点击 Read passage。默认示例文本分成两个请求，依次高亮四句话，最后清除高亮并显示 Reading completed。离线 Reader 使用合成音和示例句子时间标记，未调用语音服务。
3. 自动验收使用 `flutter test --no-pub -d "$DEVICE" integration_test/example_ui_test.dart -r expanded`。入口为 MyApp，覆盖原生输出、辅助文件、状态提示和高亮。

## Purpose

This app is a deterministic playback and output-lifecycle demonstration for
`tts_flow_flutter`. By default it uses a bundled WAV fixture through
`FileTtsEngine`, so it can run without an online TTS account or API key.

The Speaker tab has a `TTS source` selector for Bundled WAV, offline MP3 replay, MiMo, Gemini and
experimental Edge. Switching sources stops the previous service and initializes
the selected engine. Playback controls remain scrollable on smaller windows.

The dark workspace uses a two-column Speaker layout on wide windows and a
single scrollable column on compact screens. Text/playback actions, voice
settings, playback timelines and event diagnostics are grouped into separate
panels. The Reader tab shares the same theme and keeps sentence highlighting.

Native UI/control regression (offline; covers 1280 px and 390 px layouts,
reader controls, speaker pause/resume/stop and source switching):

```sh
flutter test integration_test/example_ui_test.dart -d macos
```

## Android release signing

The checked-in application ID belongs to this demonstration app. A release
build uses the debug key only when `android/key.properties` is absent, so that
local `flutter run --release` remains usable. Do not distribute such an APK.

For a distributable build, copy `android/key.properties.example` to the ignored
`android/key.properties`, replace every value with a dedicated keystore, and
then build normally. The Gradle configuration fails early if that local file is
present but incomplete. A production app should use its own application ID and
secure CI secret store rather than committing a keystore or credential file.

## Xiaomi MiMo live source

Supply a MiMo API key at launch to use the real `MimoTtsEngine` source for the
Speaker tab. It streams 24 kHz PCM from MiMo and plays it through
`StreamAudioOutput` while writing the auxiliary WAV file.

```sh
flutter run --dart-define=MIMO_API_KEY=your_key_here
```

Without that define, select MiMo in the app to configure a development key.

在已导出 `MIMO_API_KEY` 的 fish 环境中，可使用与 Edge 共用的 Speaker 验收入口。密钥从 macOS App 进程环境读取，不需要把它写进构建参数。命令会向小米提交三条固定短句，不能与 Edge 联网或分组选项混用。

```fish
flutter test --no-pub -d macos --dart-define=RUN_MIMO_LIVE=true integration_test/edge_example_live_test.dart -r expanded
```

附加 `--dart-define=MIMO_GROUPED=true` 可用同样三句话一次提交。该选项需要显式启用 MiMo 联网。验收对累计 WAV 逐 10 ms 计算 RMS，`quietMsByDbfs` 分别记录 −50 和 −40 dBFS 下至少 100 ms 的低能量区间，数值为相对录音起点的起止毫秒数。低能量区间可能含呼吸、弱音和标点停顿，不能直接用作裁剪点。

`MIMO_LIVE` 输出单调时钟微秒数。第一块 PCM 写入和首次正播放位置分别对应 `tapToFirstWrite` 和 `tapToProgress`。验收还会检查累计 WAV、请求顺序、原生播放代次和中途断供。见[在线实测](../../docs/default_playback_acceptance.md#mimo-在线朗读验收)。

### Reader 分章朗读

通过 `READER_BOOK=true` 在自带 Reader 中打开三章短文。默认使用离线演示。第二条命令需要从 fish 导出 `MIMO_API_KEY`，点击 Read passage 后分句发送给 MiMo。

```fish
flutter run -d macos --dart-define=READER_BOOK=true
flutter run -d macos --dart-define=READER_BOOK=true --dart-define=TTS_SOURCE=mimo
```

`ReadingBook` 接收带版本的书籍标识、章节数和按零起始章号返回正文的函数（`FutureOr<String>`）。打开页面只读预览章或已保存的章节。当前句和预取句共用两个请求位置，章末补位时才访问下一章，空章会跳过。章节切换沿用同一播放会话。阅读位置同时保存章号和章内 UTF-16 偏移，预取不会更新进度。进度键依赖书籍标识，正文改变时需要更换版本。

Read passage 从第一章开头重读，Continue from sentence N 从显示章节的第 N 句继续，读完整本清除进度。在章首点击 Previous sentence 回到前一非空章的末句，在章末点击 Next sentence 前进到下一非空章的首句。Previous chapter 和 Next chapter 从目标章首句开始。暂停时可以选章，点击 Resume reading 后继续合成。文件等慢速来源应异步返回。上一章播完时如果下一章尚未返回，保持会话等待。停止或切换正文后将忽略旧读取结果，底层读取任务仍由宿主管理。Reader 不预建全书正文，宿主自行管理其数据源占用。

预览章读取失败时，点击 Retry opening chapter 重新加载保存的位置。朗读过程中章节源报错时，当前已入队音频播完后会显示 Retry chapter N，重试该章不会从第一章重播。合成网络中断仍使用 Retry sentence。选中正在加载的预取章时复用该次读取。自动预取下一章失败时，等前章播放完成才保存待重试章号。重新打开后从该章第一个有效句首继续，自动跳过空章。若加载仍然失败，保留章号供下次重试。手动选章失败时保留原有阅读位置。

运行以下离线交互测试可验证打开重试、章节预取失败、暂停跨章、快速选章和旧结果隔离。

```fish
flutter test --no-pub -d macos integration_test/reader_navigation_test.dart -r expanded
flutter test --no-pub -d macos --dart-define=REOPEN_FAILED_CHAPTER=true integration_test/reader_navigation_test.dart -r expanded
```

跨章测试使用独立进度键和三章各一句的固定文本。第一条模拟第二章预取断流，重建页面后继续，并等第二章播完才返回第三章正文。第二条使用真实 MiMo。

```fish
flutter test --no-pub -d macos integration_test/reader_book_test.dart -r expanded
flutter test --no-pub -d macos --dart-define=RUN_MIMO_LIVE=true integration_test/reader_book_test.dart -r expanded
```

### Reader 连续朗读

手机不会自动继承电脑的 fish 环境变量。真机验收可在仓库外创建仅本机可读的 JSON 文件，设置 `TTS_SOURCE` 为 `mimo` 并填写 `MIMO_API_KEY`，从示例目录执行 `flutter run --dart-define-from-file=/absolute/path/to/mimo.json`。仅使用开发密钥，构建参数会进入应用，勿提交密钥文件或分发含密钥的安装包。

在 macOS 桌面上，从已导出 `MIMO_API_KEY` 的 fish 中执行以下命令，进入 Reader，点击 Read passage。仅在启动时显式选择 MiMo 且有进程环境或构建参数密钥时启用在线 Reader。单独在 Speaker 中切换音源或保存密钥不会开启在线 Reader。

```fish
flutter run -d macos --dart-define=TTS_SOURCE=mimo
```

在线 MiMo Reader 提前打开 PCM 输出，起播水位为 160 ms，其他音源沿用默认值。MiMo 常见首包为 7,680 字节，适配器保留最后一个采样后可播 7,678 字节，略低于该水位。第二包写入后即可起播，较短的完整句子在封口后直接起播。水位按可用音频长度判断，不额外设置定时器。第二包迟到会增加首句等待，避免在首包耗尽时中断。后续长时间断流仍可能缓冲。

在线 Reader 按句向 MiMo 提交固定中文短文。每句对应一个请求，根据播放位置高亮当前句。离线演示仍将相邻短句合并，并使用示例引擎提供的句子时间。两种模式都最多保留两个未结束的朗读请求，播放完成后补入下一段。停止或重读会丢弃旧计划。正文仍在内存中。请求按需生成，不预先复制所有请求文本。

正文超过 512 个 UTF-16 码元时，Reader 使用高 220 个逻辑像素的滚动区域展示当前句和后文，最多 6 个片段，通常不超过 512 个码元。切句后窗口从高亮句开始，长句可在窗口内滚动查看。停止时保留有进度的句子作为预览起点。该窗口用于跟读，不提供全文自由翻页。

分句优先识别句末标点与换行。无句末标点时在 160 个 UTF-16 码元内优先选择靠后的逗号、分号等或空白，再按完整字素拆分。单个字素本身超过预算时保留完整字素。拆出的片段分别参与高亮、跳句和续读编号。

点击 Read passage 启动或从头重读。Pause reading 和 Resume reading 控制整个朗读会话。高亮出现后可用上一句、下一句按钮选句，首尾越界按钮自动禁用。当前请求合成已封口、正在播放且下一请求从目标句开始时，跳到下一句会保留预取内容。回跳、同组内选句或暂停中选句会按原文位置重新排队，在线模式可能重新合成。暂停中只更新选中句，点击恢复才继续合成播放。Stop 会中断正在进行的控制并清除队列。

Reader 按当前高亮句保存 UTF-16 句首偏移。停止后或重新打开页面时，点击 Continue from sentence N 从该句开头继续，已听到的半句可能重复。预取不会推进位置，暂停时主动选句会更新位置。正常读完清除进度，网络失败结束时记录失败句。打开页面不会自动恢复朗读。

内置中英文示例使用独立版本标识。自定义 MiMo 正文可给 ReaderDemoPage 传入独立的 `progressId`，正文有改动时应更新标识。未提供标识的自定义正文默认不持久化。进度通过 SharedPreferences 尽力保存，存储不可用时仍可在当前页面继续阅读。进度字段不包含正文、音频或密钥。每 64 句保存一个句首偏移，长文进度同时包含正文长度和这些定位信息。旧版纯偏移仍会按当前分句规则校验，失效的句首会被忽略。正文或分句规则变化时应更新自定义版本标识。

以下命令在同一台 macOS 上依次运行。第一次使用模拟响应并在第二句停止，第二次启动后点击继续，用真实 MiMo 合成剩余两句。测试使用独立进度标识。

```fish
flutter test --no-pub -d macos integration_test/reader_progress_test.dart -r expanded
flutter test --no-pub -d macos --dart-define=RUN_MIMO_LIVE=true --dart-define=RESTORE_READER_PROGRESS=true integration_test/reader_progress_test.dart -r expanded
```

以下两条命令各自生成独立的测试进度，从第 10001 句恢复。第一条使用模拟响应覆盖无标点长段，第二条只向 MiMo 提交末尾两句固定中文。

```fish
flutter test --no-pub -d macos --dart-define=DEEP_READER=true integration_test/reader_progress_test.dart -r expanded
flutter test --no-pub -d macos --dart-define=RUN_MIMO_LIVE=true --dart-define=DEEP_READER=true integration_test/reader_progress_test.dart -r expanded
```

连续选句时，Reader 在最后一次点击后等待 120 ms，再跳到累计选中的句子。在线模式遇到网络错误、响应体连续 30 秒没有数据或未收到 `[DONE]` 就断流时，等在播请求结束后点击 Retry sentence 从失败句开头重试。已听到的半句可能重复。

在线 Reader 按原文、音色和音频规格复用本次引擎内完整合成的 PCM，包括已完成的预取。最近使用的 16 条合计最多 2 MiB，单条最多 512 KiB。入缓存时按有效 PCM 长度复制，预算约束缓存持有的底层字节缓冲区，不包括合成中的临时缓冲和对象开销。文本超过 4096 个 UTF-16 码元或带额外合成参数时绕过缓存。取消和断流的半成品不会写入缓存。缓存随引擎释放，不落盘。

以下两条命令分别验证模拟第二句断流后的恢复，以及真实 MiMo 三句朗读。两者都会回读并快速前后切句，检查请求数和完整播放时长。

```fish
flutter test --no-pub -d macos integration_test/reader_recovery_test.dart -r expanded
flutter test --no-pub -d macos --dart-define=RUN_MIMO_LIVE=true integration_test/reader_recovery_test.dart -r expanded
```

分段验收使用相同的 Reader 页面和上述 MiMo 播放参数，传入五段共 18 句固定中文，覆盖 16 条缓存上限。第一条命令使用本地 HTTP 响应，在预取第三段首句时模拟断流。第二条会发送真实 MiMo 请求，预期首读 18 次，跨段回读 0 次，重读开头 2 次。正常启动仍显示三句短文。

```fish
flutter test --no-pub -d macos integration_test/reader_long_test.dart -r expanded
flutter test --no-pub -d macos --dart-define=RUN_MIMO_LIVE=true integration_test/reader_long_test.dart -r expanded
```

在本目录执行以下命令验证按钮与实际播放状态。第一条使用离线示例，第二条通过 fish 环境中的密钥向 MiMo 发送固定三句中文，日志只保存请求标识、计数和时间。[控制验收记录](../../docs/default_playback_acceptance.md#reader-暂停恢复与跳句)

```fish
flutter test --no-pub -d macos integration_test/reader_controls_test.dart -r expanded
flutter test --no-pub -d macos --dart-define=RUN_MIMO_LIVE=true integration_test/reader_controls_test.dart -r expanded
```

在线 Reader 初始化时默认尝试一次 TLS 预连接。仅直连时启用，最多保留 5 秒，页面释放时关闭未领取的连接。预连接会访问服务主机，点击前不发送 HTTP 请求、密钥或正文。点击时仅相同端点可以领取该连接。若已过期或预先建连已失败，按正常流程建连。移交后不自动重放请求。需要关闭时在运行或测试命令中添加 `--dart-define=MIMO_PRECONNECT=false`。离线模式、Speaker 和通用 MiMo 适配器不预连接。

在线 MiMo Reader 在点击后、播放器空闲且协商为固定 PCM 时，先提交开流，再请求合成，让设备初始化与网络等待重叠。等待音频时可能已占用播放设备。可附加 `--dart-define=MIMO_EARLY_PCM=false` 恢复首块到达后开流。默认缓冲参数和预取上限保持不变。验收中的 `deviceReadyAtPcm` 表示首句首块到达时是否已有播放器快照，`pcmToWrite` 表示解码首块到写入确认的微秒数。

以下命令通过真实 App 从一次点击开始自动验证三句朗读。它会访问 MiMo，不能与 `MIMO_GROUPED` 同用。Reader 直接连接播放输出，不生成 Speaker 的 WAV 录音。

```fish
flutter test --no-pub -d macos --dart-define=RUN_MIMO_LIVE=true --dart-define=MIMO_READER=true integration_test/edge_example_live_test.dart -r expanded
```

`MIMO_LIVE` 的 `tapToQueue`、`queueToStart`、`startToWrite`、`writeToProgress` 依次表示点击到入队、等待合成、合成启动到首块写入确认、写入到首次正播放位置，单位为微秒。Reader 三句共用同一次点击时间，后两句的写入到播放包含等待前一句播完的时间。

Reader 日志的 `connections.connect` 和 `connected` 按发生顺序记录直连建连开始与 TLS 就绪，`take` 表示 HTTP 客户端领取预连接。请求内的 `send`、`headers`、`firstBody`、`firstPcm` 和 `firstWrite` 分别记录 HTTP 提交、响应头、首段非空响应体、首个解码音频事件和首次写入确认。时间均为从测试开始算起的微秒数。仅当返回 Server-Timing 头时记录 `serverTimingPresent`，不记录头值。见[冷启动与预连接对照](../../docs/default_playback_acceptance.md#reader-首句预连接对照)。

本地冷启动对照使用相同的固定 PCM 和模拟响应，两个命令分别启动独立的 App 进程，无需密钥。详情见[开流时序](../../docs/default_playback_acceptance.md#reader-提前打开-pcm-输出)。

```sh
flutter test --no-pub -d macos --dart-define=MIMO_EARLY_PCM=false integration_test/pcm_startup_test.dart -r expanded
flutter test --no-pub -d macos integration_test/pcm_startup_test.dart -r expanded
```

`PCM_STARTUP` 中的 `writeToProgress` 是首次写入确认至首次正播放位置的微秒数。若观察到 playing，另记 `playingToProgress`。这两个间隔都包含通知调度。使用仓库根目录的 `tool/check_pcm_startup_macos.sh` 独立测量播放节点首帧，见[首帧与进度通知](../../docs/default_playback_acceptance.md#macos-首帧与进度通知)。

## Google Gemini live source

The optional `tts_flow_gemini` adapter uses the pure Dart `googleai_dart` SDK.
No Firebase setup is required. It streams Gemini 3.1 Flash TTS PCM to the
speaker while writing an auxiliary WAV file.

```fish
flutter run -d macos \
  --dart-define=TTS_SOURCE=gemini \
  --dart-define=GEMINI_API_KEY="$GEMINI_API_KEY"
```

Gemini is explicitly selected in the app or through `TTS_SOURCE`; a key alone
does not enable it. See
[adapter setup, offline tests and live capture](../../packages/tts_flow_gemini/README.md).

## API Key 输入与本地保存

MiMo、Gemini 的 Key 按以下优先级读取：`--dart-define`、应用进程环境变量、
本地 SharedPreferences。桌面进程可以读取继承的环境变量；从 IDE、手机或桌面图标
启动时建议使用 `--dart-define`，或直接在 App 中输入。

选中 MiMo/Gemini 且没有可用 Key 时弹出输入框。保存成功后启用该来源，下次选择时
直接复用；两者的 Key 分开存储。取消输入保留当前来源，首次启动取消则使用内置 WAV。
`API Key` 按钮可以修改或删除本地 Key；删除后切回离线样本。环境注入的 Key 优先，
不会自动持久化，也不能通过本地设置覆盖。

SharedPreferences 不加密，适合这台设备上的开发测试 Key。不要把生产 Key 随 App
分发；本例不会打印 Key 或把它写入音频样本。

## Edge 示例来源

[真实在线验收结果与限制](../../docs/default_playback_acceptance.md#edge-在线朗读补验)

选择 `Edge (experimental)`，或通过 `--dart-define=TTS_SOURCE=edge` 启动。
无需 API Key。示例使用固定 Git 版本的 `dart_edge_tts`，把原始 MP3 音频事件传给
`TtsFlow` 和 `StreamAudioOutput`，辅助输出保存为 MP3。离线回放同样保存 MP3，WAV 和 PCM 来源保存 WAV。
该服务接口非正式且可能失效，接入仅限示例 App，不加入框架的正式 Provider 包。
上游包注明仅限非商业使用。

Speaker 的 Edge 示例默认填入三句中文，点击 Speak 才提交合成。连续短句建议整段提交，减少片段首尾停顿。分次点击仍是独立请求，不会等待用户输入下一句。

示例复用同一个 `EdgeTts` 实例。SDK 默认保留一条空闲连接 5 秒，在字幕边界类型相同时可跨请求复用。首包前的断线由 SDK 判断是否重试。适配器只订阅一次，SDK 最终失败时保留原始异常并上报网络错误。首包符合多帧定长 MP3 条件时先交付前缀，保留末帧标记结束，不裁掉音频。

显式联网验收（默认测试不访问 Edge）：

```sh
flutter test integration_test/edge_example_live_test.dart -d macos \
  --dart-define=RUN_EDGE_LIVE=true
```

用例从 MyApp 的 Speaker 页面使用默认语音，按顺序将三句固定文本写入输入框，每次核对文本并点击 Speak。上一句合成封口后即可提交下一句。附加 `--dart-define=EDGE_LONG_SENTENCE=true` 可用较长的第二句对照。只有显式传入 RUN_EDGE_LIVE 才会联网。

日志中的 EDGE_LIVE 记录单调时钟微秒数，起点在挂载应用之前。ready 包括语音列表和播放器初始化。tapToPacket 为点击至 SDK 首个非空音频包，tapToProgress 为点击至首次正播放位置。writeLead 为上一句完成通知前已提前多久写入下一句首块。joinEstimate 用首次进度回调时间减去位置估算各句起点，再扣除前句内容时长。负值也可能来自回调调度，不能用于断定重叠或静音。

可在同一命令中选择一种分组方式，默认保持三个独立请求。

- `--dart-define=EDGE_GROUPED=true` 直接点击默认整段示例，一次提交三句。
- `--dart-define=EDGE_GROUP_TAIL=true` 首句独立，后两句合并，检查一次跨请求交接。

测试同时核对各独立请求 MP3 互不相同、设备完成顺序、原生输出代次、播放游标总长度及中途缓冲。末帧已消费后等待 EOF 的通知单独记录。辅助文件保留的是源 MP3，无法据此推断物理扬声器波形。

See the repository [architecture](../../docs/architecture.md) and the
[playback migration plan](../../docs/stream_audio_migration.md) for scope and
platform requirements.

See the [native playback regression guide](../../docs/playback_regression.md)
for PCM/MP3 pause/resume, stop-and-replace, long MP3 supply-gap tests, and
diagnostic latency fields. Simulator runs validate control behavior; physical
devices and output recording are needed for acoustic and real latency claims.
