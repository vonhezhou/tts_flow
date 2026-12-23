import 'dart:async';

import 'package:tts_flow_dart/src/core/tts_policy.dart';

final class SynthesisControl {
  final _canceled = Completer<CancelReason>();
  Future<CancelReason> get whenCanceled => _canceled.future;
  CancelReason? _cancelReason;
  String? _cancelMessage;

  bool get isCanceled => _cancelReason != null;
  CancelReason? get cancelReason => _cancelReason;
  String? get cancelMessage => _cancelMessage;

  /// Cancels synthesis.
  ///
  /// Cancellation metadata is first-write-wins to keep cancellation cause
  /// stable when multiple callers race to cancel the same request.
  void cancel(CancelReason reason, {String? message}) {
    if (!_canceled.isCompleted) _canceled.complete(reason);
    _cancelReason ??= reason;
    _cancelMessage ??= message;
  }
}
