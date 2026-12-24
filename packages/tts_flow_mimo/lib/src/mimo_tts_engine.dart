import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:tts_flow_dart/tts_flow_dart.dart';

import 'mimo_sse_audio_decoder.dart';

/// Milestones observed by the client, not server-side processing times.
enum MimoStage { send, headers, serverTimingPresent, firstBody, firstPcm }

/// A MiMo V2.5 TTS adapter using the OpenAI-compatible Chat Completions API.
///
/// MiMo streams Base64 encoded PCM16LE audio. This adapter exposes it as 24 kHz,
/// 16-bit mono PCM, which lets `tts_flow_dart` wrap it in WAV when needed.
class MimoTtsEngine with TtsEngineDefaults implements TtsEngine {
  MimoTtsEngine({
    required this.apiKey,
    this.model = 'mimo-v2.5-tts',
    this.engineId = 'mimo',
    this.defaultVoiceId = 'mimo_default',
    this.endpoint = 'https://api.xiaomimimo.com/v1/chat/completions',
    this.requireDone = false,
    this.bodyIdleTimeout,
    this.requestTimeout = const Duration(seconds: 30),
    int maxSseEventBytes = 1024 * 1024,
    http.Client? httpClient,
  }) : _audioDecoder = MimoSseAudioDecoder(maxEventBytes: maxSseEventBytes),
       _httpClient = httpClient ?? http.Client(),
       _ownsHttpClient = httpClient == null {
    if (maxSseEventBytes <= 0) {
      throw ArgumentError.value(maxSseEventBytes, 'maxSseEventBytes');
    }
  }

  /// Optional diagnostics. Only the request key and stage leave the adapter.
  void Function(String requestKey, MimoStage stage)? onStage;

  void _mark(String key, MimoStage stage) {
    try {
      onStage?.call(key, stage);
    } catch (_) {
      // Diagnostic callbacks must not interrupt synthesis.
    }
  }

  final String apiKey;
  final String model;
  @override
  final String engineId;
  final String defaultVoiceId;
  final String endpoint;
  final Duration requestTimeout;
  final bool requireDone;
  final Duration? bodyIdleTimeout;
  final http.Client _httpClient;
  final bool _ownsHttpClient;
  final MimoSseAudioDecoder _audioDecoder;

  static const _pcmDescriptor = PcmDescriptor(
    sampleRateHz: 24000,
    bitsPerSample: 16,
    channels: 1,
  );

  @override
  int get maxInputCharacterCount => 0;

  @override
  bool get supportsStreaming => true;

  @override
  Set<AudioCapability> get outAudioCapabilities => {
    PcmCapability(
      sampleRatesHz: {_pcmDescriptor.sampleRateHz},
      bitsPerSample: {_pcmDescriptor.bitsPerSample},
      channels: {_pcmDescriptor.channels},
      encodings: {PcmEncoding.signedInt},
    ),
  };

  @override
  double get minSpeed => 0;

  @override
  double get maxSpeed => 0;

  static const _voices = <TtsVoice>[
    TtsVoice(
      voiceId: 'mimo_default',
      displayName: 'MiMo Default',
      isDefault: true,
    ),
    TtsVoice(voiceId: '冰糖', locale: 'zh', displayName: '冰糖'),
    TtsVoice(voiceId: '茉莉', locale: 'zh', displayName: '茉莉'),
    TtsVoice(voiceId: '苏打', locale: 'zh', displayName: '苏打'),
    TtsVoice(voiceId: '白桦', locale: 'zh', displayName: '白桦'),
    TtsVoice(voiceId: 'Mia', locale: 'en', displayName: 'Mia'),
    TtsVoice(voiceId: 'Chloe', locale: 'en', displayName: 'Chloe'),
    TtsVoice(voiceId: 'Milo', locale: 'en', displayName: 'Milo'),
    TtsVoice(voiceId: 'Dean', locale: 'en', displayName: 'Dean'),
  ];

  @override
  Future<List<TtsVoice>> getAvailableVoices({String? locale}) async {
    if (locale == null || locale.trim().isEmpty) return _voices;
    final language = locale
        .trim()
        .replaceAll('_', '-')
        .split('-')
        .first
        .toLowerCase();
    final scoped = _voices.where((voice) => voice.locale == language).toList();
    return scoped.isEmpty ? _voices : scoped;
  }

  @override
  Future<TtsVoice> getDefaultVoice() async => _voices.first;

  @override
  Future<TtsVoice> getDefaultVoiceForLocale(String locale) async {
    final voices = await getAvailableVoices(locale: locale);
    return voices.firstWhere(
      (voice) => voice.isDefault,
      orElse: () => voices.first,
    );
  }

  @override
  Stream<TtsChunk> synthesize(
    TtsRequest request,
    SynthesisControl control,
    TtsAudioSpec resolvedFormat,
  ) async* {
    if (resolvedFormat.format != TtsAudioFormat.pcm ||
        resolvedFormat.pcm != _pcmDescriptor) {
      throw TtsError(
        code: TtsErrorCode.formatNegotiationFailed,
        message: 'MiMo TTS requires 24 kHz, 16-bit mono signed PCM.',
        requestKey: request.requestKey,
      );
    }

    if (control.isCanceled) return;
    try {
      final response = await _send(request, control);
      if (response == null) return;
      _mark(request.requestKey, MimoStage.headers);
      if (response.headers.containsKey('server-timing')) {
        _mark(request.requestKey, MimoStage.serverTimingPresent);
      }
      final body = _readBody(response.stream, control, request.requestKey);
      if (response.statusCode != 200) {
        final bytes = await _collectError(body);
        if (control.isCanceled) return;
        throw _MimoHttpException(response.statusCode, _errorMessage(bytes));
      }

      var sequence = 0;
      Uint8List? pending;
      final decoded = _audioDecoder.decode(body, requireDone: requireDone);
      await for (final audio in decoded) {
        if (control.isCanceled) return;
        if (pending == null) _mark(request.requestKey, MimoStage.firstPcm);
        // 每包只留下一个 PCM16 采样承载结束标记。整包等下一事件会耗尽首包。
        // 首包直接用视图，后续把上次尾样和本包前缀合成一次写入。
        if (audio.length >= 4 &&
            audio.length.isEven &&
            (pending == null || pending.length == 2)) {
          final split = audio.length - 2;
          final playable = pending == null
              ? Uint8List.sublistView(audio, 0, split)
              : (Uint8List(audio.length)
                  ..setRange(0, 2, pending)
                  ..setRange(2, audio.length, audio));
          pending = audio.sublist(split);
          yield _chunk(request, resolvedFormat, sequence++, playable, false);
          if (control.isCanceled) return;
          continue;
        }
        if (pending != null) {
          yield _chunk(request, resolvedFormat, sequence++, pending, false);
          if (control.isCanceled) return;
        }
        pending = audio;
      }
      if (control.isCanceled) return;
      if (requireDone && pending == null) {
        throw StateError('MiMo returned no audio.');
      }
      yield _chunk(
        request,
        resolvedFormat,
        sequence,
        pending ?? Uint8List(0),
        true,
      );
    } on TimeoutException catch (error) {
      if (control.isCanceled) return;
      throw TtsError(
        code: TtsErrorCode.timeout,
        message: 'MiMo audio timed out.',
        requestKey: request.requestKey,
        cause: error,
      );
    } on FormatException catch (error) {
      if (control.isCanceled) return;
      throw TtsError(
        code: TtsErrorCode.unsupportedFormat,
        message: 'Invalid or oversized MiMo SSE event.',
        requestKey: request.requestKey,
        cause: error,
      );
    } on _MimoHttpException catch (error) {
      if (control.isCanceled) return;
      throw TtsError(
        code: _mapStatus(error.statusCode),
        message: error.message,
        requestKey: request.requestKey,
        cause: error,
      );
    } catch (error) {
      if (control.isCanceled) return;
      throw TtsError(
        code: TtsErrorCode.networkError,
        message: 'MiMo TTS request failed.',
        requestKey: request.requestKey,
        cause: error,
      );
    }
  }

  // 即使注入的客户端忽略 abortTrigger，也要唤醒正在等待数据的 SSE 解析器。
  Stream<List<int>> _readBody(
    Stream<List<int>> body,
    SynthesisControl control,
    String key,
  ) async* {
    var first = true;
    final idle = bodyIdleTimeout;
    final iterator = StreamIterator(idle == null ? body : body.timeout(idle));
    control.whenCanceled.then((_) => iterator.cancel()).ignore();
    try {
      while (await iterator.moveNext()) {
        if (control.isCanceled) return;
        if (first && iterator.current.isNotEmpty) {
          first = false;
          _mark(key, MimoStage.firstBody);
        }
        yield iterator.current;
      }
    } finally {
      await iterator.cancel();
    }
  }

  Future<http.StreamedResponse?> _send(
    TtsRequest request,
    SynthesisControl control,
  ) async {
    final abort = Completer<void>();
    control.whenCanceled.then((_) {
      if (!abort.isCompleted) abort.complete();
    });
    final httpRequest =
        http.AbortableRequest(
            'POST',
            Uri.parse(endpoint),
            abortTrigger: abort.future,
          )
          ..headers.addAll({
            'Content-Type': 'application/json',
            if (apiKey.isNotEmpty) 'Authorization': 'Bearer $apiKey',
          })
          ..body = jsonEncode(_payload(request));
    try {
      _mark(request.requestKey, MimoStage.send);
      final pending = _httpClient.send(httpRequest);
      final response =
          await Future.any<http.StreamedResponse?>([
            pending,
            abort.future.then((_) => null),
          ]).timeout(
            requestTimeout,
            onTimeout: () {
              if (!abort.isCompleted) abort.complete();
              return null;
            },
          );
      if (response != null) return response;
      // 忽略中止信号的客户端可能稍后才返回响应，仍需释放响应体。
      pending.then((late) => late.stream.listen(null).cancel()).ignore();
      if (control.isCanceled) return null;
      throw TimeoutException('MiMo response headers timed out.');
    } on TimeoutException {
      throw const _MimoHttpException(408, 'MiMo request timed out.');
    } catch (error) {
      throw _MimoHttpException(0, 'MiMo network request failed.', error);
    }
  }

  Map<String, Object?> _payload(TtsRequest request) {
    final params = request.params;
    final instruction = params['mimoInstruction'];
    final voiceDesign = params['mimoVoiceDesignPrompt'];
    final messages = <Map<String, String>>[];
    final userContent = model == 'mimo-v2.5-tts-voicedesign'
        ? voiceDesign as String? ?? ''
        : instruction as String?;
    if (userContent != null && userContent.isNotEmpty) {
      messages.add({'role': 'user', 'content': userContent});
    }
    messages.add({'role': 'assistant', 'content': request.text});
    return {
      'model': model,
      'messages': messages,
      'audio': {
        'format': 'pcm16',
        'voice': request.voice?.voiceId ?? defaultVoiceId,
        if (params['mimoOptimizeTextPreview'] is bool)
          'optimize_text_preview': params['mimoOptimizeTextPreview'],
      },
      'stream': true,
    };
  }

  TtsAudioChunk _chunk(
    TtsRequest request,
    TtsAudioSpec spec,
    int sequence,
    Uint8List bytes,
    bool isLast,
  ) => TtsAudioChunk(
    requestKey: request.requestKey,
    sequenceNumber: sequence,
    bytes: bytes,
    audioSpec: spec,
    isLastChunk: isLast,
    timestamp: DateTime.now().toUtc(),
  );

  Future<Uint8List> _collectError(Stream<List<int>> stream) async {
    // 错误正文只用于诊断。达到上限就取消响应体，仍按 HTTP 状态码分类。
    const limit = 16 * 1024;
    final builder = BytesBuilder();
    await for (final bytes in stream) {
      final remaining = limit - builder.length;
      if (bytes.length >= remaining) {
        builder.add(bytes.sublist(0, remaining));
        break;
      }
      builder.add(bytes);
    }
    return builder.takeBytes();
  }

  String _errorMessage(Uint8List bytes) {
    if (bytes.isEmpty) return 'MiMo request failed.';
    try {
      final body = jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
      final error = body['error'];
      if (error is Map<String, Object?> && error['message'] is String) {
        return error['message']! as String;
      }
    } catch (_) {}
    return utf8.decode(bytes, allowMalformed: true);
  }

  TtsErrorCode _mapStatus(int status) {
    if (status == 401 || status == 403) return TtsErrorCode.authFailed;
    if (status == 408 || status == 504) return TtsErrorCode.timeout;
    if (status >= 500 || status == 0) return TtsErrorCode.networkError;
    return TtsErrorCode.internalError;
  }

  @override
  Future<void> init() async {}

  @override
  Future<void> dispose() async {
    if (_ownsHttpClient) {
      _httpClient.close();
    }
  }
}

final class _MimoHttpException implements Exception {
  const _MimoHttpException(this.statusCode, this.message, [this.cause]);
  final int statusCode;
  final String message;
  final Object? cause;
}
