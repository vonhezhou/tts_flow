import 'package:flutter/widgets.dart' show SizedBox;
import 'package:flutter_test/flutter_test.dart';

/// 先绘制首帧，让 Android 退出系统启动画面，避免启动期调度拖慢每块音频的确认。
void playbackTest(
  String description,
  Future<void> Function() body, {
  Timeout? timeout,
}) {
  // 单独启动测试进程，覆盖宿主等待播放完成后才绘制首帧的情况。
  if (const bool.fromEnvironment('PLAY_BEFORE_FIRST_FRAME')) {
    test(description, body, timeout: timeout);
    return;
  }
  testWidgets(description, (tester) async {
    await tester.pumpWidget(const SizedBox());
    await body();
  }, timeout: timeout);
}
