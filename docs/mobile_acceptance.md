# Android 与 iOS 真机验收

在 tts_flow 的 main 分支运行。v0.4.0 标签早于本工具，示例仍使用该版工作区与 Git 固定的 stream_audio v0.2.0。无需克隆 stream_audio。自动化只用本地夹具和 HTTP 桩，首次构建需要联网下载依赖。Flutter 集成测试会安装并可能卸载示例 App，先备份要保留的示例数据。

## 1. 在仓库根目录执行

使用 Python 3.9+ 和 PATH 中的 Flutter（建议与 .fvmrc 一致）。Android 开启 USB 调试并授权，Gradle 使用 JDK 17。iOS 先在 Xcode 为 Runner 设置开发团队、签名，设备开启开发者模式并信任电脑。保持屏幕解锁，音量调低，测试中不要操作设备。

```sh
flutter doctor -v
flutter pub get
flutter devices
python3 tool/mobile_acceptance.py "完整设备ID"
```

将引号中的文字替换为设备 ID。每台设备单独运行。若 adb 可见而 Flutter 不可见，检查 `flutter config --list` 的 Android 开关。若从旧路径依赖切换后遇到 Kotlin 找不到已有类，在示例目录执行 `flutter clean` 清理旧构建，再回根目录执行脚本。模拟器预演须加 `--allow-simulator`，报告会保留 emulator 标记。

## 2. 核对自动化报告

通过设备预检后在 `build/mobile-acceptance/<UTC时间>/` 保存 flutter.log 和 report.json。日志可能包含本机路径和设备标识，分享前脱敏。报告记录代码提交、Flutter、设备、系统、执行状态和以下样本。Debug 数据用于回归对照。

| 样本 | 验收含义 |
| --- | --- |
| 12ms、24ms、30ms | 默认合成准入与输出，同格式 48 kHz 双声道静音 PCM，已封口未播完峰值 peaks 应为 3 |
| 60ms、300ms、mixed | 长段峰值 2，混合 24→120→24 ms 应为 3→2→3。按稳定区间统计，过渡处长段可排到短段之后 |
| cancel | 暂停后停止所有请求，检查无活跃播放并重播 |
| APP_REPLAY、APP_READER | 离线 MP3 停止重播与多请求高亮的耗时、字节或句数 |
| READER_CONTROLS | 微秒级操作、请求入队、首块写入与首个进度时间戳。首个请求的 progress 减 actions.read 为点击至首次进度。pauseTailUs 为首次暂停快照到稳定位置的增量，最多允许 100 ms，稳定 300 ms 后再检查 400 ms 不动 |
| READER_RECOVERY、READER_NAV、READER_LONG | 断流恢复、快速切句、暂停跨章、缓存淘汰与回读。恢复和长文分别注入一次 networkError，检查重试、完成顺序、预取峰值及最终 pending 为零 |

- `passed`（0）表示离线套件通过。仍需人工确认真实声音和系统行为。
- `review`（2）表示发现边界或段内缓冲快照或缺少起播状态。对照日志与听感判断，单次快照无法直接换算静音长度。参数或设备错误也会退出 2，见终端提示。
- `failed`（1）表示构建、用例或指标采集失败。保留首份日志。Android 旧设备若短段达不到设备起播门槛，可能独立排空，需结合系统版本和输出路径定位，不能据此确认三段生效。

PCM 每组检查请求顺序、时长及完成状态。firstPlayingUs 从提交前计到首次 playing 或 draining，elapsedUs 包括队列排空，startup、boundary、rebuffer 是启动、跨请求和段内缓冲快照数。rssBytes 是每组结束时的进程常驻内存，不能单独证明泄漏或给出峰值。Reader 业务窗口上限为两条，第三段由单独的 PCM 用例验证。

## 3. 用 Profile 构建补听感和系统操作

从仓库根目录进入示例。任选一条启动命令。在线模式使用仓库外仅自己可读的 JSON，包含 `TTS_SOURCE`（值为 `mimo`）及 `MIMO_API_KEY`。手机不继承电脑环境变量。密钥会进入构建产物，仅用开发密钥，勿上传安装包、密钥或私密正文。在线请求可能产生费用。

```sh
cd apps/tts_flow_flutter_example
flutter run --profile -d "完整设备ID" --dart-define=TTS_SOURCE=replay
flutter run --profile -d "完整设备ID" --dart-define-from-file=/absolute/path/to/mimo.json --dart-define=READER_BOOK=true
```

在每台设备的报告旁记录机型、系统、音频路由、网络、复现步骤、时间戳和错误码。逐行填写通过、失败或未验证。

| 场景 | 记录 |
| --- | --- |
| 离线 Speaker 停止重播，MiMo Reader 连续读跨章短文 | 冷启动与热启动点击到实际出声时间，首尾字、异常停顿、漏读、重读、爆音和高亮偏移 |
| 暂停恢复、连续切句、停止重播 | 最终句正确，旧请求无残音 |
| 未缓存新句请求期间断网再恢复 | 允许缓存先播完，失败可重试，无卡死或重复跳句 |
| 反复进出、连续播放 10～15 分钟 | 记录开始、中途、退出稳定后的内存，检查资源是否持续上涨 |
| 播放和暂停时插拔耳机、切蓝牙、来电或 Siri、锁屏与返回 | 记录中断及恢复，检查意外外放、抢播、错误完成和无法重新播放 |

音频焦点和后台策略由宿主管理。路由失效可明确结束当前流，iOS 的 audioInterrupted 需在中断结束后重新开流。锁屏持续播放和自动续播取决于宿主配置。人工发现崩溃、死等、旧音频复活或内容错序时，即使自动化通过也要保留现场并排查。

## 模拟器预演记录

Flutter 3.47.5 Debug，iOS 27.2 与 Android 17 API 37 各 13 项用例通过，两端长短混合峰值均为 3→2→3，长文退出时 pending 均为零。iOS 报告为 passed。Android 报告为 review，12 ms 组的 24 条请求全部按序完成，出现 2 次边界缓冲快照，段内再缓冲为零。其余组无边界或段内缓冲。真机请保留同组指标，并另用有声正文检查实际句间停顿。静音夹具不能证明存在或排除可听缺口。
