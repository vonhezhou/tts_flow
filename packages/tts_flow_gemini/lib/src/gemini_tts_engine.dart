import 'dart:async';
import 'dart:typed_data';

import 'package:googleai_dart/googleai_dart.dart' as google;
import 'package:http/http.dart' as http;
import 'package:tts_flow_dart/tts_flow_dart.dart';

/// Single-speaker Gemini TTS, decoded by googleai_dart into 24 kHz PCM16LE.
///
/// Uses the Gemini 3.1 Flash TTS streamGenerateContent and voice schema.
/// Requests are not retried. Deadlines cover response headers and idle gaps
/// between HTTP chunks, rather than the total duration of synthesis.
class GeminiTtsEngine with TtsEngineDefaults implements TtsEngine {
  GeminiTtsEngine({
    required String apiKey,
    this.model = 'gemini-3.1-flash-tts-preview',
    this.defaultVoiceId = 'Kore',
    this.requestTimeout = const Duration(seconds: 45),
    int maxSseEventBytes = 1024 * 1024,
    http.Client? httpClient,
  }) : _httpClient = httpClient ?? http.Client(),
       _ownsHttpClient = httpClient == null {
    if (maxSseEventBytes <= 0) {
      throw ArgumentError.value(maxSseEventBytes, 'maxSseEventBytes');
    }
    _client = google.GoogleAIClient(
      config: google.GoogleAIConfig.googleAI(
        authProvider: google.ApiKeyProvider(
          apiKey,
          placement: google.AuthPlacement.header,
        ),
        timeout: requestTimeout,
        retryPolicy: const google.RetryPolicy(maxRetries: 0),
      ),
      httpClient: _DeadlineClient(
        _httpClient,
        requestTimeout,
        maxSseEventBytes,
      ),
    );
  }

  final String model;
  final String defaultVoiceId;
  final Duration requestTimeout;
  final http.Client _httpClient;
  final bool _ownsHttpClient;
  late final google.GoogleAIClient _client;

  static const audioSpec = TtsAudioSpec.pcm(PcmDescriptor.s16Mono24KHz());

  @override
  String get engineId => 'gemini';
  @override
  int get maxInputCharacterCount => 0;
  @override
  bool get supportsStreaming => true;
  @override
  double get minSpeed => 0;
  @override
  double get maxSpeed => 0;
  @override
  Set<AudioCapability> get outAudioCapabilities => {
    PcmCapability(
      sampleRatesHz: {24000},
      bitsPerSample: {16},
      channels: {1},
      encodings: {PcmEncoding.signedInt},
    ),
  };

  // A small curated set of multilingual prebuilt voices; callers may also use
  // any other documented prebuilt voice ID in TtsRequest.voice.
  @override
  Future<List<TtsVoice>> getAvailableVoices({String? locale}) async => [
    await getDefaultVoice(),
    for (final id in ['Kore', 'Puck', 'Zephyr'])
      if (id != defaultVoiceId) TtsVoice(voiceId: id, displayName: id),
  ];
  @override
  Future<TtsVoice> getDefaultVoice() async => TtsVoice(
    voiceId: defaultVoiceId,
    displayName: defaultVoiceId,
    isDefault: true,
  );
  @override
  Future<TtsVoice> getDefaultVoiceForLocale(String locale) => getDefaultVoice();
  @override
  Future<void> init() async {}

  @override
  Stream<TtsChunk> synthesize(
    TtsRequest request,
    SynthesisControl control,
    TtsAudioSpec resolvedFormat,
  ) async* {
    if (resolvedFormat != audioSpec) {
      throw TtsError(
        code: TtsErrorCode.formatNegotiationFailed,
        message: 'Gemini TTS requires 24 kHz, 16-bit mono signed PCM.',
        requestKey: request.requestKey,
      );
    }
    if (control.isCanceled) return;
    var sequence = 0;
    Uint8List? pending;
    var stopped = false;
    try {
      final responses = _client.models.streamGenerateContent(
        model: model,
        abortTrigger: control.whenCanceled,
        request: google.GenerateContentRequest(
          contents: [google.Content.text(request.text)],
          generationConfig: google.GenerationConfig(
            responseModalities: [google.ResponseModality.audio],
            speechConfig: google.SpeechConfig.withVoice(
              request.voice?.voiceId ?? defaultVoiceId,
            ),
          ),
        ),
      );
      await for (final response in responses) {
        if (control.isCanceled) return;
        final candidates = response.candidates;
        if (candidates == null || candidates.isEmpty) continue;
        final candidate = candidates.first;
        final finish = candidate.finishReason;
        if (finish != null && finish != google.FinishReason.unspecified) {
          if (finish != google.FinishReason.stop) {
            throw const FormatException('Gemini did not finish normally.');
          }
          stopped = true;
        }
        for (final part in candidate.content?.parts ?? <google.Part>[]) {
          if (control.isCanceled) return;
          if (part is! google.InlineDataPart) continue;
          final blob = part.inlineData;
          if (!_matchesPcm(blob.mimeType)) {
            throw const FormatException('Unexpected Gemini audio encoding.');
          }
          final bytes = Uint8List.fromList(blob.toBytes());
          if (bytes.isEmpty) continue;
          if (bytes.length.isOdd) {
            throw const FormatException('Incomplete Gemini PCM16 sample.');
          }
          if (pending != null) {
            yield _chunk(request, sequence++, pending, false);
          }
          pending = bytes;
        }
      }
      if (control.isCanceled) return;
      if (!stopped || pending == null) {
        throw const FormatException(
          'Gemini returned no complete audio stream.',
        );
      }
      yield _chunk(request, sequence, pending, true);
    } on google.AbortedException {
      if (control.isCanceled) return;
      throw TtsError(
        code: TtsErrorCode.networkError,
        message: 'Gemini TTS request aborted.',
        requestKey: request.requestKey,
      );
    } on TimeoutException {
      throw TtsError(
        code: TtsErrorCode.timeout,
        message: 'Gemini TTS request timed out.',
        requestKey: request.requestKey,
      );
    } on _OversizedHttpError catch (error) {
      throw _httpError(error.status, request.requestKey);
    } on google.ApiException catch (error) {
      throw _httpError(error.statusCode, request.requestKey);
    } on FormatException {
      throw TtsError(
        code: TtsErrorCode.unsupportedFormat,
        message: 'Gemini returned an invalid or incomplete PCM stream.',
        requestKey: request.requestKey,
      );
    } catch (_) {
      throw TtsError(
        code: TtsErrorCode.networkError,
        message: 'Gemini TTS request failed.',
        requestKey: request.requestKey,
      );
    }
  }

  static bool _matchesPcm(String mime) {
    final parts = mime.toLowerCase().split(';');
    if (parts.first.trim() != 'audio/l16') return false;
    // 每个音频块都按固定单声道格式交付，重复参数不能覆盖先前的冲突声明。
    const expected = {'rate': '24000', 'codec': 'pcm', 'channels': '1'};
    var hasRate = false;
    for (final part in parts.skip(1)) {
      final separator = part.indexOf('=');
      final key = (separator < 0 ? part : part.substring(0, separator)).trim();
      final value = expected[key];
      if (value == null) continue;
      if (separator < 0 || part.substring(separator + 1).trim() != value) {
        return false;
      }
      if (key == 'rate') hasRate = true;
    }
    return hasRate;
  }

  TtsError _httpError(int status, String key) => TtsError(
    code: switch (status) {
      401 || 403 => TtsErrorCode.authFailed,
      408 || 504 => TtsErrorCode.timeout,
      429 || >= 500 => TtsErrorCode.networkError,
      _ => TtsErrorCode.invalidRequest,
    },
    message: 'Gemini TTS returned HTTP $status.',
    requestKey: key,
  );

  TtsAudioChunk _chunk(
    TtsRequest request,
    int sequence,
    Uint8List bytes,
    bool last,
  ) => TtsAudioChunk(
    requestKey: request.requestKey,
    sequenceNumber: sequence,
    bytes: bytes,
    audioSpec: audioSpec,
    isLastChunk: last,
    timestamp: DateTime.now().toUtc(),
  );

  @override
  Future<void> dispose() async {
    _client.close();
    if (_ownsHttpClient) _httpClient.close();
  }
}

final class _OversizedHttpError implements Exception {
  _OversizedHttpError(this.status);
  final int status;
}

final class _DeadlineClient extends http.BaseClient {
  _DeadlineClient(this.delegate, this.deadline, this.maxSseEventBytes);
  final int maxSseEventBytes;
  final http.Client delegate;
  final Duration deadline;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await delegate.send(request).timeout(deadline);
    // SDK 会先累积未终止的行和错误正文。同步检查，保留暂停与取消传播。
    var size = 0;
    var afterCr = false;
    var hasText = false;
    final body = response.stream.timeout(deadline).map((bytes) {
      if (response.statusCode >= 400) {
        size += bytes.length;
        if (size >= 16 * 1024) throw _OversizedHttpError(response.statusCode);
        return bytes;
      }
      for (final byte in bytes) {
        if (afterCr && byte == 10) {
          afterCr = false;
          continue;
        }
        afterCr = byte == 13;
        final newline = afterCr || byte == 10;
        if (newline && !hasText) {
          size = 0;
        } else if (++size > maxSseEventBytes) {
          throw FormatException(
            'Gemini SSE event exceeds $maxSseEventBytes bytes.',
          );
        }
        hasText = !newline;
      }
      return bytes;
    });
    return http.StreamedResponse(
      body,
      response.statusCode,
      headers: response.headers,
      contentLength: response.contentLength,
      request: response.request,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }
}
