import 'adaptive_pcm_test.dart' as adaptive;
import 'example_ui_test.dart' as example;
import 'reader_controls_test.dart' as controls;
import 'reader_long_test.dart' as long;
import 'reader_navigation_test.dart' as navigation;
import 'reader_recovery_test.dart' as recovery;

// 同一安装包逐项执行，避免为每种场景重新编译、安装和签名。
void main() {
  if (const bool.fromEnvironment('RUN_MIMO_LIVE')) {
    throw StateError('Mobile acceptance uses offline fixtures only.');
  }
  adaptive.main();
  example.main();
  controls.main();
  recovery.main();
  navigation.main();
  long.main();
}
