import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';
import 'package:tts_flow_mimo/tts_flow_mimo.dart';

/// Reader 的专用 HTTP 连接。预连接不创建 HTTP 请求，不包含文本或凭据。
final class MimoReaderEngine extends MimoTtsEngine {
  factory MimoReaderEngine({required String apiKey}) {
    final client = HttpClient();
    final engine = MimoReaderEngine._(apiKey, IOClient(client));
    client.connectionFactory = engine.connections.open;
    return engine;
  }

  MimoReaderEngine.withClient(http.Client client) : this._('', client, false);

  MimoReaderEngine._(String key, this._client, [this._ownsClient = true])
    : super(
        apiKey: key,
        httpClient: _client,
        requireDone: true,
        bodyIdleTimeout: const Duration(seconds: 30),
      ) {
    connections = ReaderConnections(Uri.parse(endpoint));
  }

  final http.Client _client;
  final bool _ownsClient;
  final _cache = <(String, String, TtsAudioSpec), Uint8List>{};
  @visibleForTesting
  int get cachedBufferBytes => _cache.values.fold<int>(
    0,
    (total, pcm) => total + pcm.buffer.lengthInBytes,
  );

  int _bytes = 0;
  bool _disposed = false;
  static const _entryLimit = 512 * 1024;
  static const _totalLimit = 2 * 1024 * 1024;

  @override
  Stream<TtsChunk> synthesize(
    TtsRequest request,
    SynthesisControl control,
    TtsAudioSpec resolvedFormat,
  ) async* {
    if (_disposed || control.isCanceled) return;
    // 引擎实例固定模型。带额外合成指令的请求直接走网络，不与普通朗读共用缓存。
    if (request.params.isNotEmpty || request.text.length > 4096) {
      yield* super.synthesize(request, control, resolvedFormat);
      return;
    }
    final key = (
      request.text,
      request.voice?.voiceId ?? defaultVoiceId,
      resolvedFormat,
    );
    final hit = _cache.remove(key);
    if (hit != null) {
      _cache[key] = hit;
      const step = 7680;
      for (var start = 0; start < hit.length; start += step) {
        if (control.isCanceled || _disposed) return;
        final end = (start + step).clamp(0, hit.length);
        yield TtsAudioChunk(
          requestKey: request.requestKey,
          sequenceNumber: start ~/ step,
          timestamp: DateTime.now().toUtc(),
          audioSpec: resolvedFormat,
          bytes: hit.sublist(start, end),
          isLastChunk: end == hit.length,
        );
      }
      return;
    }
    BytesBuilder? buffer = BytesBuilder();
    await for (final chunk in super.synthesize(
      request,
      control,
      resolvedFormat,
    )) {
      if (control.isCanceled || _disposed) return;
      if (chunk is TtsAudioChunk && buffer != null) {
        if (buffer.length + chunk.bytes.length > _entryLimit) {
          buffer = null;
        } else {
          buffer.add(chunk.bytes);
        }
      }
      yield chunk;
    }
    if (buffer == null ||
        buffer.isEmpty ||
        buffer.length.isOdd ||
        control.isCanceled ||
        _disposed) {
      return;
    }
    _bytes -= _cache.remove(key)?.length ?? 0;
    while (_cache.length >= 16 || _bytes + buffer.length > _totalLimit) {
      _bytes -= _cache.remove(_cache.keys.first)!.length;
    }
    _bytes += buffer.length;
    // takeBytes 可能让短视图长期持有扩容后的整块内存，按有效长度复制后再缓存。
    _cache[key] = buffer.toBytes();
  }

  late final ReaderConnections connections;

  void prepare() {
    if (_ownsClient &&
        HttpClient.findProxyFromEnvironment(connections.endpoint) == 'DIRECT') {
      connections.prepare();
    }
  }

  @override
  Future<void> dispose() async {
    connections.discard();
    _disposed = true;
    _cache.clear();
    _bytes = 0;
    if (_ownsClient) _client.close();
    await super.dispose();
  }
}

typedef SocketDial = Future<ConnectionTask<Socket>> Function(String, int);

final class ReaderConnections {
  ReaderConnections(this.endpoint, {SocketDial? dial})
    : _dial = dial ?? SecureSocket.startConnect;

  final Uri endpoint;
  final SocketDial _dial;
  void Function(String stage)? onStage;
  Future<ConnectionTask<Socket>>? _pending;
  Timer? _expiry;

  void _mark(String stage) {
    try {
      onStage?.call(stage);
    } catch (_) {
      // 计时异常不应阻断建连。
    }
  }

  void prepare() {
    if (_pending != null || endpoint.scheme != 'https') return;
    final pending = _connect(endpoint);
    _pending = pending;
    _expiry = Timer(const Duration(seconds: 5), discard);
    // 连接可能在用户点击前失败。尚未移交时清理，点击后走正常建连。
    pending
        .then((task) => task.socket)
        .then<void>(
          (_) {},
          onError: (Object _) {
            if (identical(_pending, pending)) {
              _expiry?.cancel();
              _pending = null;
            }
          },
        );
  }

  Future<ConnectionTask<Socket>> open(
    Uri uri,
    String? proxyHost,
    int? proxyPort,
  ) {
    if (proxyHost != null) return Socket.startConnect(proxyHost, proxyPort!);
    if (uri.scheme != 'https') return Socket.startConnect(uri.host, uri.port);
    final pending = _pending;
    if (pending != null && endpoint == uri) {
      _pending = null;
      _expiry?.cancel();
      _mark('take');
      return pending;
    }
    return _connect(uri);
  }

  Future<ConnectionTask<Socket>> _connect(Uri uri) async {
    _mark('connect');
    final task = await _dial(uri.host, uri.port);
    task.socket.then((_) => _mark('connected')).ignore();
    return task;
  }

  void discard() {
    _expiry?.cancel();
    final pending = _pending;
    _pending = null;
    pending?.then((task) {
      task.cancel();
      task.socket.then((socket) => socket.destroy()).ignore();
    }).ignore();
  }
}
